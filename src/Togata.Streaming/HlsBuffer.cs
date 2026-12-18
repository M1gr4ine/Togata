using System.Net.Sockets;

namespace Togata.Streaming;

public sealed record HlsInfo(int Width, int Height, double DurationSeconds, int LatencyMs);

public sealed class HlsBuffer : IDisposable
{
    private readonly object _gate = new();
    private readonly CancellationTokenSource _shutdown = new();
    private readonly Origin _origin;
    private readonly Shared<string, Asset> _checks;
    private readonly Shared<(Asset, int), byte[]> _segments;
    private readonly SemaphoreSlim _oneWarmup = new(1, 1);
    private CancellationTokenSource? _preheat;
    private string? _warmingUrl;
    private Asset? _warmingAsset;
    private HlsStream? _active;
    private (string Url, Asset Movie, long Expires)? _focused;
    private bool _disposed;

    public HlsBuffer(HttpClient http)
    {
        ArgumentNullException.ThrowIfNull(http);
        _origin = new Origin(http);
        _checks = new Shared<string, Asset>(8, 4, 90, 14, _shutdown.Token);
        _segments = new Shared<(Asset, int), byte[]>(4, 3, 90, 22, _shutdown.Token);
    }

    private Task<Asset> LoadAsync(string url, CancellationToken token) =>
        _checks.GetAsync(url, ct => Manifest.CheckAsync(_origin, url, ct), token);

    public async Task<HlsInfo> CheckAsync(string url, CancellationToken token = default)
    {
        ArgumentException.ThrowIfNullOrEmpty(url);
        var plan = await LoadAsync(url, token).ConfigureAwait(false);
        return plan.Info;
    }

    internal Task<byte[]> ReadAsync(Asset asset, int index, CancellationToken token, Action? onTail = null) =>
        _segments.GetAsync((asset, index), ct => _origin.SegmentAsync(asset.List.Parts[index],
            index == 0 ? asset.Prefix : null, ct, onTail), token);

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
        if (asset.List.Parts.Length == 1)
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

    public async Task<bool> PreheatAsync(string url, CancellationToken token = default, Action<string>? onFailure = null)
    {
        if (string.IsNullOrWhiteSpace(url) || token.IsCancellationRequested) return false;
        using var source = CancellationTokenSource.CreateLinkedTokenSource(token, _shutdown.Token);
        source.CancelAfter(TimeSpan.FromSeconds(24));
        lock (_gate)
        {
            if (_disposed) return false;
            _preheat?.Cancel();
            _preheat = source;
            _warmingUrl = url;
            _warmingAsset = null;
        }
        try
        {
            await _oneWarmup.WaitAsync(source.Token).ConfigureAwait(false);
            try
            {
                var asset = await LoadAsync(url, source.Token).ConfigureAwait(false);
                lock (_gate)
                {
                    if (_disposed || source.IsCancellationRequested) return false;
                    _warmingAsset = asset;
                }
                await WarmStartAsync(asset, source).ConfigureAwait(false);
                lock (_gate)
                {
                    if (_disposed || source.IsCancellationRequested) return false;
                    _focused = (url, asset, Environment.TickCount64 + 90_000);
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
                    _warmingUrl = null;
                    _warmingAsset = null;
                }
            }
        }
    }

    public void CancelPreheat()
    {
        lock (_gate) _preheat?.Cancel();
    }

    public HlsStream? TryOpen(string url)
    {
        lock (_gate)
        {
            if (_disposed || string.IsNullOrEmpty(url)) return null;
            var asset = _checks.Peek(url);
            if (asset == null && _warmingUrl == url) asset = _warmingAsset;
            if (asset == null && _focused is { } focus && focus.Url == url && focus.Expires > Environment.TickCount64)
                asset = focus.Movie;
            if (asset == null) return null;
            try
            {
                var next = new HlsStream(this, asset);
                if (_warmingUrl != url) _preheat?.Cancel();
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
    int timeoutSeconds, CancellationToken shutdown) where TKey : notnull where TValue : class
{
    private sealed class Job(CancellationTokenSource source, Task<TValue> task)
    {
        public int Waiters;
        public readonly CancellationTokenSource Source = source;
        public readonly Task<TValue> Task = task;
    }

    private readonly SemaphoreSlim _slots = new(parallelism, parallelism);
    private readonly Dictionary<TKey, Job> _pending = [];
    private readonly Dictionary<TKey, (TValue Value, long Expires)> _cache = [];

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
                if (last) _pending.Remove(key);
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
                    if (_cache.Count >= capacity) _cache.Remove(_cache.MinBy(x => x.Value.Expires).Key);
                    _cache[key] = (value, Environment.TickCount64 + ttlSeconds * 1000L);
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
