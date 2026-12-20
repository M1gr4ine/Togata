using System.Collections.Concurrent;
using System.Text.Json;
using System.Text.RegularExpressions;
using Togata.Providers;

namespace Togata.Core;

public sealed record FeedPage(string Provider,string Genre,int Number,int Pages,int Listed,IReadOnlyList<Film> Films,string? Error=null);

public sealed class CinemaIndex(HttpClient client)
{
    private readonly ConcurrentDictionary<string,Dictionary<string,int>> _categories=new();
    private readonly ConcurrentDictionary<(string Provider,string Genre,int Page),(FeedPage Value,long When)> _pages=new();
    private readonly SemaphoreSlim _connections=new(5);
    public static readonly string[] Genres=["剧情","科幻","动作","动画","喜剧","爱情","悬疑","犯罪","恐怖","战争","纪录","惊悚","历史","灾难"];
    private static readonly string[] Mix=["科幻","剧情","动作","动画","喜剧","爱情","悬疑","犯罪","纪录","惊悚","战争","恐怖"];
    private static readonly Regex Skip=new(@"成人|色情|无码|写真|伦理片|色情片|解说|预告|花絮|抢先版|枪版|预告片|预告版|枪先版|泄露版",RegexOptions.CultureInvariant);

    public static IReadOnlyList<Film> ReadFeatures(string content)
    {
        string path=Path.Combine(content,"discover.json");
        if (!File.Exists(path)) return [];
        if (new FileInfo(path).Length>16*1024*1024) throw new InvalidDataException("电影目录过大");
        static bool Valid(Film f) => f!=null && f.Title.Length is >0 and <=120 && f.Year is >=1880 and <=2100
            && f.Id.StartsWith("feature:",StringComparison.Ordinal) &&
            (f.Title is "爱的成人式" or "预告犯" || !Skip.IsMatch(f.Title)) && !f.Genres.Any(g=>g==null || Skip.IsMatch(g));
        static string Image(string link,string root)
        {
            if(link.Length==0) return "";
            if(Links.IsPublicWeb(link) && link.StartsWith("https://",StringComparison.OrdinalIgnoreCase)) return link;
            if(!link.StartsWith("images/discover/",StringComparison.Ordinal)) return "";
            string dir=Path.GetFullPath(Path.Combine(root,"images","discover"))+Path.DirectorySeparatorChar;
            var file=Path.GetFullPath(Path.Combine(root,link));
            return file.StartsWith(dir,StringComparison.OrdinalIgnoreCase) && File.Exists(file) ? file : "";
        }
        var raw=JsonSerializer.Deserialize<Film[]>(File.ReadAllBytes(path),Catalog.Json)??[];
        return raw.Where(Valid).Select(f=>f with {Origin=Origin.Community,Indexed=true,
            Poster=Image(f.Poster,content), Backdrop=Image(f.Backdrop,content),Website="",Sources=[],Subtitles=[]})
            .DistinctBy(x=>x.Identity).DistinctBy(x=>x.Id).Take(20_000).ToArray();
    }

    public async IAsyncEnumerable<FeedPage> BrowseAsync(IReadOnlyList<SourceRule> rules,string genre,int page,
        [System.Runtime.CompilerServices.EnumeratorCancellation] CancellationToken token=default)
    {
        if(page is <1 or >100000) throw new ArgumentOutOfRangeException(nameof(page));
        if(genre!="综合" && !Genres.Contains(genre)) throw new ArgumentOutOfRangeException(nameof(genre));
        using var lifetime=CancellationTokenSource.CreateLinkedTokenSource(token);
        var work=rules.DistinctBy(x=>x.Id).Take(12).Select((rule,index)=>Fetch(rule,index,genre,page,lifetime.Token)).ToList();
        try
        {
            while(work.Count>0)
            {
                var complete=await Task.WhenAny(work).ConfigureAwait(false);
                work.Remove(complete);
                token.ThrowIfCancellationRequested();
                yield return await complete.ConfigureAwait(false);
            }
        }
        finally { await lifetime.CancelAsync().ConfigureAwait(false); }
    }

