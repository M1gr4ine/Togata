using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Togata.Core;

public sealed record SourceRule
{
    public SourceRule(string name,string url)
    { Name=name;Url=url;Id=Links.Hash(url??""); }
    public string Name { get; }
    public string Url { get; }
    public bool DirectoryOnly { get; init; }
    public bool FeatureOnly { get; init; }
    public bool Recommended { get; init; }
    [JsonIgnore] public int MinimumSeconds => FeatureOnly ? 3600 : 1200;
    [JsonIgnore] public string Id { get; }
}

public sealed record Progress(Film Movie, double Position, double Duration, DateTimeOffset Updated, bool Finished = false)
{
    [JsonIgnore] public double Resume => Finished || Position < 3 ? 0 : Position;
    [JsonIgnore] public double Percent => Finished ? 100 : Duration > 0 ? Math.Clamp(100 * Position / Duration, 0, 100) : 0;
}

public sealed class Profile
{
    public QualityMode Quality { get; set; } = QualityMode.Hd;
    public bool QualityPicked { get; set; }
    [JsonIgnore] public bool QualityLocked => QualityPicked && Quality!=QualityMode.Highest;
    [JsonIgnore] public QualityMode? FilterGrade => QualityLocked ? Quality : null;
    public bool AutoSpeech { get; set; }
    public bool DirectVerifiedBt { get; set; }
    public bool TranslateCaptions { get; set; } = true;
    public bool Warmup { get; set; } = true;
    public bool ShowChineseSubtitles { get; set; } = true;
    public bool ShowComments { get; set; }
    public int CommentDensity { get; set; } = 1;
    public int CommentOpacity { get; set; } = 82;
    public string CommentFilter { get; set; } = "";
    public string CommentService { get; set; } = "";
    public bool UseArchive { get; set; } = true;
    public bool Online { get; set; } = true;
    public bool Remember { get; set; } = true;
    public string Appearance
    {
        get;
        set => field = value is "material" or "dusk" or "poster" or "weekend" ? value : "editorial";
    } = "editorial";
    public double Volume { get; set; } = 50;
    public bool Muted { get; set; }
    public List<SourceRule> Custom { get; set; } = [];
    public HashSet<string> Disabled { get; set; } = [];
    // A missing set is a pre-selection profile. An empty set is an explicit opt-out.
    public HashSet<string>? SelectedSites { get; set; }
    [JsonIgnore] public bool SearchArchive => SelectedSites != null && UseArchive;
    public SourceRule[] EnabledRules(IEnumerable<SourceRule> defaults) =>
        Online && SelectedSites is { Count: > 0 } selected
            ? defaults.Concat(Custom).Where(s => selected.Contains(s.Id)).DistinctBy(s => s.Id).Take(40).ToArray()
            : [];

    public void ChooseSites(IEnumerable<SourceRule> defaults, IEnumerable<string> ids, bool archive)
    {
        var known = defaults.Concat(Custom).Select(s => s.Id).Distinct().ToArray();
        var selection = ids.ToHashSet(StringComparer.Ordinal);
        SelectedSites = known.Where(selection.Contains).ToHashSet(StringComparer.Ordinal);
        Disabled = known.Where(id => !SelectedSites.Contains(id)).ToHashSet(StringComparer.Ordinal);
        Online = SelectedSites.Count > 0;
        UseArchive = archive;
    }
    public List<Film> Imports { get; set; } = [];
    public List<Film> Watchlist { get; set; } = [];
    public List<Progress> History { get; set; } = [];
    public List<FrameMark> Frames { get; set; } = [];
    public bool Mark(FrameMark mark)
    {
        if(!Remember || !mark.Valid || Frames.Any(f=>f.Name==mark.Name)) return false;
        Frames.Insert(0,mark);
        if (Frames.Count>500) Frames.RemoveRange(500,Frames.Count-500);
        return true;
    }
    public List<string> Queries { get; set; } = [];

