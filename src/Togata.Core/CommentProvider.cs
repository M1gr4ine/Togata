using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Togata.Core;

public sealed record CommentReference
{
    public string Id { get; init; }="";
    public string Title { get; init; }="";
    public int Year { get; init; }
    public string Bvid { get; init; }="";
    public int Page { get; init; }=1;
    public long Cid { get; init; }
    public int Duration { get; init; }
    public string Name { get; init; }="";
    public bool SameLength(double seconds) => double.IsFinite(seconds) && seconds>0 && Duration>0 &&
        Math.Abs(Duration-seconds)<=Math.Clamp(seconds*.01,5,60);
    public bool IsValid => !string.IsNullOrWhiteSpace(Title) && !string.IsNullOrWhiteSpace(Id) &&
        !string.IsNullOrWhiteSpace(Name) && Bvid is not null && CommentProvider.ValidVideoId(Bvid) &&
        Page>0 && Cid>0 && Year is >=1880 and <=2200 && Duration is >0 and <86400;
}

public sealed record EpisodeResult(string Title,string Episode,long Number);

public sealed class CommentProvider(HttpClient http)
{
    private const string Bili="https://api.bilibili.com/";
    private static readonly Regex VideoId = new(@"^(?:BV[A-Za-z0-9]{10}|(?:av|ep)[1-9][0-9]{0,17})\z",RegexOptions.CultureInvariant|RegexOptions.NonBacktracking);
    public static bool ValidVideoId(string text) => text.Length<=20 && VideoId.IsMatch(text);
    public static IReadOnlyList<CommentReference> ReadIndex(string folder)
    {
        var path=Path.Combine(folder,"comments.json");
        if (!File.Exists(path) || new FileInfo(path).Length>2_000_000) return [];
        var items=JsonSerializer.Deserialize<List<CommentReference>>(File.ReadAllBytes(path),Catalog.Json);
        return items?.Where(r=>r is {IsValid:true}).DistinctBy(r=>(r.Id,r.Cid)).ToList()??[];
    }

    public static IReadOnlyList<CommentReference> Find(IReadOnlyList<CommentReference> index, Film film, double seconds)
    {
        if (film.Origin==Origin.Personal) return [];
        var key=Display.Key(film.Title);
        return index.Where(row => row.Year==film.Year && (row.Id==film.Id || Display.Key(row.Title)==key))
            .OrderBy(row=>Math.Abs(row.Duration-seconds)).ThenBy(row=>row.Page).ToArray();
    }

    public static List<Film> IndexedMovies(IReadOnlyList<CommentReference> index,
        IEnumerable<Film> collection,IEnumerable<Film> features)
    {
        var ids=index.Select(row=>(row.Id,row.Year)).ToHashSet();
        return collection.Concat(features).Where(f=>f.Origin!=Origin.Personal && ids.Contains((f.Id,f.Year)))
            .DistinctBy(f=>f.Identity).ToList();
    }

    public static (string Id,int Page) ParseVideo(string input)
    {
        string value=input.Trim();
        if (value.Length>2048 || value.Any(char.IsControl)) throw new InvalidDataException("请填写 BV 号或 B 站视频链接。");
        int page=1;
        if (Uri.TryCreate(value,UriKind.Absolute,out var url))
        {
            if (url.Scheme is not ("http" or "https") || url.IdnHost is not ("bilibili.com" or "www.bilibili.com" or "m.bilibili.com")
                || !url.IsDefaultPort || url.UserInfo.Length>0) throw new InvalidDataException("请使用原始 B 站视频链接或 BV 号。");
            value=url.AbsolutePath.TrimEnd('/').Split('/').Last();
            foreach(var q in url.Query.TrimStart('?').Split('&'))
                if (q.StartsWith("p=",StringComparison.Ordinal) &&
                    (!int.TryParse(q.AsSpan(2),NumberStyles.None,CultureInfo.InvariantCulture,out page) || page is <1 or >10000))
                    throw new InvalidDataException("无效的分 P 页码。");
        }
        if(!ValidVideoId(value)) throw new InvalidDataException("支持 BV 号、av 号、ep 号或原始视频链接。");
        return (value,page);
    }
    public async Task<CommentReference> ResolveVideoAsync(string input,CancellationToken token)
    {
        var (id,page)=ParseVideo(input);
        bool episode=id.StartsWith("ep",StringComparison.Ordinal);
        var path=episode?"pgc/view/web/season?ep_id="+id[2..]:"x/web-interface/view?"+
            (id.StartsWith("av",StringComparison.Ordinal)?"aid="+id[2..]:"bvid="+id);
        using var json=await ReadJson(new Uri(Bili+path),token).ConfigureAwait(false);
        var root=json.RootElement;
        if (Number(root,"code")!=0 || !root.TryGetProperty(episode?"result":"data",out var item) ||
            !item.TryGetProperty(episode?"episodes":"pages",out var pages) || pages.ValueKind!=JsonValueKind.Array)
            throw new InvalidDataException("视频不存在，或平台没有开放这条数据。");
        foreach(var part in pages.EnumerateArray())
        {
            if (episode?Number(part,"id").ToString(CultureInfo.InvariantCulture)!=id[2..]:Number(part,"page")!=page) continue;
            var cid=Number(part,"cid");
            var duration=Number(part,"duration");
            if(episode) duration=(long)Math.Round(duration/1000.0);
            if(cid<=0 || duration is <=0 or >=86400) continue;
            var title=Text(item,"title");
            var detail=episode?Text(part,"long_title"):pages.GetArrayLength()>1 ? Text(part,"part"):"";
            return new CommentReference {Id="manual",Title=title,Bvid=id,Cid=cid,Page=page,Duration=(int)duration,
                Name=Display.Join(title,detail)};
        }
        throw new InvalidDataException("这个链接没有对应的分 P 或剧集。");
    }

