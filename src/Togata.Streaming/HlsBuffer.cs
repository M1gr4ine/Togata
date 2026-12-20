using System.Net.Sockets;

namespace Togata.Streaming;

public sealed record HlsInfo(int Width, int Height, double DurationSeconds, int LatencyMs)
{
    // Width/Height are the SPS dimensions when available, otherwise just the playlist claim.
    public bool Measured { get; init; }
    public int DeclaredWidth { get; init; }
    public int DeclaredHeight { get; init; }
    public string Codec { get; init; } = "";
    public int Discontinuities { get; init; }
    public int OpeningKbps { get; init; }

    // Untested renditions are menu candidates only. Recheck each new target before playback.
    public int[] AvailableTiers { get; init; } = [];

    // Only renditions with measured video dimensions and an aligned timeline.
    // These are a subset of the samples already inspected in this check.
    public int[] MeasuredTiers { get; init; } = [];

    // Fingerprint the resolved master location and complete manifest, without
    // exposing URLs or signed query parameters to callers.
    public string MasterRevision { get; init; } = "";
}

public sealed class HlsBuffer : IDisposable
{
    private readonly record struct Request(string Url, int TargetHeight);

    private readonly object _gate = new();
    private readonly CancellationTokenSource _shutdown = new();
    private readonly Origin _origin;
    private readonly Shared<Request, Asset> _checks;
    private readonly Shared<(Asset, int), byte[]> _segments;
    private readonly SemaphoreSlim _oneWarmup = new(1, 1);
    private CancellationTokenSource? _preheat;
    private Request? _warming;
    private Asset? _warmingAsset;
    private HlsStream? _active;
    private (Request Key, Asset Movie, long Expires)? _focused;
    private bool _disposed;

    public HlsBuffer(HttpClient http)
    {
        ArgumentNullException.ThrowIfNull(http);
        _origin = new Origin(http);
        _checks = new Shared<Request, Asset>(8, 4, 90, 14, _shutdown.Token);
        // Keep the original four-part / 48 MiB maximum even for 32 MiB segments.
        _segments = new Shared<(Asset, int), byte[]>(4, 3, 90, 22, _shutdown.Token,
            static bytes => bytes.LongLength, 4L * Origin.MaxPart);
    }

    private Task<Asset> LoadAsync(Request key, CancellationToken token) =>
        _checks.GetAsync(key, ct => Manifest.CheckAsync(_origin, key.Url, key.TargetHeight, ct), token);

    public Task<HlsInfo> CheckAsync(string url, CancellationToken token = default) => CheckAsync(url, 0, token);

    public async Task<HlsInfo> CheckAsync(string url, int targetHeight, CancellationToken token = default)
    {
        ArgumentException.ThrowIfNullOrEmpty(url);
        ArgumentOutOfRangeException.ThrowIfNegative(targetHeight);
        var plan = await LoadAsync(new(url, targetHeight), token).ConfigureAwait(false);
        return plan.Info;
    }

    internal Task<byte[]> ReadAsync(Asset asset, int index, CancellationToken token, Action? onTail = null) =>
        _segments.GetAsync((asset, index), ct => _origin.SegmentAsync(asset.List.Parts[index],
            index == 0 ? asset.Prefix : null, ct, onTail, asset.Prefix.HighResolution), token);

    internal Task<byte[]>? JoinAsync(Asset asset, int index, CancellationToken token) =>
        _segments.JoinAsync((asset, index), token);

    // Caption work never enters the video check, warm-up or segment queues.
    internal Task<byte[]> CaptionAsync(Asset asset, Uri url, CancellationToken token) =>
        WebVtt.LoadAsync(_origin, asset, url, token);

    internal void LeaveStart(HlsStream stream, Asset asset)
    {
        lock (_gate)
        {
            if (_active == stream && _warmingAsset == asset) _preheat?.Cancel();
        }
    }

    private async Task WarmStartAsync(Asset asset, CancellationTokenSource source)
    {
        // A second large part could evict the first before the player opens.
        if (asset.List.Parts.Length == 1 || asset.Prefix.HighResolution && asset.Prefix.Size is < 0 or > Origin.MaxPart)
        {
            await ReadAsync(asset, 0, source.Token).ConfigureAwait(false);
            return;
        }

        // Give the first segment priority. Once only its tail is left, overlap
        // the next request's round trip, never adding a third speculative part.
        var tail = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Task first = ReadAsync(asset, 0, source.Token, () => tail.TrySetResult());
        await Task.WhenAny(first, tail.Task).ConfigureAwait(false);
        if (first.IsCompleted) await first.ConfigureAwait(false);
        Task second = ReadAsync(asset, 1, source.Token);
        try
        {
            await first.ConfigureAwait(false);
            await second.ConfigureAwait(false);
        }
        catch
        {
            source.Cancel();
            await Task.WhenAll(first, second).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            throw;
        }
    }