    internal Profile Snapshot()
    {
        // Records and their media arrays are replaced, never edited in place.
        // Copy just the containers while still on their owning thread.
        var copy = (Profile)MemberwiseClone();
        copy.Custom = [.. Custom];
        copy.Disabled = new(Disabled, Disabled.Comparer);
        if (SelectedSites != null) copy.SelectedSites = new(SelectedSites, SelectedSites.Comparer);
        copy.Imports = [.. Imports];
        copy.Watchlist = [.. Watchlist];
        copy.History = [.. History];
        copy.Frames = [.. Frames];
        copy.Queries = [.. Queries];
        return copy;
    }

    public bool IsSaved(Film f)
    {
        if (Watchlist.Count==0) return false;
        var key=f.Identity;
        return Watchlist.Any(x => x.Id == f.Id || x.Identity == key);
    }
    public Progress? Find(Film f)
    {
        if (History.Count==0) return null;
        var key=f.Identity;
        return History.FirstOrDefault(x => x.Movie.Id==f.Id || x.Movie.Identity==key);
    }
    // The saved title can outlive a third-party playlist URL or a channel selection.
    public static Film ForLibrary(Film movie) => movie.Origin==Origin.Community
        ? movie with {Indexed=true,Sources=[],Website=""} : movie;
    public bool Toggle(Film f)
    {
        if (Watchlist.RemoveAll(x => x.Id == f.Id || x.Identity == f.Identity) > 0) return false;
        Watchlist.Insert(0, ForLibrary(f));
        return true;
    }

    public void Record(Film movie, double position, double duration, bool finished)
    {
        if (!Remember || !double.IsFinite(position) || !double.IsFinite(duration) || position < 0 || duration < 0) return;
        if (position < 1 && !finished) return;
        History.RemoveAll(x => x.Movie.Identity == movie.Identity || x.Movie.Id == movie.Id);
        History.Insert(0, new(ForLibrary(movie), position, duration, DateTimeOffset.UtcNow,
            finished || duration > 60 && duration - position is >= 0 and < 3));
        if (History.Count > 300) History.RemoveRange(300, History.Count - 300);
    }

    public void AddQuery(string query)
    {
        if (!Remember || !FilmSearch.IsSearchTerm(query)) return;
        Queries.RemoveAll(x => x.Equals(query, StringComparison.OrdinalIgnoreCase));
        Queries.Insert(0, query);
        if (Queries.Count > 12) Queries.RemoveRange(12, Queries.Count - 12);
    }

    public void Rebind(IReadOnlyList<Film> catalog)
    {
        // Rehydrate portable file paths after the app folder is moved. Never keep old bundle paths.
        var byId = catalog.ToDictionary(x => x.Id);
        Film Replace(Film f)
        {
            if (f.Origin is not (Origin.Classics or Origin.Studio) || !byId.TryGetValue(f.Id,out var current)) return ForLibrary(f);
            if(Catalog.Station(current)==Catalog.Recent)return current;
            var retained=f.Sources.Where(s=>s.Verified && s.Provider.Length>0 && s.Provider is not ("Studio" or "Classics")
                && Links.IsPublicWeb(s.Url) && s.Url.StartsWith("https://",StringComparison.OrdinalIgnoreCase));
            return current with { Sources=current.Sources.Concat(retained).DistinctBy(s=>s.Url).ToArray() };
        }
        Watchlist = Watchlist.Select(Replace).ToList();
        History = History.Select(x => x with { Movie = Replace(x.Movie) }).ToList();
        Volume = Math.Clamp(Volume, 0, 100);
        CommentDensity=Math.Clamp(CommentDensity,0,2);
        CommentOpacity=Math.Clamp(CommentOpacity,20,100);
        if (CommentFilter.Length>512) CommentFilter="";
        if (CommentService.Length>0)
        {
            try { CommentService=CommentProvider.ApiRoot(CommentService).AbsoluteUri; }
            catch (InvalidDataException) { CommentService=""; }
        }
    }
}

// One write in progress plus at most one newer snapshot. All submissions to a
// running writer share the task that completes after its last file replacement.
public sealed class ProfileWriter(Action<Profile> write, Action<Exception> report)
{
    private readonly object _gate = new();
    private Profile? _latest;
    private Task? _worker;

