using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Togata.Core;

// Site labels are discovery hints only. They never enter GradeIndex or a MovieSource.
public sealed record BtListing(string Title,string OriginalTitle,int Year,string Imdb,string Url,
    string Quality,string Provider,int? SeedersAtCheck=null,double? SizeGB=null,string? SearchUrl=null);

public sealed record BtTitle(string Title,string OriginalTitle,int Year,BtListing[] Listings)
{
    public bool Matches(string input)
    {
        if(string.IsNullOrWhiteSpace(input))return true;
        var (text,year)=FilmSearch.SplitTitle(input);
        var key=Display.Key(text);
        if(year!=0 && year!=Year)return false;
        if((key,Year) is ("阿凡达2",2022) or ("阿凡达3",2025) && Title.StartsWith("阿凡达"))return true;
        return key.Length>0 && (Year.ToString()==key || Listings.Any(x=>Display.Key(x.Title).Contains(key) ||
            Display.Key(x.OriginalTitle).Contains(key) || x.Imdb==key));
    }
}

public sealed record BtOption(string Name,string Provider,string Quality,string Magnet,int? Seeds=null,string? Size=null)
{
    public string Description=>Display.Join(Provider,Quality=="2160p"?"标称 4K":Quality=="1440p"?"标称 2K":null,
        Size,Seeds==null?null:$"站报做种 {Seeds}");
}

public sealed class BtDirectory(HttpClient client)
{
    private const string Yts="https://movies-api.accel.li/api/v2/list_movies.json";
    private static readonly TimeSpan Limit=TimeSpan.FromMilliseconds(450);
    private const RegexOptions Options=RegexOptions.IgnoreCase|RegexOptions.CultureInvariant|RegexOptions.Singleline;
    private static string Get(string text,string pattern)=>Regex.Match(text,pattern,Options,Limit).Groups[1].Value;
    private static string Plain(string text)=>Regex.Replace(WebUtility.HtmlDecode(
        Regex.Replace(text,@"<[^>]{1,4096}>"," ",Options,Limit)),@"\s+"," ",Options,Limit).Trim();
    private static string Grade(string s)=>Regex.IsMatch(s,@"(?<![\d])(?:2160p|3840\s*[x×]\s*2\d{3}|4K\b)",Options,Limit)
        ?"2160p":Regex.IsMatch(s,@"(?<![\d])(?:1440p|2560\s*[x×]\s*1440)",Options,Limit)?"1440p":"";
    public static string Host(string url)
    {
        if(!Links.Web(url,out var u)||u.Scheme!="https"||!Network.IsPublicHost(u))return "";
        return u.Host switch
        {
            "rutor.info" when u.Query=="" && Regex.IsMatch(u.AbsolutePath,@"^/torrent/[0-9]{1,10}(?:/[^/]*)?$")=>"Rutor",
            "nnmclub.to" when u.AbsolutePath=="/forum/viewtopic.php" && Regex.IsMatch(u.Query,@"^\?t=[0-9]{1,10}$")=>"NNM-Club",
            "movies-api.accel.li" when u.AbsolutePath=="/api/v2/list_movies.json" &&
                Regex.IsMatch(u.Query,@"^\?query_term=tt[0-9]{7,10}(?:&limit=\d{1,2})?$")=>"YTS",
            _=>""
        };
    }

    private static bool ValidSearch(string site,string? url)=>url==null || site=="NNM-Club" &&
        Regex.IsMatch(url,@"\Ahttps://nnmclub\.to/\?q=[a-zA-Z0-9%+._~-]{1,450}&w=title\z",RegexOptions.None,Limit);

