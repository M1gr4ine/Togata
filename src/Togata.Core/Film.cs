using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Togata.Providers;

namespace Togata.Core;

public enum Origin { Studio, Classics, Community, Personal }
public enum QualityMode { Highest, Hd, Economy, Qhd, Uhd }

public sealed record MovieSource
{
    public string Label { get; init; } = "";
    public string Url { get; init; } = "";
    public int Height { get; init; }
    public int Width { get; init; }
    public string Codec { get; init; } = "";
    public string AudioCodec { get; init; } = "";
    public string Hdr { get; init; } = "";
    public int BitDepth { get; init; }
    public double Fps { get; init; }
    public int DurationSeconds { get; init; }
    public long Bytes { get; init; }
    public string Provider { get; init; } = "";
    public int StartupMs { get; init; }
    public bool Verified { get; init; }
    public bool Measured { get; init; }
    // An HLS master alone is not a playback cache key. Persist the selected variant with history.
    [JsonIgnore] public string? TorrentInput { get; init; }
    [JsonIgnore] public BtOption? TorrentOption { get; init; }
    [JsonIgnore] public BtEdition? BtEdition { get; init; }
    public int TargetHeight { get; init; }
    [JsonIgnore] public string MasterRevision { get; init; } = "";
    [JsonIgnore] internal int[] RelatedTiers { get; init; } = [];
    [JsonIgnore] public long CheckedUntil { get; init; }
    [JsonIgnore] public int[] AvailableTiers { get; init; } = [];
    // Only samples from the current HLS check may vouch for another rendition.
    [JsonIgnore] public int[] MeasuredTiers { get; init; } = [];
    [JsonIgnore] public int Discontinuities { get; init; }
    [JsonIgnore] public int OpeningKbps { get; init; }
    // A timestamp reset is legal HLS. Only treat frequent resets as a tie-breaker
    // within one quality grade. They neither prove an ad nor invalidate a film.
    [JsonIgnore] public bool FrequentResets => Discontinuities>=20 && DurationSeconds>0 &&
        (long)Discontinuities*60>=DurationSeconds;
    [JsonIgnore] public string RateLabel => Megabits>0 ? $"{Megabits:0.##} Mb/s" :
        OpeningKbps>0 ? $"首段 {OpeningKbps/1000d:0.##} Mb/s" : "";
    [JsonIgnore] public string TimelineLabel => FrequentResets ? $"时间轴重置 {Discontinuities} 次" : "";
    [JsonIgnore] public bool Local => Path.IsPathFullyQualified(Url);
    [JsonIgnore] public bool IsHls => Links.Web(Url, out var u) && u.AbsolutePath.EndsWith(".m3u8", StringComparison.OrdinalIgnoreCase);
    [JsonIgnore] public string Quality => Width>0 && Height>0 ? QualityPolicy.Name(Rank) : Display.Resolution(Width,Height);
    [JsonIgnore] public string Format => Display.Join(Codec, Hdr.Length>0 ? "HDR "+Hdr : "",
        BitDepth>8 ? BitDepth+" bit" : "", Fps>0 ? $"{Fps:0.##} fps" : "", AudioCodec);
    [JsonIgnore] public int Rank => VideoQuality.Tier(Width,Height);
    [JsonIgnore] public bool KnownSize => Width>0 && Height>0 && (Measured || Local);
    [JsonIgnore] public double Megabits => DurationSeconds>0 && Bytes>0 ? Bytes / 125000d / DurationSeconds : 0;

    public static IEnumerable<MovieSource> RankFor(IEnumerable<MovieSource> sources, QualityMode mode, Func<string,int>? warmPriority=null)
        => QualityPolicy.Rank(sources, mode, warmPriority);
}

public sealed record Subtitle(string Label, string Url, string Language="",string Encoding="");