    public async Task<IReadOnlyList<TimedComment>> ReadBiliAsync(long cid,CancellationToken token)
    {
        if(cid<=0) throw new InvalidDataException("无效的弹幕编号。");
        var bytes=await Read(new Uri(Bili+"x/v1/dm/list.so?oid="+cid.ToString(CultureInfo.InvariantCulture)),TimedComments.MaxBytes,token).ConfigureAwait(false);
        return TimedComments.Parse(bytes,token);
    }

    // An optional, operator-supplied, authorized v2 endpoint. Never forward a movie URL
    // or a local path. The official service requires its own application credentials.
    public static Uri ApiRoot(string address)
    {
        address=address.Trim().TrimEnd('/');
        if(address.Length is <9 or >1024 || address.Contains('\\') || address.Any(char.IsControl) ||
            !Uri.TryCreate(address,UriKind.Absolute,out var endpoint) || endpoint.Scheme!="https" ||
            !Network.IsPublicHost(endpoint) || endpoint.Query.Length>0 || endpoint.Fragment.Length>0)
            throw new InvalidDataException("请填写无账号或参数的公开 HTTPS 服务地址。");
        if (!address.EndsWith("/api/v2",StringComparison.OrdinalIgnoreCase)) address+="/api/v2";
        return new Uri(address+"/");
    }

    public async Task<IReadOnlyList<EpisodeResult>> SearchAsync(string address,string title,CancellationToken token)
    {
        if (!FilmSearch.IsSearchTerm(title)) throw new InvalidDataException("请只输入片名。");
        using var json=await ReadJson(new Uri(ApiRoot(address),"search/episodes?anime="+Uri.EscapeDataString(title)),token).ConfigureAwait(false);
        var rows=new List<EpisodeResult>();
        if (!json.RootElement.TryGetProperty("animes",out var animes) || animes.ValueKind!=JsonValueKind.Array) return rows;
        foreach(var anime in animes.EnumerateArray())
        {
            if (!anime.TryGetProperty("episodes",out var eps) || eps.ValueKind!=JsonValueKind.Array) continue;
            foreach(var episode in eps.EnumerateArray())
            {
                long id=Number(episode,"episodeId");
                if(id<=0) continue;
                var name=Text(anime,"animeTitle");
                if(name.Length>0) rows.Add(new(name,Text(episode,"episodeTitle"),id));
                if(rows.Count>=60) return rows;
            }
        }
        return rows;
    }

    public async Task<IReadOnlyList<TimedComment>> ReadEpisodeAsync(string address,long id,CancellationToken token)
    {
        if(id<=0) throw new InvalidDataException("无效的剧集编号。");
        var url=new Uri(ApiRoot(address),"comment/"+id.ToString(CultureInfo.InvariantCulture)+"?withRelated=true&chConvert=0");
        return TimedComments.Parse(await Read(url,TimedComments.MaxBytes,token).ConfigureAwait(false),token);
    }

    private async Task<byte[]> Read(Uri url,int limit,CancellationToken token)
    {
        if (url.Scheme!="https" || !Network.IsPublicHost(url)) throw new InvalidDataException("弹幕地址无效。");
        using var deadline=CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(14));
        using var response=await http.GetAsync(url,HttpCompletionOption.ResponseHeadersRead,deadline.Token).ConfigureAwait(false);
        if(!response.IsSuccessStatusCode) throw new InvalidDataException("弹幕服务暂不可用，或需要授权。");
        return await Network.ReadLimitedAsync(response.Content,limit,deadline.Token).ConfigureAwait(false);
    }
    private async Task<JsonDocument> ReadJson(Uri url,CancellationToken token) =>
        JsonDocument.Parse(await Read(url,2*1024*1024,token).ConfigureAwait(false),new(){MaxDepth=24});
    private static string Text(JsonElement element,string key) => element.TryGetProperty(key,out var raw) &&
        raw.ValueKind==JsonValueKind.String && raw.GetString() is {Length:<=280} s ? s.Trim() : "";
    private static long Number(JsonElement element,string key)
    {
        if(element.ValueKind==JsonValueKind.Object && element.TryGetProperty(key,out var raw) && raw.ValueKind is JsonValueKind.Number or JsonValueKind.String
            && long.TryParse(raw.ToString(),NumberStyles.Integer,CultureInfo.InvariantCulture,out var n)) return n;
        return -1;
    }
}