    public static BtTitle[] Read(string directory)
    {
        var items=new List<BtListing>();
        foreach(string name in new[]{"bt-russia","bt-international","bt-qhd"})
        {
            var file=Path.Combine(directory,"stations",name+".json");
            if(!File.Exists(file) || new FileInfo(file).Length>3000000)continue;
            try
            {
                var rows=JsonSerializer.Deserialize<BtListing[]>(File.ReadAllBytes(file),Catalog.Json)??[];
                foreach(var row in rows)
                {
                    if(row is not {Title.Length:>0 and <=120, OriginalTitle.Length:>0 and <=160, Year:>=2021 and <=2100,
                        Quality:"2160p" or "1440p", Imdb:not null, Url.Length:>0, Provider.Length:>0} ||
                        Host(row.Url)!=row.Provider || !ValidSearch(row.Provider,row.SearchUrl) || !FilmSearch.IsSearchTerm(row.Title) ||
                        !FilmSearch.IsSearchTerm(row.OriginalTitle))continue;
                    if(row.Provider=="YTS" && (!Regex.IsMatch(row.Imdb,@"^tt[0-9]{7,10}$") ||
                        Get(row.Url,@"query_term=(tt\d+)")!=row.Imdb))continue;
                    items.Add(row);
                }
            }
            catch(Exception ex) when(ex is IOException or UnauthorizedAccessException or JsonException){}
        }
        // English title and release year join Russian and international entries
        // even when the Chinese translations differ. Preserve both aliases.
        var aliases=items.GroupBy(x=>(Display.Key(x.Title),x.Year))
            .ToDictionary(g=>g.Key,g=>Display.Key(g.First().OriginalTitle));
        return items.DistinctBy(x=>x.Url).GroupBy(x=>(aliases[(Display.Key(x.Title),x.Year)],x.Year))
            .Select(g=>new BtTitle(g.First().Title,g.First().OriginalTitle,g.Key.Year,g.ToArray()))
            .OrderByDescending(g=>g.Year).ThenByDescending(g=>g.Listings.Length)
            .ThenByDescending(g=>g.Listings.Max(x=>x.SeedersAtCheck)??0).ToArray();
    }

    public static bool LooksLikeInput(string value)=>value.StartsWith("magnet:",StringComparison.OrdinalIgnoreCase)
        || value.EndsWith(".torrent",StringComparison.OrdinalIgnoreCase) && !Links.Web(value,out _) || Host(value)!="";

    // Keep only the info hash for untrusted directory responses. In particular
    // do not carry file URLs, web seeds or arbitrary tracker addresses into the engine.
    public static string? HashMagnet(string value)
    {
        if(value.Length>16384 || !value.StartsWith("magnet:?",StringComparison.OrdinalIgnoreCase) || value.Any(char.IsControl))
            return null;
        foreach(string field in value[8..].Split('&'))
        {
            if(!field.StartsWith("xt=",StringComparison.OrdinalIgnoreCase))continue;
            string xt=Uri.UnescapeDataString(field[3..]);
            if(Regex.IsMatch(xt,@"\Aurn:btih:(?:[0-9a-f]{40}|[a-z2-7]{32})\z",Options,Limit))
                return "magnet:?xt=urn:btih:"+xt[9..].ToUpperInvariant();
        }
        return null;
    }
    private static string? FirstMagnet(string html)
    {
        var uri=Get(html,@"<a\b[^>]{0,500}?\bhref\s*=\s*[""'](magnet:\?[^""']{1,16384})[""']");
        return HashMagnet(WebUtility.HtmlDecode(uri));
    }

    private async Task<byte[]> Fetch(string url,CancellationToken ct)
    {
        using var limit=CancellationTokenSource.CreateLinkedTokenSource(ct);
        limit.CancelAfter(TimeSpan.FromSeconds(14));
        using var response=await client.GetAsync(url,HttpCompletionOption.ResponseHeadersRead,limit.Token).ConfigureAwait(false);
        if((int)response.StatusCode==429)throw new InvalidDataException("站点暂时限流，请稍后重试。");
        response.EnsureSuccessStatusCode();
        return await Network.ReadLimitedAsync(response.Content,2*1024*1024,limit.Token).ConfigureAwait(false);
    }