public sealed record Film
{
    public string Id { get; init; } = "";
    public string Title { get; init; } = "";
    public string Language { get; init; } = "";
    public string OriginalTitle { get; init; } = "";
    public string Director { get; init; } = "";
    public string Region { get; init; } = "";
    public bool Indexed { get; init; }
    public int Year { get; init; }
    public int DurationSeconds { get; init; }
    public string[] Genres { get; init; } = [];
    public string Poster { get; init; } = "";
    public string Backdrop { get; init; } = "";
    public string Description { get; init; } = "";
    public string Website { get; init; } = "";
    public string Credit { get; init; } = "";
    public MovieSource[] Sources { get; init; } = [];
    public Subtitle[] Subtitles { get; init; } = [];
    public Origin Origin { get; init; }
    [JsonIgnore] public bool HasAudio => Sources.Any(s=>s.AudioCodec.Length>0);
    [JsonIgnore] public bool SilentCopy => Id.StartsWith("commons:",StringComparison.Ordinal) && !HasAudio;
    [JsonIgnore] public string Meta => Display.Join(Year > 0 ? Year.ToString() : "", Display.Runtime(DurationSeconds), SilentCopy?"无声轨":"",Region, string.Join(" / ", Genres.Take(3)));
    [JsonIgnore] public string Badge => Sources.Where(s=>s.KnownSize).MaxBy(s => s.Rank)?.Quality ?? "";
    // Cache derived keys outside the record. Copies made with 'with' have their own keys.
    private sealed class Keys(Film f)
    {
        public readonly string Identity=f.Year is >=1880 and <=2200 && f.Origin!=Origin.Personal
            ? Display.Key(f.Title)+":"+f.Year : f.Id;
        public string Search => field ??= Display.Key(string.Join(" ", new[]{f.Title,f.OriginalTitle,f.Director,f.Year.ToString()}.Concat(f.Genres)));
        public string ByYear => field ??= Display.Key(f.Title+f.Year);
    }
    private static readonly System.Runtime.CompilerServices.ConditionalWeakTable<Film,Keys> Lookup=new();
    private Keys IndexKeys => Lookup.GetValue(this,static f=>new(f));
    [JsonIgnore] public string SearchKey => IndexKeys.Search;
    [JsonIgnore] public string Identity => IndexKeys.Identity;
    internal string TitleAndYear => IndexKeys.ByYear;

    public static Film FromProvider(ProviderFilm item, Origin origin, string provider, string name)
    {
        var id = origin == Origin.Community && item.Year > 0
            ? "online:" + Links.Hash(Display.Key(item.Title) + item.Year)
            : item.Id;
        return new()
        {
            Id = id, Origin = origin, Title = item.Title, OriginalTitle = item.OriginalTitle,
            Director = item.Director, Year = item.Year, DurationSeconds = item.DurationSeconds, Region=item.Region,
            Description = item.Description, Genres = item.Genres.Take(5).ToArray(),
            Website = item.Website, Poster = Links.IsPublicWeb(item.Poster) ? item.Poster : "",
            Sources = item.Sources.Where(s => Links.IsPublicWeb(s.Url)).Select(s => new MovieSource
            {
                Label = origin == Origin.Community ? Display.Join(name, s.Label) : s.Label,
                Provider = provider, Url = s.Url, Height = s.Height, Bytes = s.Bytes, Codec = s.Codec
            }).ToArray()
        };
    }

    public static Film FromFileOrUrl(string value, string? title = null)
    {
        bool local = !Links.Web(value, out var url);
        if (local && (!Links.IsMovieFile(value) || !File.Exists(value)))
            throw new InvalidDataException("请选择本机电影文件或输入 HTTP(S) 视频直链。");
        var fileName = local ? Path.GetFileNameWithoutExtension(value) :
            Uri.UnescapeDataString(Path.GetFileNameWithoutExtension(url!.AbsolutePath));
        return new()
        {
            Id = "personal:" + Links.Hash(local ? value.ToUpperInvariant() : value),
            Title = !string.IsNullOrWhiteSpace(title) ? title.Trim() : !string.IsNullOrWhiteSpace(fileName) ? fileName : "网络影片",
            Origin = Origin.Personal,
            Sources = [ new() { Url = value, Label = local ? "本地文件" : url!.IdnHost } ]
        };
    }
}

public static class Links
{
    public static string Hash(string s) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(s)))[..24];
    public static bool Web(string? s, [System.Diagnostics.CodeAnalysis.NotNullWhen(true)] out Uri? uri)
    {
        uri = null;
        return s is { Length: > 0 and <= 8192 } && !s.Any(char.IsControl) && !s.Contains('\\')
            && Uri.TryCreate(s, UriKind.Absolute, out uri) && uri.Scheme is "http" or "https"
            && uri.Host.Length > 0 && uri.UserInfo.Length == 0;
    }

    public static bool IsPublicWeb(string? value) => Web(value, out var u) && Network.IsPublicHost(u);
    public static bool IsMovieFile(string s) => Path.IsPathFullyQualified(s) && !s.StartsWith(@"\\") && !s.StartsWith("//")
        && !s.StartsWith(@"\/") && !s.StartsWith(@"/\")
        && Path.GetExtension(s).ToLowerInvariant() is ".mkv" or ".mp4" or ".m4v" or ".webm" or ".mov"
            or ".avi" or ".flv" or ".mpeg" or ".mpg" or ".m2ts" or ".ts" or ".wmv" or ".ogv" or ".vob" or ".av1";
}

