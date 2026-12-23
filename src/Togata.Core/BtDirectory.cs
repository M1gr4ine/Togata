using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Togata.Core;

// Site labels are discovery hints only. They never enter GradeIndex or a MovieSource.
public sealed record BtListing(string Title,string OriginalTitle,int Year,string Imdb,string Url,
    string Quality,string Provider,int? SeedersAtCheck=null,double? SizeGB=null,string? SearchUrl=null,
    int DurationSeconds=0,int GradeMask=0,int UpgradeFrom=0)
{
    internal static bool ValidImdb(string id) => id.Length is >= 9 and <= 12 &&
        id.StartsWith("tt", StringComparison.Ordinal) && !id.AsSpan(2).ContainsAnyExceptInRange('0', '9');

    public int Grades=>GradeMask!=0?GradeMask:Bit(Quality);
    public static int Bit(string grade)=>grade switch {"2160p"=>8,"1440p"=>4,"1080p"=>2,"720p"=>1,_=>0};
    public static string Label(string grade)=>grade switch {"2160p"=>"4K","1440p"=>"2K",_=>grade};
    public static readonly IReadOnlyList<string> Tiers=["2160p","1440p","1080p","720p"];
    public bool Has(string? grade)=>string.IsNullOrEmpty(grade) || (Grades&Bit(grade))!=0;
}

public sealed record BtTitle(string Title,string OriginalTitle,int Year,BtListing[] Listings)
{
    public string Region {get;init;}="";
    public string[] Genres {get;init;}=[];
    public int Grades {get;}=Listings.Aggregate(0,(mask,l)=>mask|l.Grades);
    public int RussianGrades {get;}=Listings.Where(l=>l.Provider!="YTS").Aggregate(0,(mask,l)=>mask|l.Grades);
    public int UpgradeFrom {get;}=Listings.Max(l=>l.UpgradeFrom);
    public int DurationSeconds {get;}=Listings.Max(l=>l.DurationSeconds);
    public int Minutes=>DurationSeconds/60;
    internal string? UniqueImdb()
    {
        string? id = null;
        foreach (var listing in Listings)
        {
            if (string.IsNullOrEmpty(listing.Imdb)) continue;
            if (id != null && id != listing.Imdb) return null;
            id = listing.Imdb;
        }
        return id != null && BtListing.ValidImdb(id) ? id : null;
    }

    private IEnumerable<string> Names()
    {
        yield return Title;
        if (OriginalTitle != Title) yield return OriginalTitle;
        foreach (var listing in Listings)
        {
            if (listing.Title != Title) yield return listing.Title;
            if (listing.OriginalTitle != OriginalTitle) yield return listing.OriginalTitle;
        }
    }

    internal IEnumerable<string> AliasKeys() =>
        Names().Select(Display.Key).Where(key => key.Length > 0).Distinct(StringComparer.Ordinal);

    private readonly string search=string.Join('|',Listings.SelectMany(l=>new[]{Display.Key(l.Title),
        Display.Key(l.OriginalTitle),l.Imdb}).Distinct());
    internal static Func<BtTitle,bool> Matcher(string input)
    {
        if(string.IsNullOrWhiteSpace(input))return _=>true;
        var (text,year)=FilmSearch.SplitTitle(input);
        var key=Display.Key(text);
        int? release = int.TryParse(key, out int value) && value.ToString() == key ? value : null;
        return t=>(year==0 || year==t.Year) && key.Length>0 &&
            (t.search.Contains(key,StringComparison.Ordinal) || release==t.Year ||
             (key,t.Year) is ("阿凡达2",2022) or ("阿凡达3",2025) && t.Title.StartsWith("阿凡达"));
    }
    public bool Upgrade(string? tier,bool russian)
    {
        if(UpgradeFrom==0 || !Includes(tier,russian))return false;
        int mask=string.IsNullOrEmpty(tier)?(russian?RussianGrades:Grades):BtListing.Bit(tier);
        return (mask & (UpgradeFrom==720?14:12))!=0;
    }
    public bool Includes(string? tier,bool russian=false)=>string.IsNullOrEmpty(tier)
        ?!russian || RussianGrades!=0:((russian?RussianGrades:Grades)&BtListing.Bit(tier))!=0;
}