    public async Task<BtOption[]> ResolveAsync(string url,BtListing? expected,CancellationToken ct)
    {
        string site=Host(url);
        if(site=="" || !ValidSearch(site,expected?.SearchUrl) || expected!=null && url!=expected.Url)throw new InvalidDataException("不支持该目录地址。");
        byte[] bytes=await Fetch(expected?.SearchUrl??url,ct).ConfigureAwait(false);
        if(site=="YTS")return ParseYts(bytes,Get(url,@"query_term=(tt\d+)"),expected?.Year??0);
        string html;
        if(site=="NNM-Club")
        {
            html=DecodeNnm(bytes);
            if(expected?.SearchUrl!=null)
                return ParseNnm(html,expected.OriginalTitle,expected.Year,Get(url,@"\?t=(\d+)"),expected.Quality);
        }
        else html=Encoding.UTF8.GetString(bytes);
        var name=Plain(Get(html,@"<title[^>]*>(.*?)</title>"));
        if(expected!=null && (!name.Contains(expected.Year.ToString()) || Grade(name)!=expected.Quality ||
            !Display.Key(name).Contains(Display.Key(expected.OriginalTitle))))return [];
        // Ignore suggestions and comments. Never treat their first magnet as
        // a replacement for a vanished link in the primary download block.
        var segment=site=="Rutor"?Get(html,@"<div\s+id=[""']download[""'][^>]*>(.*?)</div>"):html;
        var magnet=FirstMagnet(segment);
        if(magnet==null || name.Length==0)return [];
        return [new(Display.Limit(name,215),site,Grade(name),magnet,expected?.SeedersAtCheck,
            expected?.SizeGB is >0?$"{expected.SizeGB:0.##} GB":null)];
    }

    public async Task<BtOption[]> SearchAsync(string text,int year,bool russian,CancellationToken ct)
    {
        if(!FilmSearch.IsSearchTerm(text))return [];
        if(!russian)
        {
            var json=await Fetch(Yts+"?query_term="+Uri.EscapeDataString(text)+"&limit=20&quality=2160p",ct).ConfigureAwait(false);
            return ParseYts(json,"",year);
        }
        string term=string.Join(" ",Regex.Split(text,@"[^\p{L}\p{N}]+").Where(x=>x.Length>0).Take(3));
        if(term.Length==0)return [];
        var raw=await Fetch("https://rutor.info/search/0/1/0/0/"+Uri.EscapeDataString(term),ct).ConfigureAwait(false);
        return ParseRussian(Encoding.UTF8.GetString(raw),text,year);
    }

    private static string DecodeNnm(byte[] bytes)
    {
        Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
        return Encoding.GetEncoding(1251).GetString(bytes);
    }

    public async Task<BtOption[]> SearchNnmAsync(string text,int year,CancellationToken ct)
    {
        if(!FilmSearch.IsSearchTerm(text))return [];
        var query=WebUtility.UrlEncode(year>0?$"{text} {year}":text);
        var raw=await Fetch("https://nnmclub.to/?q="+query+"&w=title",ct).ConfigureAwait(false);
        return ParseNnm(DecodeNnm(raw),text,year);
    }

    public static BtOption[] ParseNnm(string html,string text,int year,string id="",string quality="")
    {
        var results=new List<BtOption>();
        var key=Display.Key(text);
        if(key.Length==0)return [];
        foreach(var block in Regex.Split(html,@"<td\b[^>]{0,512}\bclass=[""']pcatHead[""'][^>]*>",Options,Limit).Skip(1))
        {
            string heading=Get(block,@"<h2\b[^>]*>(.*?)</h2>");
            string topic=Get(heading,@"href=[""'](?:/forum/)?viewtopic\.php\?t=(\d{1,10})[""']");
            if(topic=="" || id!="" && topic!=id)continue;
            string name=Plain(heading);
            if(!Display.Key(name).Contains(key) || year!=0 && !name.Contains("("+year+")"))continue;
            if(id=="" && !block.Contains("HD, UHD и 3D Кино",StringComparison.OrdinalIgnoreCase))continue;
            string grade=Grade(name);
            if(grade=="" || quality!="" && grade!=quality || name.Contains("upscale",StringComparison.OrdinalIgnoreCase))continue;
            if(Regex.Count(block,@"href\s*=\s*[""']magnet:\?",Options,Limit)!=1 || FirstMagnet(block) is not {} link)continue;
            string count=Plain(Get(block,@"class=[""']seed\s+[^""']+[""'][^>]*>(.*?)</span>"));
            string size=Get(Plain(block),@"(\d+(?:[.,]\d+)?\s*(?:GB|MB|TB|ГБ))\b");
            results.Add(new(Display.Limit(name,215),"NNM-Club",grade,link,int.TryParse(count,out int n)?n:null,size));
        }
        return results.DistinctBy(x=>x.Magnet).OrderByDescending(x=>x.Seeds).Take(20).ToArray();
    }