    private async Task<FeedPage> Fetch(SourceRule rule,int rank,string genre,int page,CancellationToken token)
    {
        var key=(rule.Id,genre,page);
        if(_pages.TryGetValue(key,out var cache) && Environment.TickCount64-cache.When<240_000) return cache.Value;
        await _connections.WaitAsync(token).ConfigureAwait(false);
        try
        {
            using var stop=CancellationTokenSource.CreateLinkedTokenSource(token);
            stop.CancelAfter(11000);
            var source=new MacCmsProvider(client,rule.Url);
            if(!_categories.TryGetValue(rule.Id,out var cats))
            {
                cats=await source.CategoriesAsync(stop.Token).ConfigureAwait(false);
                if (cats.Count>0) _categories[rule.Id]=cats;
            }
            string group=genre;
            int pageAt=page, cycle=1;
            if(genre=="综合" && cats.Count>0)
            {
                var mix=Mix.Where(cats.ContainsKey).ToArray();
                if (mix.Length==0) return new(rule.Name,genre,page,0,0,[]);
                group=mix[(rank+page-1)%mix.Length];
                pageAt=(page-1)/mix.Length+1;
                cycle=mix.Length;
            }
            if(!cats.TryGetValue(group,out int number)) return new(rule.Name,genre,page,0,0,[]);
            var data=await source.BrowseAsync(number,pageAt,stop.Token).ConfigureAwait(false);
            var films=data.Movies.Where(x=>x.Year is >=1880 and <=2100 && (x.Title is "爱的成人式" or "预告犯" || !Skip.IsMatch(x.Title)) &&
                (x.DurationSeconds<=0 || x.DurationSeconds>=rule.MinimumSeconds))
                .Select(x=>Film.FromProvider(x,Origin.Community,rule.Id,rule.Name))
                .Select(x=>x with {Indexed=true,Genres=new[]{group}.Concat(x.Genres).Distinct().Take(4).ToArray(),
                    Sources=x.Sources.Where(s=>s.Url.StartsWith("https://",StringComparison.OrdinalIgnoreCase))
                        .Select(s=>s with {Height=0,Width=0}).ToArray()})
                .Where(x=>x.Sources.Length>0).ToList();
            int pages=data.PageCount<=0?0:(int)Math.Min(100000, (data.PageCount-1L)*cycle + (page-1)%cycle + 1);
            var result=new FeedPage(rule.Name,group,page,pages,data.Total,films);
            if(_pages.Count>=72)
                foreach(var old in _pages.OrderBy(x=>x.Value.When).Take(12)) _pages.TryRemove(old.Key,out _);
            _pages[key]=(result,Environment.TickCount64);
            return result;
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) {throw;}
        catch (Exception e) when(e is OperationCanceledException or InvalidDataException or ArgumentException or
            HttpRequestException or IOException or NotSupportedException or FormatException or JsonException or RegexMatchTimeoutException)
        { return new(rule.Name,genre,page,0,0,[],e is OperationCanceledException?"连接超时":"目录不可用"); }
        finally {_connections.Release();}
    }
    public void Reset() { _pages.Clear(); _categories.Clear(); }

    public static bool SameTitle(Film candidate,Film target)
    {
        if(target.Year>0 && candidate.Year!=target.Year) return false;
        static bool Match(string a,string b)=>a.Length!=0 && b.Length!=0 && Display.Key(a) is { Length:>0 } key && key==Display.Key(b);
        return Match(candidate.Title,target.Title) || Match(candidate.Title,target.OriginalTitle) ||
               Match(candidate.OriginalTitle,target.Title) || Match(candidate.OriginalTitle,target.OriginalTitle);
    }

    public static Film Enrich(Film seed,IEnumerable<Film> validated)
    {
        var candidates=validated.Where(f=>!f.Indexed && SameTitle(f,seed) && f.Sources.Any(s=>s.Verified)).ToArray();
        var routes=candidates.SelectMany(f=>f.Sources).Where(s=>s.Verified).DistinctBy(s=>s.Url).ToArray();
        if(routes.Length==0) return seed;
        var m=Catalog.Merge(candidates).First();
        return seed with {Indexed=false,Sources=routes,
            DurationSeconds=seed.DurationSeconds>0?seed.DurationSeconds:m.DurationSeconds,
            Director=seed.Director.Length>0?seed.Director:m.Director,
            OriginalTitle=seed.OriginalTitle.Length>0?seed.OriginalTitle:m.OriginalTitle,
            Region=seed.Region.Length>0?seed.Region:m.Region,
            Poster=seed.Poster.Length>0?seed.Poster:m.Poster,
            Description=seed.Description.Length>0?seed.Description:m.Description};
    }

    public static bool InRegion(string place,string filter) => filter switch
    {
        "不限地区" or "全部" => true,
        "华语"=>new[]{"中国","大陆","内地","香港","台湾","澳门","华语"}.Any(place.Contains),
        "欧美"=>new[]{"美国","加拿大","英国","法国","意大利","西班牙","德国","欧洲","欧美","瑞典","荷兰","爱尔兰","俄罗斯","丹麦","挪威","比利时","波兰","保加利亚","澳大利亚","新西兰"}.Any(place.Contains),
        "日韩"=>new[]{"日本","韩国","日韩"}.Any(place.Contains),
        "其他"=>!(InRegion(place,"华语")||InRegion(place,"欧美")||InRegion(place,"日韩")),
        _=>place.Contains(filter)
    };

    public static bool InPeriod(int year,string filter) => filter switch
    {
        "不限年代" or "全部"=>true,
        "近两年"=>year>=DateTime.Today.Year-1 && year<=DateTime.Today.Year,
        "2020 年代"=>year is >=2020 and <2030,
        "2010 年代"=>year is >=2010 and <2020,
        "2000 年代"=>year is >=2000 and <2010,
        "90 年代"=>year is >=1990 and <2000,
        "更早"=>year is >0 and <1990,
        _=>false
    };
}