public sealed record BtOption(string Name,string Provider,string Quality,string Magnet,int? Seeds=null,string? Size=null)
{
    public bool HasManifest { get; init; }
    public string Description=>Display.Join(Provider,Quality.Length==0?null:"标称 "+BtListing.Label(Quality),
        Size,Seeds==null?null:$"站报做种 {Seeds}");
}

public sealed class BtDirectory(HttpClient client)
{
    private sealed class Shared
    {
        internal readonly SharedRequests<(string Source,string Text,int Year),BtOption[]> Searches=
            new(TimeSpan.FromSeconds(20),result=>result.Length>0);
        internal readonly SharedRequests<string,byte[]> Pages=
            new(TimeSpan.Zero,_=>false);
        internal readonly SharedRequests<string,byte[]> Manifests=
            new(TimeSpan.Zero,_=>false);
    }
    private static readonly System.Runtime.CompilerServices.ConditionalWeakTable<HttpClient,Shared> SharedByClient=new();
    private Shared Scope=>SharedByClient.GetValue(client,static _=>new Shared());
    private const string Yts="https://movies-api.accel.li/api/v2/list_movies.json";
    private const string ManifestBase="https://yts.pw/torrent/download/";
    private static string? ManifestAddress(string magnet)
    {
        if(HashMagnet(magnet) is not {} clean || clean!=magnet)return null;
        var id=clean[(clean.LastIndexOf(':')+1)..];
        return id.Length==40 ? ManifestBase+id : null;
    }

    // Never follow a URL supplied by a listing. Rebuild the exact approved
    // address from the release identity. The engine rechecks the info hash.
    public async Task<byte[]> ReadManifestAsync(BtOption option,CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        if(!option.HasManifest || option.Provider!="YTS" || ManifestAddress(option.Magnet) is not {} address)return [];
        var result=await Scope.Manifests.Get(address,token=>FetchManifest(address,token),ct).ConfigureAwait(false);
        return result.ToArray();
    }

    private async Task<byte[]> FetchManifest(string address,CancellationToken ct)
    {
        using var deadline=CancellationTokenSource.CreateLinkedTokenSource(ct);
        deadline.CancelAfter(TimeSpan.FromSeconds(8));
        try
        {
            using var response=await client.GetAsync(address,HttpCompletionOption.ResponseHeadersRead,deadline.Token).ConfigureAwait(false);
            if(!response.IsSuccessStatusCode)return [];
            var bytes=await Network.ReadLimitedAsync(response.Content,2*1024*1024,deadline.Token).ConfigureAwait(false);
            if(bytes.Length==0 || bytes[0]!='d')throw new InvalidDataException("返回的种子清单格式异常。");
            return bytes;
        }
        catch(OperationCanceledException) when(!ct.IsCancellationRequested){return [];}
        catch(HttpRequestException) when(!ct.IsCancellationRequested){return [];}
    }

    private static readonly TimeSpan Limit=TimeSpan.FromMilliseconds(450);
    private const RegexOptions Options=RegexOptions.IgnoreCase|RegexOptions.CultureInvariant|RegexOptions.Singleline;
    private static string Get(string text,string pattern)=>Regex.Match(text,pattern,Options,Limit).Groups[1].Value;
    private static string Plain(string text)=>Regex.Replace(WebUtility.HtmlDecode(
        Regex.Replace(text,@"<[^>]{1,4096}>"," ",Options,Limit)),@"\s+"," ",Options,Limit).Trim();
    // Explicit encode height takes precedence over source-disc marketing
    // labels, e.g. "UHD BDRip [1440p] [4K, HDR10]".
    private static string Grade(string s)
    {
        string encoded=Get(s,@"(?<!\d)(2160p|1440p|1080p|720p)\b").ToLowerInvariant();
        if(encoded!="")return encoded;
        return Regex.IsMatch(s,@"(?<!\d)(?:3840\s*[x×]\s*\d{4}|4K\b)",Options,Limit)?"2160p":
            Regex.IsMatch(s,@"(?<!\d)2560\s*[x×]\s*1440",Options,Limit)?"1440p":"";
    }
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

