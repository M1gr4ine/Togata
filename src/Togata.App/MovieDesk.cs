using System.Collections.Concurrent;
using System.Diagnostics;
using System.Windows.Media.Imaging;
using Togata.Playback;
using Togata.Streaming;

namespace Togata.App;

internal sealed partial class MovieDesk : IDisposable
{
    public readonly ProfileFile Store = new(App.DataPath);
    private readonly ProfileWriter _writer;
    public readonly List<Film> Films = Catalog.Load(App.ContentPath);
    public readonly HttpClient Http = Network.CreateClient();
    public readonly HlsBuffer Hls;
    public readonly ProgressiveCache Mp4;
    public readonly Profile Profile;
    public readonly GradeIndex Grades=new();
    public readonly Artwork Pictures;
    private readonly Task<BtPosters> _btPosters;
    public readonly FilmSearch Finder;
    public readonly CinemaIndex Index;
    private readonly IReadOnlyList<Film> _features;
    public IReadOnlyList<Film> Features {get;private set;} = [];
    public IReadOnlyList<Film> DirectoryFilms {get;private set;} = [];
    private readonly Lazy<IReadOnlyList<CommentReference>> _comments=new(()=>
    {
        try { return CommentProvider.ReadIndex(App.ContentPath); }
        catch(Exception e) when(e is IOException or InvalidDataException or UnauthorizedAccessException or System.Text.Json.JsonException)
        {
            App.Log("comment index "+e.GetType().Name);
            return [];
        }
    });
    public IReadOnlyList<CommentReference> CommentIndex=>_comments.Value;
    public readonly List<SourceRule> DefaultRules;
    private readonly List<Film> _optional=[];
    private readonly ILookup<string,Film> _optionalCover;
    private readonly StationGrades.Sample[] _measurements=[];
    public readonly StationGrades Samples=new();
    public IEnumerable<Film> PublicFilms=>Films.Where(Catalog.Browseable);
    public IReadOnlyList<Film> ForeignFilms {get;private set;}=[];
    public int Count(SourceRule station)=>_optional.Count(f=>Catalog.Station(f)==station);
    private readonly HashSet<string> _bundledClassicUrls;
    public IEnumerable<SourceRule> ForeignRules=>new[]{Catalog.Recent,Catalog.Documentaries,Catalog.World,Catalog.Nasa}.Where(site=>Count(site)>0);
    public IEnumerable<SourceRule> OfferedRules => DefaultRules.Concat(ForeignRules);
    public IEnumerable<SourceRule> AllRules => OfferedRules.Concat(Profile.Custom).DistinctBy(r=>r.Id);
    public readonly Dictionary<string, string> Status = [];
    private CancellationTokenSource? _warm;
    private readonly WarmSelection _routing=new();
    private bool _disposed;
    // Invalidates retained browse views after profile or library changes.
    internal long BrowseRevision {get;private set;}
    public event Action<string>? Message;

    public MovieDesk()
    {
        if (Films.Count == 0) throw new InvalidDataException("片库资源没有找到，请保留应用旁的 content 目录。");
        var rules = Path.Combine(App.ContentPath, "sources.json");
        DefaultRules = File.Exists(rules) ? Imports.Rules(File.ReadAllText(rules)).ToList() : [];
        Profile = Store.Load();
        _bundledClassicUrls=Films.Where(f=>f.Origin==Origin.Classics).SelectMany(f=>f.Sources).Select(s=>s.Url).ToHashSet();
        foreach(var site in new[]{Catalog.Recent,Catalog.Documentaries,Catalog.World,Catalog.Nasa})
        {
            try { _optional.AddRange(Catalog.ReadStation(App.ContentPath,site)); }
            catch(Exception e) when(e is IOException or UnauthorizedAccessException or ArgumentException or System.Text.Json.JsonException)
            { App.Log("station "+e.GetType().Name); }
        }
        // Keep every matching film so a shared URL remains blocked if any
        // associated station is disabled. The selection itself stays live.
        _optionalCover=_optional.SelectMany(f=>new[]{(Path:f.Poster,Film:f),(Path:f.Backdrop,Film:f)})
            .ToLookup(x=>x.Path,x=>x.Film,StringComparer.Ordinal);
        try { _measurements=StationGrades.Read(App.ContentPath); }
        catch(Exception e) when(e is IOException or UnauthorizedAccessException or System.Text.Json.JsonException)
        { App.Log("grades "+e.GetType().Name); }
        Profile.Rebind(Films.Concat(_optional).ToArray());
        var ui=Application.Current.Dispatcher;
        _writer=new ProfileWriter(Store.Save, error=>
        {
            App.Log("save " + error.GetType().Name);
            if (!ui.HasShutdownStarted) _=ui.InvokeAsync(()=>
            {
                if (!_disposed) Message?.Invoke("进度暂时无法保存，请检查应用数据目录是否可写。");
            });
        });
        Index=new CinemaIndex(Http);
        try { _features=CinemaIndex.ReadFeatures(App.ContentPath); }
        catch (Exception e) when (e is IOException or ArgumentException or InvalidDataException or System.Text.Json.JsonException)
        { _features=[]; App.Log("catalog "+e.GetType().Name); }
        Hls = new HlsBuffer(Http);
        Mp4 = new ProgressiveCache(Films.Concat(_optional).SelectMany(f => f.Sources)
            .Where(s => !s.Local && UseSegmentCache(s.Url)).Select(s => s.Url));
        SiteIndex sites;
        try { sites=SiteIndex.Load(App.ContentPath,DefaultRules); }
        catch(Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Text.Json.JsonException)
        { sites=new(); App.Log("site index "+ex.GetType().Name); }
        Finder = new FilmSearch(Http, async (url, target, ct) =>
        {
            var info = await Hls.CheckAsync(url, target, ct).ConfigureAwait(false);
            return new(info.Width, info.Height, info.DurationSeconds, info.LatencyMs,info.Measured,info.AvailableTiers,
                MeasuredTiers:info.MeasuredTiers,MasterRevision:info.MasterRevision,Codec:info.Codec,
                Discontinuities:info.Discontinuities,OpeningKbps:info.OpeningKbps);
        }) { Sites=sites };
        RefreshStations();
        LoadBtMeasurements();
        var posterFilms=_features.Concat(Films).Concat(_optional).Concat(DirectoryFilms).Distinct().ToArray();
        _btPosters=Task.Run(()=>new BtPosters(posterFilms));
        Pictures = new Artwork(Http, _features.Concat(Films).Concat(_optional).DistinctBy(f=>f.Id).ToArray(),
            path=>SiteIndex.CoverAllowed(path,ActiveRules) &&
                !_optionalCover[path].Any(f=>!Selected(Catalog.Station(f)!)));
    }