    public Task<bool> PreheatAsync(string url, CancellationToken token = default, Action<string>? onFailure = null) =>
        PreheatAsync(url, 0, token, onFailure);

    public async Task<bool> PreheatAsync(string url, int targetHeight, CancellationToken token = default,
        Action<string>? onFailure = null)
    {
        if (string.IsNullOrWhiteSpace(url) || targetHeight < 0 || token.IsCancellationRequested) return false;
        var key = new Request(url, targetHeight);
        using var source = CancellationTokenSource.CreateLinkedTokenSource(token, _shutdown.Token);
        source.CancelAfter(TimeSpan.FromSeconds(24));
        lock (_gate)
        {
            if (_disposed) return false;
            _preheat?.Cancel();
            _preheat = source;
            _warming = key;
            _warmingAsset = null;
        }
        try
        {
            await _oneWarmup.WaitAsync(source.Token).ConfigureAwait(false);
            try
            {
                var asset = await LoadAsync(key, source.Token).ConfigureAwait(false);
                lock (_gate)
                {
                    if (_disposed || source.IsCancellationRequested) return false;
                    _warmingAsset = asset;
                }
                await WarmStartAsync(asset, source).ConfigureAwait(false);
                lock (_gate)
                {
                    if (_disposed || source.IsCancellationRequested) return false;
                    _focused = (key, asset, Environment.TickCount64 + 90_000);
                    return true;
                }
            }
            finally { _oneWarmup.Release(); }
        }
        catch (Exception e) when (e is OperationCanceledException or InvalidDataException or HttpRequestException
            or IOException or FormatException or ArgumentException or ObjectDisposedException or TimeoutException)
        {
            // Never expose a potentially signed URL or the HTTP exception message.
            if (!token.IsCancellationRequested && !_shutdown.IsCancellationRequested)
                onFailure?.Invoke(e is InvalidDataException ? e.Message : e.GetType().Name);
            return false;
        }
        finally
        {
            lock (_gate)
            {
                if (ReferenceEquals(_preheat, source))
                {
                    _preheat = null;
                    _warming = null;
                    _warmingAsset = null;
                }
            }
        }
    }

    public void CancelPreheat()
    {
        lock (_gate) _preheat?.Cancel();
    }

    // A failed signed child URL may appear in every rendition of one master.
    // Evict future opens, but let an already leased stream finish on its own asset.
    public void Forget(string url)
    {
        if (string.IsNullOrWhiteSpace(url)) return;
        lock (_gate)
        {
            if (_disposed) return;
            if (_focused?.Key.Url == url) _focused = null;
            if (_warming?.Url == url)
            {
                _warming = null;
                _warmingAsset = null;
                _preheat?.Cancel();
            }
            _checks.ForgetWhere(key => key.Url == url);
        }
    }

    public HlsStream? TryOpen(string url) => TryOpen(url, 0);

    public HlsStream? TryOpen(string url, int targetHeight)
    {
        lock (_gate)
        {
            if (_disposed || string.IsNullOrEmpty(url) || targetHeight < 0) return null;
            var key = new Request(url, targetHeight);
            var asset = _checks.Peek(key);
            if (asset == null && _warming == key) asset = _warmingAsset;
            if (asset == null && _focused is { } focus && focus.Key == key && focus.Expires > Environment.TickCount64)
                asset = focus.Movie;
            if (asset == null) return null;
            try
            {
                var next = new HlsStream(this, asset);
                if (_warming != key) _preheat?.Cancel();
                _active?.Dispose();
                return _active = next;
            }
            catch (SocketException) { return null; }
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            _shutdown.Cancel();
            _active?.Dispose();
            _active = null;
            _focused = null;
            _checks.Clear();
            _segments.Clear();
        }
    }
}