    public static BtOption[] ParseRussian(string html,string text,int year)
    {
        var list=new List<BtOption>();
        string key=Display.Key(text);
        foreach(Match row in Regex.Matches(html,@"<tr\s+class=[""'](?:tum|gai)[""'][^>]*>(.*?)</tr>",Options,Limit))
        {
            string body=row.Groups[1].Value;
            string title=Plain(Get(body,@"href=[""']/torrent/[0-9]+/[^""']*[""'][^>]*>(.*?)</a>"));
            if(title.Length==0 || !Display.Key(title).Contains(key) || year!=0 && !title.Contains("("+year+")"))continue;
            string grade=Grade(title);
            if(grade=="" || FirstMagnet(body) is not {} link)continue;
            var count=Plain(Get(body,@"<span\s+class=[""']green[""']>(.*?)</span>"));
            var size=Get(Plain(body),@"(\d+(?:[.,]\d+)?\s*(?:GB|MB|TB|ГБ))\b");
            list.Add(new(Display.Limit(title,215),"Rutor",grade,link,int.TryParse(count,out int seeds)?seeds:null,size));
        }
        return list.DistinctBy(x=>x.Magnet).OrderByDescending(x=>x.Seeds).Take(20).ToArray();
    }

    public static BtOption[] ParseYts(byte[] json,string imdb,int year)
    {
        using var doc=JsonDocument.Parse(json);
        static string Field(JsonElement row,string field)=>row.TryGetProperty(field,out var f)?f.ToString():"";
        if(!doc.RootElement.TryGetProperty("data",out var data) || !data.TryGetProperty("movies",out var movies)
            || movies.ValueKind!=JsonValueKind.Array)return [];
        var result=new List<BtOption>();
        foreach(var movie in movies.EnumerateArray())
        {
            string title=Field(movie,"title_english");
            if(title=="")title=Field(movie,"title");
            if(title.Length==0 || imdb!="" && Field(movie,"imdb_code")!=imdb ||
                !int.TryParse(Field(movie,"year"),out int published) || year!=0 && published!=year ||
                !movie.TryGetProperty("torrents",out var versions) || versions.ValueKind!=JsonValueKind.Array)continue;
            foreach(var torrent in versions.EnumerateArray())
            {
                string grade=Field(torrent,"quality");
                if(grade is not ("2160p" or "1440p") || HashMagnet("magnet:?xt=urn:btih:"+Field(torrent,"hash")) is not {} magnet)continue;
                string name=Display.Join($"{Display.Limit(title,110)} ({published})",Field(torrent,"type"),Field(torrent,"video_codec"),
                    Field(torrent,"bit_depth") is {Length:>0} bits?bits+" bit":"");
                result.Add(new(Display.Limit(name,215),"YTS",grade,magnet,
                    int.TryParse(Field(torrent,"seeds"),out int seeds)?seeds:null,Display.Limit(Field(torrent,"size"),28)));
            }
        }
        return result.DistinctBy(x=>x.Magnet).OrderByDescending(x=>x.Seeds).Take(20).ToArray();
    }
}