    public Task SaveAsync(Profile current)
    {
        var snapshot=current.Snapshot();
        lock (_gate)
        {
            _latest=snapshot;
            return _worker ??= Task.Run(Drain);
        }
    }

    private void Drain()
    {
        while (true)
        {
            Profile next;
            lock (_gate)
            {
                if (_latest==null)
                {
                    _worker=null;
                    return;
                }
                next=_latest;
                _latest=null;
            }
            try { write(next); }
            catch(Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException
                or ArgumentException or NotSupportedException or InvalidOperationException)
            {
                report(ex);
            }
        }
    }
}

public sealed class ProfileFile(string folder)
{
    private readonly string _path = Path.Combine(folder, "library.json");
    public string Folder { get; } = folder;
    public string? Warning { get; private set; }
    public bool LoadedExisting { get; private set; }

    public Profile Load()
    {
        LoadedExisting = false;
        if (!File.Exists(_path)) return new();
        try
        {
            var data=File.ReadAllBytes(_path);
            var profile = JsonSerializer.Deserialize<Profile>(data, Catalog.Json)
                ?? throw new InvalidDataException("空记录");
            static bool BadMovie(Film? m) => m is null || m.Id.Length == 0 || m.Title.Length == 0 ||
                m.Sources.Length == 0 && !m.Indexed || m.Sources.Any(s => s is null || s.Url.Length == 0) ||
                m.Subtitles.Any(s => s is null || s.Url is null || s.Label is null) || m.Genres.Any(s => s is null);
            if (!Enum.IsDefined(profile.Quality) || !double.IsFinite(profile.Volume) ||
                profile.Queries.Any(x => x is null) || profile.Disabled.Contains(null!) ||
                profile.SelectedSites?.Contains(null!) == true ||
                profile.Custom.Any(x => x is null || string.IsNullOrWhiteSpace(x.Name) || !Imports.IsEndpoint(x.Url)) ||
                profile.Imports.Any(BadMovie) || profile.Watchlist.Any(BadMovie) ||
                profile.History.Any(h => h is null || BadMovie(h.Movie) || !double.IsFinite(h.Position) || !double.IsFinite(h.Duration)))
                throw new InvalidDataException("片库中有残缺记录。");
            // Versions up to 1.3 stored Highest even when the picker had never been used.
            if (!profile.QualityPicked && profile.Quality==QualityMode.Highest) profile.Quality=QualityMode.Hd;
            if (profile.Quality==QualityMode.Economy) profile.QualityPicked=true;
            profile.Frames=profile.Frames.Where(x=>x is {Valid:true}).DistinctBy(x=>x.Name).Take(500).ToList();
            // An explicit null means a new user closed the picker without
            // saving. Only pre-picker files should propose the legacy sites.
            if (profile.SelectedSites==null)
            {
                using var document=JsonDocument.Parse(data);
                LoadedExisting=!document.RootElement.EnumerateObject().Any(p=>
                    string.Equals(p.Name,nameof(Profile.SelectedSites),StringComparison.OrdinalIgnoreCase));
            }
            else LoadedExisting=true;
            return profile;
        }
        catch (Exception ex) when (ex is JsonException or InvalidDataException or IOException)
        {
            var backup = _path + "." + DateTime.UtcNow.ToString("yyyyMMddHHmmssfff") + ".bak";
            File.Copy(_path, backup, overwrite: false);
            Warning = "上次的片库文件无法读取，已在原目录保留备份。";
            return new();
        }
    }

    public void Save(Profile profile)
    {
        Directory.CreateDirectory(Folder);
        var temp = _path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            using (var file = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                // A film can outlive the public download signature. Persist a catalogue
                // key and recover current URLs on startup, leaving the playing copy intact.
                static Film Portable(Film film)=>Catalog.Station(film)==Catalog.Recent &&
                    film.Sources.Any(s=>s.Url.Contains('?'))
                    ? film with {Indexed=true,Sources=[]} : film;
                var saved=profile.Snapshot();
                saved.Watchlist=saved.Watchlist.Select(Portable).ToList();
                saved.History=saved.History.Select(h=>h with {Movie=Portable(h.Movie)}).ToList();
                JsonSerializer.Serialize(file, saved, Catalog.Json);
                file.Flush();
            }
            File.Move(temp, _path, true);
        }
        finally { if (File.Exists(temp)) File.Delete(temp); }
    }
}