/// Coalesce identical work. Cancellation stops the upstream request only when
/// its last consumer leaves, e.g. a warm-up can hand off to an active player.
internal sealed class Shared<TKey, TValue>(int capacity, int parallelism, int ttlSeconds,
    int timeoutSeconds, CancellationToken shutdown, Func<TValue, long>? weight = null, long budget = long.MaxValue)
    where TKey : notnull where TValue : class
{
    private sealed class Job(CancellationTokenSource source, Task<TValue> task)
    {
        public int Waiters;
        public readonly CancellationTokenSource Source = source;
        public readonly Task<TValue> Task = task;
    }

    private readonly SemaphoreSlim _slots = new(parallelism, parallelism);
    private readonly Dictionary<TKey, Job> _pending = [];
    private readonly Dictionary<TKey, (TValue Value, long Expires, long Order)> _cache = [];
    private long _order;

    internal TValue? Peek(TKey key)
    {
        lock (_pending)
        {
            if (!_cache.TryGetValue(key, out var hit)) return null;
            if (hit.Expires > Environment.TickCount64) return hit.Value;
            _cache.Remove(key);
            return null;
        }
    }

    internal void Clear()
    {
        lock (_pending) _cache.Clear();
    }

    internal void ForgetWhere(Func<TKey, bool> matches)
    {
        lock (_pending)
        {
            foreach (var key in _cache.Keys.Where(matches).ToArray()) _cache.Remove(key);
            foreach (var key in _pending.Keys.Where(matches).ToArray())
                if (_pending.Remove(key, out var job)) job.Source.Cancel();
        }
    }

    internal async Task<TValue> GetAsync(TKey key, Func<CancellationToken, Task<TValue>> load, CancellationToken token)
    {
        Job current;
        lock (_pending)
        {
            token.ThrowIfCancellationRequested();
            shutdown.ThrowIfCancellationRequested();
            if (Peek(key) is { } hit) return hit;
            if (!_pending.TryGetValue(key, out current!))
            {
                if (_pending.Count >= 24) throw new HttpRequestException("播放源并发请求过多。");
                var cts = CancellationTokenSource.CreateLinkedTokenSource(shutdown);
                cts.CancelAfter(TimeSpan.FromSeconds(timeoutSeconds));
                current = new Job(cts, RunAsync(key, load, cts.Token));
                _pending[key] = current;
            }
            current.Waiters++;
        }
        return await WaitAsync(key, current, token).ConfigureAwait(false);
    }

    // Transfer an in-flight preheat without creating extra background work.
    internal Task<TValue>? JoinAsync(TKey key, CancellationToken token)
    {
        Job current;
        lock (_pending)
        {
            if (!_pending.TryGetValue(key, out current!) || current.Task.IsCompleted) return null;
            current.Waiters++;
        }
        return WaitAsync(key, current, token);
    }

    private async Task<TValue> WaitAsync(TKey key, Job current, CancellationToken token)
    {
        try
        {
            return await current.Task.WaitAsync(token).ConfigureAwait(false);
        }
        finally
        {
            bool last;
            lock (_pending)
            {
                last = --current.Waiters == 0;
                // A retry can already own this key while an invalidated request unwinds.
                if (last && _pending.GetValueOrDefault(key) == current) _pending.Remove(key);
            }
            if (last)
            {
                if (!current.Task.IsCompleted) current.Source.Cancel();
                _ = ObserveAsync(current);
            }
        }
    }

    private static async Task ObserveAsync(Job job)
    {
        try { await job.Task.ConfigureAwait(false); }
        catch (Exception) { /* Already propagated to active waiters. */ }
        finally { job.Source.Dispose(); }
    }

    private async Task<TValue> RunAsync(TKey key, Func<CancellationToken, Task<TValue>> load, CancellationToken token)
    {
        await Task.CompletedTask.ConfigureAwait(ConfigureAwaitOptions.ForceYielding);
        try
        {
            await _slots.WaitAsync(token).ConfigureAwait(false);
            try
            {
                var value = await load(token).ConfigureAwait(false);
                lock (_pending)
                {
                    token.ThrowIfCancellationRequested();
                    if (!_pending.TryGetValue(key, out var owner) || owner.Source.Token != token)
                        throw new OperationCanceledException(token);
                    long remaining = budget - (weight?.Invoke(value) ?? 0);
                    if (remaining >= 0)
                    {
                        while (_cache.Count >= capacity ||
                               weight != null && _cache.Values.Sum(x => weight(x.Value)) > remaining)
                            _cache.Remove(_cache.MinBy(x => x.Value.Order).Key);
                        _cache[key] = (value, Environment.TickCount64 + ttlSeconds * 1000L, ++_order);
                    }
                }
                return value;
            }
            finally { _slots.Release(); }
        }
        catch (OperationCanceledException ex) when (token.IsCancellationRequested && !shutdown.IsCancellationRequested)
        {
            throw new HttpRequestException("播放源请求超时或已取消。", ex);
        }
    }
}