public static class Display
{
    public static string Limit(string value,int max) => value.Length<=max ? value
        : value[..(max>0 && char.IsHighSurrogate(value[max-1]) ? max-1 : max)];
    public static string Key(string s)
    {
        // Text input from a clipboard or an imported playlist can contain an unmatched surrogate.
        try { s=s.Normalize(NormalizationForm.FormKC); }
        catch (ArgumentException) { s=Encoding.UTF8.GetString(Encoding.UTF8.GetBytes(s)).Normalize(NormalizationForm.FormKC); }
        var result=new StringBuilder(s.Length);
        foreach(var rune in s.EnumerateRunes())
            if (Rune.IsLetterOrDigit(rune))
            {
                var lower=Rune.ToLowerInvariant(rune);
                if (lower.IsBmp) result.Append((char)lower.Value); else result.Append(lower.ToString());
            }
        return result.ToString();
    }
    public static string Join(params string?[] parts) => string.Join("  ·  ", parts.Where(x => !string.IsNullOrWhiteSpace(x)));
    public static string Resolution(int width, int height) => (width, height) switch
    {
        (>= 7680, _) => "8K",
        (>= 3840, _) => "4K",
        (> 0, >= 2160) => width + "×" + height,
        (>= 2560, < 1080) => width + "×" + height,
        (> 0, > 0) when width >= 1920 && height < 1080 => width + "×" + height,
        (_, > 0) => height + "p", _ => ""
    };
    public static string Runtime(int seconds) => seconds switch
    {
        <= 0 => "", < 60 => seconds + " 秒",
        _ => (int)Math.Round(seconds / 60d, MidpointRounding.AwayFromZero) + " 分钟"
    };
    public static string Time(double seconds)
    {
        var t = TimeSpan.FromSeconds(Math.Clamp(double.IsFinite(seconds) ? seconds : 0, 0, 31536000));
        return t.TotalHours >= 1 ? $"{(int)t.TotalHours}:{t.Minutes:00}:{t.Seconds:00}" : $"{t.Minutes:00}:{t.Seconds:00}";
    }
    public static string Size(long bytes) => bytes > 1L << 30 ? $"{bytes / (double)(1L << 30):0.0} GB"
        : bytes > 0 ? $"{bytes / (double)(1L << 20):0.#} MB" : "";
    public static string Elapsed(double ms) => ms < 1000 ? $"{ms:0} 毫秒" : $"{ms / 1000:0.00} 秒";
}