public static class Imports
{
    public static IReadOnlyList<SourceRule> Rules(string json)
    {
        using var doc = JsonDocument.Parse(json, new() { MaxDepth = 20 });
        var root = doc.RootElement;
        if (root.ValueKind == JsonValueKind.Object)
        {
            if (root.TryGetProperty("sources", out var sources)) root = sources;
            else if (root.TryGetProperty("sites", out var sites)) root = sites;
        }
        if (root.ValueKind != JsonValueKind.Array) throw new InvalidDataException("应为 JSON 片源数组或包含 sources 的配置。");
        var result = new List<SourceRule>();
        foreach (var obj in root.EnumerateArray().Take(200))
        {
            if (obj.ValueKind != JsonValueKind.Object) continue;
            string Get(string key) => obj.TryGetProperty(key, out var p) && p.ValueKind == JsonValueKind.String ? p.GetString()!.Trim() : "";
            string name = Get("name"), url = Get("url");
            if (url.Length == 0) url = Get("api");
            if (name.Length is 0 or > 50 || name.Any(char.IsControl) || !IsEndpoint(url)) continue;
            if (obj.TryGetProperty("type", out var type) && type.ToString() is not ("1" or "0" or "vod" or "api")) continue;
            result.Add(new(name, url) { DirectoryOnly=Get("indexCategory").Length>0,
                Recommended=obj.TryGetProperty("recommended",out var pick) && pick.ValueKind==JsonValueKind.True,
                FeatureOnly=obj.TryGetProperty("featureOnly",out var feature) && feature.ValueKind==JsonValueKind.True });
        }
        return result.DistinctBy(s => s.Id).Take(40).ToArray();
    }

    public static bool IsEndpoint(string s) => Links.Web(s, out var u) && u.Scheme == "https" && Network.IsPublicHost(u)
        && !u.AbsolutePath.EndsWith(".js",StringComparison.OrdinalIgnoreCase)
        && !u.AbsolutePath.EndsWith(".jar",StringComparison.OrdinalIgnoreCase);

    public static IReadOnlyList<Film> Playlist(string data)
    {
        if (data.Length > 4_000_000) throw new InvalidDataException("片单过大。");
        var movies = new List<Film>();
        if (data.TrimStart().StartsWith('['))
        {
            using var doc = JsonDocument.Parse(data, new() { MaxDepth = 16 });
            foreach (var o in doc.RootElement.EnumerateArray().Take(2000))
            {
                if (o.ValueKind != JsonValueKind.Object || !o.TryGetProperty("url",out var u) ||
                    u.ValueKind != JsonValueKind.String || !Links.IsPublicWeb(u.GetString())) continue;
                string title = o.TryGetProperty("title", out var t) && t.ValueKind == JsonValueKind.String ? t.GetString()! : "";
                movies.Add(Film.FromFileOrUrl(u.GetString()!, Display.Limit(title,250)));
            }
        }
        else
        {
            string title = "";
            foreach (string row in data.Split('\n', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
            {
                if (row.StartsWith("#EXT-X-", StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("这是视频分片清单，请在播放地址中粘贴原始 m3u8 网址。");
                if (row.StartsWith("#EXTINF:", StringComparison.OrdinalIgnoreCase))
                    title = row.Contains(',') ? row[(row.IndexOf(',')+1)..].Trim() : "";
                else if (!row.StartsWith('#'))
                {
                    if (Links.IsPublicWeb(row)) movies.Add(Film.FromFileOrUrl(row,Display.Limit(title,250)));
                    title = "";
                }
                if (movies.Count >= 2000) break;
            }
        }
        return movies.DistinctBy(f => f.Id).ToArray();
    }
}
