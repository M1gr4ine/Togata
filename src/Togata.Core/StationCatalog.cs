using System.Text.Json;

namespace Togata.Core;

public static partial class Catalog
{
    public static readonly SourceRule Recent=new("近年高清长片","https://archive.org/details/opensource_movies");
    public static bool RecentMovie(Film f)=>Station(f)==Recent && f.DurationSeconds>=3600 &&
        !f.Genres.Any(g=>g is "纪录" or "纪录片" or "舞台" or "舞台实录" or "重制") && f.Id!="recent:ia-sky-in-2165";
    public static readonly SourceRule Documentaries=new("NASA 科学纪录片","https://images.nasa.gov/");
    public static readonly SourceRule World=new("互联网档案馆 · 字幕电影","https://archive.org/details/feature_films");
    public static bool Browseable(Film f) => f.Origin==Origin.Personal || f.DurationSeconds is <=0 or >=900;
    // Group by the actual media host, independently of title, language and country.
    public static string ExternalHost(MovieSource s)
    {
        if (!s.KnownSize || s.Rank<720 || !Links.Web(s.Url,out var u) || u.Scheme!="https" || !u.IsDefaultPort) return "";
        return u.Host switch
        {
            "archive.org"=>"互联网档案馆",
            "www.dropbox.com" when OfficialDominion(s.Url)=>"Dropbox",
            "player.vimeo.com" when OfficialVimeo(s.Url)=>"Vimeo",
            "upload.wikimedia.org"=>"维基共享资源",
            "assets.science.nasa.gov" or "svs.gsfc.nasa.gov" or "images-assets.nasa.gov"=>"NASA",
            _=>""
        };
    }

    public static IReadOnlyList<Film> ExternalFilms(IEnumerable<Film> active) =>
        active.Where(f=>f.Origin==Origin.Classics && Browseable(f) &&
            f.Sources.Any(s=>ExternalHost(s)!="" && SameCut(f.DurationSeconds,s.DurationSeconds)))
            .OrderByDescending(RecentMovie).ThenByDescending(f=>Station(f)==Recent)
            .ThenByDescending(f=>Station(f)==Recent?f.Year:0)
            .ThenByDescending(f=>Station(f)!=null).ThenByDescending(f=>f.Subtitles.Any(CaptionChoice.English))
            .ThenByDescending(f=>f.HasAudio).ThenByDescending(f=>f.Year).ToList();

    public static SourceRule? Station(Film f) =>
        f.Id.StartsWith("recent:",StringComparison.Ordinal)?Recent:
        f.Id.StartsWith("modern:svs-",StringComparison.Ordinal)?Nasa:
        f.Id.StartsWith("doc:",StringComparison.Ordinal)?Documentaries:
        f.Id.StartsWith("world:",StringComparison.Ordinal)?World:null;

    internal static bool StationPath(string link,string host,string prefix,out Uri uri)
    {
        uri=null!;
        if (!Links.Web(link,out var u) || u.Scheme!="https" || !u.IsDefaultPort || u.Host!=host ||
            u.Query!="" || u.Fragment!="" || u.UserInfo!="" || !u.AbsolutePath.StartsWith(prefix,StringComparison.Ordinal) ||
            link.Contains('\\') || link.Contains("/../") || link.Contains("/./") ||
            link.Contains("%2e",StringComparison.OrdinalIgnoreCase) || link.Contains("%2f",StringComparison.OrdinalIgnoreCase) ||
            link.Contains("%5c",StringComparison.OrdinalIgnoreCase) || link.Contains("%25",StringComparison.OrdinalIgnoreCase))
            return false;
        uri=u;
        return true;
    }

    internal static bool OfficialDominion(string url)=>System.Text.RegularExpressions.Regex.IsMatch(url,
        @"\Ahttps://www\.dropbox\.com/scl/fi/arwfs8qf1z4gw3m1e51k2/DOMINION-20mbps-25fps-4K-original\.mp4\?rlkey=[\w-]{10,60}&raw=1\z");

    private static bool OfficialVimeo(string url)=>System.Text.RegularExpressions.Regex.IsMatch(url,
        @"\Ahttps://player\.vimeo\.com/progressive_redirect/download/770644720/rendition/(2160|1440)p/umbilical_cord_%282022%29_-_independent_documentary_film_-_english_subtitles%20%28\1p%29\.mp4\?loc=external&signature=[0-9a-f]{32,128}\z");

    private static List<Film> ReadRecent(string content)
    {
        bool Media(Film f,MovieSource s)=>s.KnownSize && s.AudioCodec.Length>0 && s.Bytes>0 &&
            s.DurationSeconds>=3600 && SameCut(f.DurationSeconds,s.DurationSeconds) &&
            (f.Id.StartsWith("recent:ia-",StringComparison.Ordinal) && StationPath(s.Url,"archive.org","/download/",out var ia) && ia.Segments.Length is >=4 and <=6 ||
             f.Id=="recent:world-dominion" && OfficialDominion(s.Url) ||
             f.Id.StartsWith("recent:world-",StringComparison.Ordinal) && StationPath(s.Url,"upload.wikimedia.org","/wikipedia/commons/",out _) ||
             f.Id.StartsWith("recent:docs-",StringComparison.Ordinal) && (OfficialVimeo(s.Url) ||
                 StationPath(s.Url,"images-assets.nasa.gov","/video/",out var doc) && doc.Segments.Length==4));
        return LoadFiles(content,[("stations/recent-archive.json",Origin.Classics),("stations/recent-world.json",Origin.Classics),
                ("stations/recent-docs.json",Origin.Classics)])
            .Where(f=>f.Year>=2018 && f.DurationSeconds>=3600 &&
                f.Sources.Any(s=>s.Rank>=1440) && f.Sources.All(s=>Media(f,s)))
            .Select(f=>f with {Sources=f.Sources.Select(s=>s with {Provider=Recent.Id}).ToArray()}).ToList();
    }