    public static BtTitle[] Read(string directory,bool expanded=true)
    {
        var items=new List<BtListing>();
        foreach(string name in new[]{"bt-russia","bt-international","bt-qhd","bt-upgrades"})
        {
            var file=Path.Combine(directory,"stations",name+".json");
            if(!File.Exists(file) || new FileInfo(file).Length>3000000)continue;
            try
            {
                var rows=JsonSerializer.Deserialize<BtListing[]>(File.ReadAllBytes(file),Catalog.Json)??[];
                foreach(var row in rows)
                {
                    if(row is not {Title.Length:>0 and <=120, OriginalTitle.Length:>0 and <=160, Year:>=1888 and <=2100,
                        Quality:"2160p" or "1440p", Imdb:not null, Url.Length:>0, Provider.Length:>0} ||
                        (name=="bt-upgrades" && row.DurationSeconds<3600) || row.GradeMask!=0 ||
                        Host(row.Url)!=row.Provider || !ValidSearch(row.Provider,row.SearchUrl) || !FilmSearch.IsSearchTerm(row.Title) ||
                        !FilmSearch.IsSearchTerm(row.OriginalTitle))continue;
                    if(row.Provider=="YTS" && (!BtListing.ValidImdb(row.Imdb) ||
                        Get(row.Url,@"query_term=(tt\d+)")!=row.Imdb))continue;
                    items.Add(row);
                }
            }
            catch(Exception ex) when(ex is IOException or UnauthorizedAccessException or JsonException){}
        }
        if(expanded)
        {
            var large=Features(directory);
            var known=large.Select(l=>l.Imdb).ToHashSet();
            items.RemoveAll(l=>l.Provider=="YTS" && known.Contains(l.Imdb));
            items.AddRange(large);
        }
        // English title and release year join Russian and international entries
        // even when the Chinese translations differ. Preserve both aliases.
        var aliases=items.GroupBy(x=>(Display.Key(x.Title),x.Year))
            .ToDictionary(g=>g.Key,g=>Display.Key(g.First().OriginalTitle));
        return items.DistinctBy(x=>x.Url).GroupBy(x=>(aliases[(Display.Key(x.Title),x.Year)],x.Year))
            .Select(g=>new BtTitle((g.FirstOrDefault(l=>l.Title!=l.OriginalTitle)??g.First()).Title,
                g.First().OriginalTitle,g.Key.Year,g.ToArray()))
            .OrderByDescending(g=>g.UpgradeFrom>0)
            .ThenByDescending(g=>g.Year>=2021)
            .ThenByDescending(g=>g.Listings.Any(l=>l.Provider!="YTS" && l.DurationSeconds==0))
            .ThenByDescending(g=>g.Includes("2160p")).ToArray();
    }