    public async Task<BitmapSource?> GetBtPoster(BtTitle title,int width)
    {
        var index=await _btPosters.ConfigureAwait(false);
        var poster=index.LibraryPoster(title);
        if(poster!=null && (Profile.Online || !Links.IsPublicWeb(poster)))
        {
            var image=await Pictures.Get(poster,width).ConfigureAwait(false);
            if(image!=null)return image;
        }
        if(!Profile.Online || BtPosters.ServicePoster(title) is not {} fallback)return null;
        return await Pictures.Get(fallback,width).ConfigureAwait(false);
    }

    public SourceRule[] ActiveRules { get; private set; } = [];
    public int SiteCount => ActiveRules.Length + (Profile.SearchArchive?1:0) + ForeignRules.Count(Selected);
    private bool Selected(SourceRule site)=>Profile.Online && Profile.SelectedSites?.Contains(site.Id)==true;

    public void ResetSamples()=>Samples.Reset(_measurements,DefaultRules.Where(Selected),_features);

    public void RefreshStations()
    {
        BrowseRevision++;
        Films.RemoveAll(f=>Catalog.Station(f)!=null);
        Films.AddRange(_optional.Where(f=>Selected(Catalog.Station(f)!)));
        ForeignFilms=Catalog.ExternalFilms(Films);
        Grades.Reset(PublicFilms);
        var active=ActiveRules=Profile.EnabledRules(DefaultRules);
        ResetSamples();
        DirectoryFilms=Finder.Sites.Browse(active,_features);
        if (active.Any(r=>!r.DirectoryOnly)) Features=_features;
        else
        {
            var available=DirectoryFilms.Select(f=>f.Identity).ToHashSet();
            Features=_features.Where(f=>available.Contains(f.Identity)).ToArray();
        }
        if(_btMeasurements.Length>0)SetBtMeasurements(_btMeasurements,false);
    }

    public IEnumerable<MovieSource> Eligible(Film f)
    {
        if (f.Indexed || Catalog.Station(f) is { } site && !Selected(site)) return [];
        // Pre-picker history tagged both shipped and remote Archive results as Classics.
        return f.Sources.Where(s=>s.Provider switch
        {
            "" or "Studio"=>true,
            "Classics"=>_bundledClassicUrls.Contains(s.Url) || Profile.SearchArchive,
            Catalog.ArchiveSearch=>Profile.SearchArchive,
            _=>Profile.Online && Profile.SelectedSites?.Contains(s.Provider)==true && AllRules.Any(x=>x.Id==s.Provider)
        });
    }

    public List<MovieSource> Sources(Film f,QualityMode? choice=null)
    {
        long now=Environment.TickCount64;
        return MovieSource.RankFor(Eligible(f), choice??Profile.Quality, url=>_routing.Priority(url,now))
            .OrderByDescending(s=>Catalog.SameCut(f.DurationSeconds,s.DurationSeconds)).ToList();
    }

    // WebM requests often jump between the header and a cue table at EOF.
    // On Commons, direct playback avoids speculative range requests and extra round trips.
    private static bool UseSegmentCache(string url) =>
        ProgressiveCache.SupportsCatalogUrl(url) && new Uri(url).Host!="upload.wikimedia.org";

