using System.Collections.Concurrent;
using System.Diagnostics;
using System.Windows.Media.Imaging;
using Togata.Playback;
using Togata.Streaming;

namespace Togata.App;

internal sealed class MovieDesk : IDisposable
{
    public readonly ProfileFile Store = new(App.DataPath);
    private readonly ProfileWriter _writer;
    public readonly List<Film> Films = Catalog.Load(App.ContentPath);
    public readonly HttpClient Http = Network.CreateClient();
    public readonly HlsBuffer Hls;
    public readonly ProgressiveCache Mp4;
    public readonly Profile Profile;
    public readonly Artwork Pictures;
    public readonly FilmSearch Finder;
    public readonly CinemaIndex Index;
    public IReadOnlyList<Film> Features {get;}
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
    public readonly Dictionary<string, string> Status = [];
    private CancellationTokenSource? _warm;
    private readonly WarmSelection _routing=new();
    private bool _disposed;
    public event Action<string>? Message;

    public MovieDesk()
    {
        if (Films.Count == 0) throw new InvalidDataException("片库资源没有找到，请保留应用旁的 content 目录。");
        var rules = Path.Combine(App.ContentPath, "sources.json");
        DefaultRules = File.Exists(rules) ? Imports.Rules(File.ReadAllText(rules)).ToList() : [];
        Profile = Store.Load();
        Profile.Rebind(Films);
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
        try { Features=CinemaIndex.ReadFeatures(App.ContentPath); }
        catch (Exception e) when (e is IOException or ArgumentException or InvalidDataException or System.Text.Json.JsonException)
        { Features=[]; App.Log("catalog "+e.GetType().Name); }
        Pictures = new Artwork(Http, Features.Concat(Films).ToArray());
        Hls = new HlsBuffer(Http);
        Mp4 = new ProgressiveCache(Films.SelectMany(f => f.Sources)
            .Where(s => !s.Local && UseSegmentCache(s.Url)).Select(s => s.Url));
        Finder = new FilmSearch(Http, async (url, target, ct) =>
        {
            var info = await Hls.CheckAsync(url, target, ct).ConfigureAwait(false);
            return new(info.Width, info.Height, info.DurationSeconds, info.LatencyMs,info.Measured,info.AvailableTiers);
        });
    }

    public SourceRule[] ActiveRules => Profile.Online
        ? DefaultRules.Concat(Profile.Custom).Where(r => !Profile.Disabled.Contains(r.Id)).DistinctBy(r => r.Id).Take(40).ToArray()
        : [];

    public List<MovieSource> Sources(Film f,QualityMode? choice=null)
    {
        if (f.Indexed) return [];
        var eligible = f.Sources.Where(s => s.Provider.Length == 0 || s.Provider is "Studio" or "Classics"
            || Profile.Online && !Profile.Disabled.Contains(s.Provider) &&
               DefaultRules.Concat(Profile.Custom).Any(x => x.Id == s.Provider));
        long now=Environment.TickCount64;
        return MovieSource.RankFor(eligible, choice??Profile.Quality, url=>_routing.Priority(url,now))
            .OrderByDescending(s=>Catalog.SameCut(f.DurationSeconds,s.DurationSeconds)).ToList();
    }

    // WebM requests often jump between the header and a cue table at EOF.
    // On Commons, direct playback avoids speculative range requests and extra round trips.
    private static bool UseSegmentCache(string url) =>
        ProgressiveCache.SupportsCatalogUrl(url) && new Uri(url).Host!="upload.wikimedia.org";

    public void Warm(Film f, int delayMs, MovieSource? explicitSource = null)
    {
        if (_disposed || !Profile.Warmup) return;
        var src = explicitSource ?? Sources(f).FirstOrDefault();
        if (src == null || src.Local) return;
        if (!src.IsHls && (src.Provider is not ("Studio" or "Classics") ||
            !UseSegmentCache(src.Url))) return;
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
    public Task SaveAsync() => _disposed ? Task.CompletedTask : _writer.SaveAsync(Profile);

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
    public const int DiskLimitMiB = PosterCache<BitmapSource>.DiskLimitMiB;

    public Artwork(HttpClient http, IReadOnlyList<Film>? features = null)
    {
        var approved = (features ?? []).SelectMany(f => new[] { f.Poster, f.Backdrop });
        _cache = new PosterCache<BitmapSource>(http, App.DataPath, approved, Decode, ReadLocal, App.Log);
    }

    public Task<BitmapSource?> Get(string path, int width) => _cache.Get(path, width);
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