    // Compact IMDb, original title, translated title, year, minutes, grade bits,
    // and previous measured grade. No external URL or hash is taken from this file.
    private static List<BtListing> Features(string directory)
    {
        var path=Path.Combine(directory,"stations","bt-features.json");
        var list=new List<BtListing>();
        try
        {
            if(!File.Exists(path) || new FileInfo(path).Length>8*1024*1024)return list;
            using var stream=File.OpenRead(path);
            using var doc=JsonDocument.Parse(stream);
            if(doc.RootElement.ValueKind!=JsonValueKind.Array)return list;
            foreach(var f in doc.RootElement.EnumerateArray())
            {
                if(f.ValueKind!=JsonValueKind.Array || f.GetArrayLength()!=7 ||
                    f[0].ValueKind!=JsonValueKind.String || f[1].ValueKind!=JsonValueKind.String ||
                    f[2].ValueKind!=JsonValueKind.String || f[3].ValueKind!=JsonValueKind.Number ||
                    f[4].ValueKind!=JsonValueKind.Number || f[5].ValueKind!=JsonValueKind.Number ||
                    f[6].ValueKind!=JsonValueKind.Number || !f[3].TryGetInt32(out int year) || year is <1888 or >2100 ||
                    !f[4].TryGetInt32(out int minutes) || minutes is <60 or >600 ||
                    !f[5].TryGetInt32(out int mask) || mask is <1 or >15 ||
                    !f[6].TryGetInt32(out int prior) || prior is not (0 or 720 or 1080))continue;
                string id=f[0].GetString()!,original=f[1].GetString()!,title=f[2].GetString()!;
                if(title.Length==0)title=original;
                if(!BtListing.ValidImdb(id) || !FilmSearch.IsSearchTerm(title) ||
                    !FilmSearch.IsSearchTerm(original))continue;
                list.Add(new(title,original,year,id,Yts+"?query_term="+id+"&limit=5",
                    BtListing.Tiers.First(t=>(mask&BtListing.Bit(t))!=0),"YTS",DurationSeconds:minutes*60,
                    GradeMask:mask,UpgradeFrom:prior));
            }
        }
        catch(Exception ex) when(ex is IOException or UnauthorizedAccessException or JsonException){}
        return list;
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

    // Only catalogue browsing joins in-flight reads. Verification, playback
    // and pasted links always take the independent ResolveAsync path.
    public Task<BtOption[]> BrowseVersionsAsync(BtListing listing,CancellationToken ct)=>
        ResolveCore(listing.Url,listing,true,ct);

    public Task<BtOption[]> ResolveAsync(string url,BtListing? expected,CancellationToken ct)=>
        ResolveCore(url,expected,false,ct);

    private async Task<BtOption[]> ResolveCore(string url,BtListing? expected,bool browse,CancellationToken ct)
    {
        string site=Host(url);
        if(site=="" || !ValidSearch(site,expected?.SearchUrl) || expected!=null && url!=expected.Url)throw new InvalidDataException("不支持该目录地址。");
        string address=expected?.SearchUrl??url;
        // Multiple NNM topics can share one search page. Validate each topic separately.
        byte[] bytes=browse
            ?await Scope.Pages.Get(address,token=>Fetch(address,token),ct).ConfigureAwait(false)
            :await Fetch(address,ct).ConfigureAwait(false);
        ct.ThrowIfCancellationRequested();
        if(site=="YTS")return ParseYts(bytes,Get(url,@"query_term=(tt\d+)"),expected?.Year??0,expected?.DurationSeconds??0);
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
        ct.ThrowIfCancellationRequested();
        if(!FilmSearch.IsSearchTerm(text))return [];
        var options=await Scope.Searches.Get((russian?"rutor":"yts",text,year),
            token=>SearchCore(text,year,russian,token),ct).ConfigureAwait(false);
        return options.ToArray();
    }

    private async Task<BtOption[]> SearchCore(string text,int year,bool russian,CancellationToken ct)
    {
        if(!russian)
        {
            var json=await Fetch(Yts+"?query_term="+Uri.EscapeDataString(text)+"&limit=20",ct).ConfigureAwait(false);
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
        ct.ThrowIfCancellationRequested();
        if(!FilmSearch.IsSearchTerm(text))return [];
        var options=await Scope.Searches.Get(("nnm",text,year),
            token=>SearchNnmCore(text,year,token),ct).ConfigureAwait(false);
        return options.ToArray();
    }

    private async Task<BtOption[]> SearchNnmCore(string text,int year,CancellationToken ct)
    {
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

    public static BtOption[] ParseYts(byte[] json,string imdb,int year,int seconds=0)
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
            bool timed=int.TryParse(Field(movie,"runtime"),out int minutes);
            if(timed && minutes is <60 or >600 || !timed && (seconds>0 || imdb=="") ||
                seconds>0 && Math.Abs(minutes*60-seconds)>Math.Max(180,seconds/20))continue;
            foreach(var torrent in versions.EnumerateArray())
            {
                string grade=Field(torrent,"quality");
                if(BtListing.Bit(grade)==0 || HashMagnet("magnet:?xt=urn:btih:"+Field(torrent,"hash")) is not {} magnet)continue;
                string name=Display.Join($"{Display.Limit(title,110)} ({published})",Field(torrent,"type"),Field(torrent,"video_codec"),
                    Field(torrent,"bit_depth") is {Length:>0} bits?bits+" bit":"");
                result.Add(new(Display.Limit(name,215),"YTS",grade,magnet,
                    int.TryParse(Field(torrent,"seeds"),out int seeds)?seeds:null,Display.Limit(Field(torrent,"size"),28))
                {
                    HasManifest=ManifestAddress(magnet) is {} address &&
                        address.Equals(Field(torrent,"url"),StringComparison.OrdinalIgnoreCase)
                });
            }
        }
        return result.DistinctBy(x=>x.Magnet).OrderByDescending(x=>BtListing.Bit(x.Quality)).ThenByDescending(x=>x.Seeds).Take(60).ToArray();
    }
}