    public void Warm(Film f, int delayMs, MovieSource? explicitSource = null)
    {
        if (_disposed || !Profile.Warmup || Profile.SelectedSites==null) return;
        var src = explicitSource ?? Sources(f).FirstOrDefault();
        if (src == null || src.Local || src.BtEdition!=null) return;
        if (!src.IsHls && (!Catalog.AllowsCache(src) || !UseSegmentCache(src.Url))) return;
        if (explicitSource==null && Profile.QualityLocked && !Profile.Quality.CanTry(src)) return;
        if (explicitSource==null && !Catalog.SameCut(f.DurationSeconds,src.DurationSeconds)) return;
        if (!_routing.TryBegin(src.Url,Environment.TickCount64)) return;
        _warm?.Cancel();
        _warm?.Dispose();
        _warm = new CancellationTokenSource();
        _ = WarmAsync(src, delayMs, _warm.Token);
    }

    private async Task WarmAsync(MovieSource src, int delay, CancellationToken token)
    {
        try
        {
            if (delay > 0) await Task.Delay(delay, token).ConfigureAwait(false);
            var sw = Stopwatch.StartNew();
            string why="";
            var success = src.IsHls ? await Hls.PreheatAsync(src.Url,src.TargetHeight,token,reason=>why=reason.All(char.IsAsciiLetter)?reason:"rejected").ConfigureAwait(false)
                                    : await Mp4.PreheatAsync(src.Url, token).ConfigureAwait(false);
            if (!token.IsCancellationRequested)
            {
                App.Log($"preheat ok={success} hls={src.IsHls} duration={sw.ElapsedMilliseconds} size={src.Width}x{src.Height} {why}".TrimEnd());
                if(!success) _routing.Reject(src.Url,Environment.TickCount64);
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception e)
        {
            if(!token.IsCancellationRequested) _routing.Reject(src.Url,Environment.TickCount64);
            App.Log("preheat skipped " + e.GetType().Name);
        }
    }

    public void CancelWarm()
    {
        _warm?.Cancel();
        _warm?.Dispose();
        _warm = null;
        _routing.Cancel();
        Mp4.CancelPreheat();
        Hls.CancelPreheat();
    }

    public void Save() => _ = SaveAsync();
    public Task SaveAsync()
    {
        if(_disposed)return Task.CompletedTask;
        BrowseRevision++;
        return _writer.SaveAsync(Profile);
    }

    public void Dispose()
    {
        _disposed = true;
        CancelWarm();
        Hls.Dispose();
        Mp4.Dispose();
        Http.Dispose();
    }
}

internal sealed class Artwork
{
    private readonly PosterCache<BitmapSource> _cache;
    private readonly Func<string,bool> _allowed;
    public const int DiskLimitMiB = PosterCache<BitmapSource>.DiskLimitMiB;

    public Artwork(HttpClient http, IReadOnlyList<Film> features,Func<string,bool> allowed)
    {
        _allowed=allowed;
        var approved = features.SelectMany(f => new[] { f.Poster, f.Backdrop });
        _cache = new PosterCache<BitmapSource>(http, App.DataPath, approved, Decode, ReadLocal, App.Log);
    }

    public Task<BitmapSource?> Get(string path, int width) => _allowed(path)?_cache.Get(path,width):Task.FromResult<BitmapSource?>(null);
    public void CancelPending() => _cache.CancelPending();
    public Task<bool> ClearAsync() => _cache.ClearAsync();

    private static async Task<byte[]?> ReadLocal(string path, CancellationToken token)
    {
        if (!Path.IsPathFullyQualified(path)) return null;
        var root = Path.Combine(App.ContentPath, "images") + Path.DirectorySeparatorChar;
        var file = Path.GetFullPath(path);
        if (!file.StartsWith(root, StringComparison.OrdinalIgnoreCase) || new FileInfo(file).Length > 16 * 1024 * 1024)
            return null;
        return await File.ReadAllBytesAsync(file, token).ConfigureAwait(false);
    }

    private static PosterFrame<BitmapSource>? Decode(byte[] bytes, int width)
    {
        using var source = new MemoryStream(bytes, false);
        var frame = BitmapFrame.Create(source, BitmapCreateOptions.IgnoreColorProfile, BitmapCacheOption.None);
        if (frame.PixelWidth < 1 || frame.PixelHeight < 1 || frame.PixelWidth > 10000 || frame.PixelHeight > 10000 ||
            frame.PixelWidth * (long)frame.PixelHeight > 32_000_000 || frame.PixelHeight > 5 * frame.PixelWidth)
            return null;
        using var stream = new MemoryStream(bytes, false);
        var image = new BitmapImage();
        image.BeginInit();
        image.CreateOptions = BitmapCreateOptions.IgnoreColorProfile;
        image.CacheOption = BitmapCacheOption.OnLoad;
        image.DecodePixelWidth = Math.Min(width, frame.PixelWidth);
        image.StreamSource = stream;
        image.EndInit();
        image.Freeze();
        long size = (long)image.PixelWidth * image.PixelHeight * Math.Max(4, (image.Format.BitsPerPixel + 7) / 8);
        return new PosterFrame<BitmapSource>(image, frame.PixelWidth, size);
    }
}