public static partial class Catalog
{
    internal static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        MaxDepth = 24, RespectNullableAnnotations = true
    };

    public static List<Film> Load(string content) => LoadFiles(content,
        [("films.json", Origin.Studio), ("classics.json", Origin.Classics),
         ("commons.json", Origin.Classics), ("modern.json", Origin.Classics)]);

    public static readonly SourceRule Nasa = new("NASA 影像馆", "https://science.nasa.gov/svs/");
    public const string ArchiveSearch = "archive";

    public static bool AllowsCache(MovieSource route) =>
        route.Provider is "Studio" or "Classics" || route.Provider==Nasa.Id || route.Provider==Documentaries.Id || route.Provider==Recent.Id;

    public static List<Film> ReadNasa(string content) =>
        LoadFiles(content, [("stations/nasa.json", Origin.Classics)])
            .Where(f => f.Id.StartsWith("modern:svs-",StringComparison.Ordinal) &&
                f.Sources.All(s => Links.Web(s.Url,out var u) && u.Scheme=="https" && u.Host=="assets.science.nasa.gov" &&
                    u.IsDefaultPort && u.AbsolutePath.StartsWith("/content/dam/science/cds/svs/",StringComparison.Ordinal) &&
                    u.Query=="" && u.Fragment==""))
            .Select(f => f with { Sources = f.Sources.Select(s=>s with { Provider=Nasa.Id }).ToArray() }).ToList();

    private static List<Film> LoadFiles(string content, (string File, Origin Kind)[] files)
    {
        var result = new List<Film>();
        foreach (var (file, kind) in files)
        {
            string path = Path.Combine(content, file);
            if (!File.Exists(path)) continue;
            foreach (var f in JsonSerializer.Deserialize<Film[]>(File.ReadAllBytes(path), Json) ?? [])
            {
                if (string.IsNullOrWhiteSpace(f.Title) || string.IsNullOrWhiteSpace(f.Id)) continue;
                string Resolve(string value, string sub)
                {
                    if (string.IsNullOrWhiteSpace(value)) return "";
                    if (Links.IsPublicWeb(value)) return value;
                    string folder = Path.GetFullPath(Path.Combine(content, sub)) + Path.DirectorySeparatorChar;
                    string full = Path.GetFullPath(Path.Combine(content, value));
                    return full.StartsWith(folder, StringComparison.OrdinalIgnoreCase) && File.Exists(full) ? full : "";
                }
                var sources = f.Sources.Select(s => s with { Url = Resolve(s.Url, "videos"), Provider = kind.ToString(),
                    Measured = s.Width>0 && s.Height>0, DurationSeconds=s.DurationSeconds>0 ? s.DurationSeconds : f.DurationSeconds })
                    .Where(s => s.Url.Length > 0).DistinctBy(s => s.Url).ToArray();
                if (sources.Length == 0) continue;
                result.Add(f with
                {
                    Origin = kind, Poster = Resolve(f.Poster, "images"), Backdrop = Resolve(f.Backdrop, "images"),
                    Sources = sources, Subtitles = f.Subtitles.Select(s => s with { Url = Resolve(s.Url, "subtitles") })
                        .Where(s => s.Url.Length > 0).ToArray()
                });
            }
        }
        return result.DistinctBy(f => f.Id).ToList();
    }

    public static List<Film> Merge(IEnumerable<Film> candidates, string query = "")
    {
        var key = Display.Key(FilmSearch.SplitTitle(query).Title);
        return candidates.Where(f => f.Indexed || f.Sources.Length > 0).GroupBy(f => f.Identity).Select(group =>
        {
            var sorted = group.OrderBy(f => f.Origin).ThenByDescending(f=>FileBacked(f.Backdrop) || FileBacked(f.Poster))
                .ThenByDescending(f=>f.Id.StartsWith("feature:",StringComparison.Ordinal))
                .ThenByDescending(f => f.Poster.Length > 0)
                .ThenByDescending(f => f.Description.Length).ToArray();
            var first = sorted[0];
            bool indexed=sorted.All(f=>f.Indexed);
            var routes=sorted.Where(f=>indexed || !f.Indexed).SelectMany(x => x.Sources).GroupBy(s=>s.Url)
                .Select(g=>g.OrderByDescending(s=>s.KnownSize).ThenByDescending(s=>s.Verified).ThenByDescending(s=>s.Width).First()).ToArray();
            var runtime=PreferredRuntime(sorted, routes);
            return first with
            {
                Indexed=indexed, Sources=routes,
                Subtitles=sorted.Where(f=>f==first || MatchingTimeline(runtime,f.DurationSeconds))
                    .SelectMany(f=>f.Subtitles).DistinctBy(s=>s.Url).ToArray(),
                OriginalTitle=sorted.FirstOrDefault(f=>f.OriginalTitle.Length>0)?.OriginalTitle ?? "",
                Backdrop=sorted.FirstOrDefault(f=>f.Backdrop.Length>0)?.Backdrop ?? "",
                Region = sorted.FirstOrDefault(f => f.Region.Length>0)?.Region ?? "",
                Genres = sorted.SelectMany(f=>f.Genres).Distinct().Take(6).ToArray(),
                Poster = sorted.FirstOrDefault(f => f.Poster.Length > 0)?.Poster ?? "",
                Description = sorted.FirstOrDefault(f => f.Description.Length > 0)?.Description ?? "",
                DurationSeconds = runtime,
                Director = sorted.FirstOrDefault(f => f.Director.Length > 0)?.Director ?? ""
            };
        }).OrderByDescending(x => key.Length != 0 && (Display.Key(x.Title) == key || Display.Key(x.OriginalTitle) == key))
          .ThenByDescending(x => x.Origin is Origin.Studio or Origin.Classics)
          .ThenByDescending(x => x.Sources.Length).ThenByDescending(x => x.Year).ToList();
    }

    private static bool FileBacked(string path) => path.Length>0 && Path.IsPathFullyQualified(path);

    public static bool MatchingTimeline(int a,int b) => a>0 && b>0 && Math.Abs((long)a-b)<=3;

    public static bool SameCut(int a,int b) => a<=0 || b<=0 ||
        Math.Abs((long)a-b)<=Math.Max(90, Math.Max(a,b)*0.065);

    private static int PreferredRuntime(Film[] films, MovieSource[] routes)
    {
        var curated=films.FirstOrDefault(f=>(f.Origin is Origin.Studio or Origin.Classics ||
            f.Id.StartsWith("feature:",StringComparison.Ordinal)) && f.DurationSeconds>0);
        if (curated!=null) return curated.DurationSeconds;
        // One erroneous year in an index must not displace several matching copies of a remake.
        var known=routes.Where(s=>s.DurationSeconds>0).Select(s=>s.DurationSeconds).ToArray();
        if (known.Length==0) return films.FirstOrDefault(f=>f.DurationSeconds>0)?.DurationSeconds ?? 0;
        return known.OrderByDescending(x=>known.Count(y=>SameCut(x,y))).ThenBy(x=>x).First();
    }
}