    public static List<Film> ReadStation(string content,SourceRule site)
    {
        if (site==Recent) return ReadRecent(content);
        if (site==Nasa) return ReadNasa(content).Where(Browseable).ToList();
        if (site!=Documentaries && site!=World) return [];
        var file=site==World?"stations/world.json":"stations/documentaries.json";
        bool Media(MovieSource s) => s.KnownSize && s.DurationSeconds>=900 &&
            (site==World?StationPath(s.Url,"archive.org","/download/",out var video) && video.Segments.Length is >=4 and <=6:
             StationPath(s.Url,"images-assets.nasa.gov","/video/",out var doc) && doc.Segments.Length==4);
        return LoadFiles(content,[(file,Origin.Classics)]).Where(f=>Station(f)==site && f.DurationSeconds>=900 &&
            f.Sources.All(Media) && f.Subtitles.Length>0).DistinctBy(f=>f.Id).Select(f=>f with {
                Sources=f.Sources.Select(s=>s with {Provider=site.Id}).ToArray() }).ToList();
    }
}

// A measurement can put a title on a shelf, never provide a playback URL.
// A card from this table goes back through ResolveAsync before it can play.
public sealed class StationGrades
{
    public sealed record Sample(string Site,string Title,int Year,int Width,int Height,int Seconds);
    private readonly Dictionary<string,(Film Card,HashSet<int> Tiers)> _cards=[];
    public IEnumerable<Film> Cards=>_cards.Values.Select(c=>c.Card);
    public static Sample[] Read(string content)
    {
        var path=Path.Combine(content,"stations","quality.json");
        if (!File.Exists(path) || new FileInfo(path).Length>1024*1024) return [];
        return JsonSerializer.Deserialize<Sample[]>(File.ReadAllBytes(path),Catalog.Json)??[];
    }

    public void Reset(IEnumerable<Sample> samples,IEnumerable<SourceRule> enabled,IEnumerable<Film> catalog)
    {
        _cards.Clear();
        var sites=enabled.Select(r=>r.Name).ToHashSet();
        if (sites.Count==0) return;
        // Saved site measurements use the same 5% (minimum one minute)
        // duration window as Android. A fresh search can still check other cuts.
        var titles=catalog.Where(f=>f.Indexed && f.Origin==Origin.Community).ToLookup(f=>(f.Title,f.Year));
        foreach(var s in samples)
        {
            if(!sites.Contains(s.Site) || s.Seconds<900 || s.Width is <1 or >16384 || s.Height is <1 or >16384 ||
               titles[(s.Title,s.Year)].FirstOrDefault() is not { } film ||
               film.DurationSeconds<=0 ||
               Math.Abs((long)film.DurationSeconds-s.Seconds)>Math.Max(60,Math.Min(film.DurationSeconds,s.Seconds)/20)) continue;
            int tier=VideoQuality.Tier(s.Width,s.Height);
            if (tier is not (720 or 1080 or 1440 or 2160)) continue;
            if (!_cards.TryGetValue(film.Identity,out var entry)) _cards[film.Identity]=entry=(film,[]);
            entry.Tiers.Add(tier);
        }
    }

    public int[] For(Film card) => card.Indexed && card.Origin==Origin.Community &&
        _cards.TryGetValue(card.Identity,out var sample) && Catalog.SameCut(card.DurationSeconds,sample.Card.DurationSeconds)
        ? sample.Tiers.OrderDescending().ToArray():[];

    // A manual upgrade check only considers public long films. Never derive
    // provider queries from history, favorites, or personal video files.
    public IEnumerable<Film> UpgradeQueue()=>_cards.Values
        .Where(x=>x.Card.DurationSeconds>=3600 && x.Tiers.Count>0 && x.Tiers.Max()<=1080)
        .OrderBy(x=>x.Tiers.Max()).ThenByDescending(x=>x.Card.Year).Select(x=>x.Card);

    public void Add(Film movie,IEnumerable<MovieSource> active)
    {
        if (movie.Origin!=Origin.Community || movie.Indexed || !Catalog.Browseable(movie)) return;
        var tiers=QualityPolicy.VerifiedGrades(movie,active);
        if (tiers.Length==0) return;
        if (!_cards.TryGetValue(movie.Identity,out var entry))
        {
            if (_cards.Count>=4096) return;
            // Measurements live only for this station selection. Never carry
            // stale playback URLs or subtitles into a later search.
            _cards[movie.Identity]=entry=(movie with {Indexed=true,Sources=[],Subtitles=[]},[]);
        }
        if (Catalog.SameCut(entry.Card.DurationSeconds,movie.DurationSeconds)) entry.Tiers.UnionWith(tiers);
    }

    public IReadOnlyList<Film> Shelf(QualityMode grade,IEnumerable<Film> active,Func<Film,IEnumerable<MovieSource>> eligible)
    {
        return active.Where(Catalog.Browseable).Where(f=>QualityPolicy.ShelfRoute(f,grade,eligible(f))!=null)
            .Concat(Cards.Where(f=>For(f).Contains(grade.Target()))).DistinctBy(f=>f.Identity).ToList();
    }
}
