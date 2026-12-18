using System.Buffers.Binary;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Runtime.CompilerServices;

[assembly: InternalsVisibleTo("Togata.Playback.Bench")]

namespace Togata.Playback;

/// <summary>Bounded in-memory fast-start MP4 prefixes for a fixed set of public links.</summary>
public sealed class ProgressiveCache : IDisposable
{
    internal const int PrefixSize = 4 * 1024 * 1024;
    internal const int BlockSize = 256 * 1024;
    private const int Capacity = 3;
    private readonly HashSet<string> _allowed;
    private readonly object _gate = new();
    private readonly List<Prefix> _ready = new(Capacity);
    private readonly SemaphoreSlim _oneDownload = new(1, 1);
    private readonly HttpClient _client = new(new SocketsHttpHandler
    {
        AllowAutoRedirect = false,
        UseCookies = false,
        AutomaticDecompression = DecompressionMethods.None,
        ConnectTimeout = TimeSpan.FromSeconds(6),
        MaxConnectionsPerServer = 4,
        MaxResponseDrainSize = 0,
        MaxResponseHeadersLength = 32,
        InitialHttp2StreamWindowSize = PrefixSize,
        PooledConnectionLifetime = TimeSpan.FromMinutes(4)
    })
    { Timeout = Timeout.InfiniteTimeSpan };
    private Prefix? _pending;
    private CancellationTokenRegistration _registration;
    private ProgressiveStream? _active;
    private bool _disposed;

    public ProgressiveCache(IEnumerable<string> publicSources) : this(publicSources, false) { }

    internal ProgressiveCache(IEnumerable<string> publicSources, bool testLoopback)
    {
        _allowed = new HashSet<string>(StringComparer.Ordinal);
        foreach (string link in publicSources)
        {
            if (Uri.TryCreate(link, UriKind.Absolute, out var uri) &&
                uri.Scheme is "http" or "https" && uri.UserInfo.Length == 0 && uri.Fragment.Length == 0 &&
                uri.AbsolutePath.EndsWith(".mp4", StringComparison.OrdinalIgnoreCase) &&
                (testLoopback || !uri.IsLoopback) && !link.Any(char.IsControl))
                _allowed.Add(link);
        }
    }

    public Task<bool> PreheatAsync(string source, CancellationToken cancellationToken = default)
    {
        lock (_gate)
        {
            if (_disposed || cancellationToken.IsCancellationRequested) return Task.FromResult(false);
            if (FindReady(source) != null) return Task.FromResult(true);
            if (_pending?.Source == source) return JoinAsync(_pending.Complete.Task, cancellationToken);
            DropPending();
            if (!_allowed.Contains(source)) return Task.FromResult(false);
            return Begin(source, cancellationToken).Complete.Task;
        }
    }

    private Prefix Begin(string source, CancellationToken cancellationToken)
    {
        var entry = _pending = new Prefix(source);
        _registration = cancellationToken.Register(() =>
        {
            lock (_gate)
            {
                // A playback lease takes ownership from the original hover.
                if (_pending == entry && _active?.Entry != entry) DropPending();
            }
        });
        _ = WarmAsync(entry);
        return entry;
    }

    private static async Task<bool> JoinAsync(Task<bool> task, CancellationToken token)
    {
        try { return await task.WaitAsync(token).ConfigureAwait(false); }
        catch (OperationCanceledException) { return false; }
    }

    private void DropPending()
    {
        _registration.Unregister();
        if (_pending is not { } entry) return;
        _pending = null;
        if (_active?.Entry != entry) entry.Stop.Cancel();
    }

    public void CancelPreheat()
    {
        lock (_gate)
        {
            DropPending();
            _ready.Clear();
        }
    }

    private Prefix? FindReady(string source)
    {
        _ready.RemoveAll(p => p.Expires <= DateTimeOffset.UtcNow);
        int index = _ready.FindIndex(p => p.Source == source);
        if (index < 0) return null;
        var hit = _ready[index];
        _ready.RemoveAt(index);
        _ready.Add(hit);
        return hit;
    }

    /// <summary>Return a lease only if the front index and at least one block are available.</summary>
    public ProgressiveStream? TryOpen(string source) => Open(source, forPlayback: false);

    /// <summary>
    /// Join an in-flight prefix once its origin headers are verified. For a cold
    /// request, return null so the player can open the original URL immediately.
    /// </summary>
    public ProgressiveStream? TryOpenForPlayback(string source) => Open(source, forPlayback: true);

    private ProgressiveStream? Open(string source, bool forPlayback)
    {
        lock (_gate)
        {
            if (_disposed || !_allowed.Contains(source)) return null;
            var entry = FindReady(source);
            if (entry == null && _pending?.Source == source) entry = _pending;
            if (entry == null) return null;
            if (!entry.Ready.Task.IsCompletedSuccessfully)
            {
                if (!forPlayback) return null;
                if (!entry.HeadersAccepted)
                {
                    // A simultaneous hover has no reusable bytes yet. Avoid
                    // competing with the player's direct download.
                    DropPending();
                    return null;
                }
            }
            try
            {
                var next = new ProgressiveStream(_client, entry, Invalidate, Release);
                _active?.Dispose();
                return _active = next;
            }
            catch (SocketException) { return null; }
        }
    }

    private void Invalidate(Prefix entry)
    {
        lock (_gate)
        {
            _ready.Remove(entry);
            if (_pending == entry) DropPending();
        }
    }

    private void Release(ProgressiveStream stream)
    {
        lock (_gate)
        {
            if (stream != _active) return;
            _active = null;
            if (_pending != stream.Entry && !stream.Entry.Complete.Task.IsCompleted)
                stream.Entry.Stop.Cancel();
        }
    }

    private async Task WarmAsync(Prefix entry)
    {
        // Keep HTTP setup, MP4 parsing and the large allocation off the dispatcher.
        await Task.CompletedTask.ConfigureAwait(ConfigureAwaitOptions.ForceYielding);
        var token = entry.Stop.Token;
        bool success = false;
        try
        {
            await _oneDownload.WaitAsync(token).ConfigureAwait(false);
            try
            {
                using var response = await FetchAsync(_client, entry.Source, 0, PrefixSize - 1, null, token).ConfigureAwait(false);
                var tag = response.Headers.ETag;
                if (tag == null || tag.IsWeak || tag.Tag == "*" || response.Headers.CacheControl?.NoStore == true)
                    return;
                long total = response.Content.Headers.ContentRange!.Length!.Value;
                if (total <= PrefixSize || total > 64L * 1024 * 1024 * 1024) return;
                entry.Total = total;
                entry.ETag = tag;
                entry.HeadersAccepted = true;
                entry.Bytes = new byte[PrefixSize];
                await using var input = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
                for (int offset = 0; offset < PrefixSize; offset += BlockSize)
                {
                    await input.ReadExactlyAsync(entry.Bytes.AsMemory(offset, BlockSize), token).ConfigureAwait(false);
                    entry.Blocks[offset / BlockSize].SetResult(true);
                    if (entry.Ready.Task.IsCompleted) continue;
                    bool? fastStart = IsFastStart(entry.Bytes.AsSpan(0, offset + BlockSize));
                    if (fastStart == false) return;
                    if (fastStart == true) entry.Ready.SetResult(true);
                }
                success = entry.Ready.Task.IsCompleted;
            }
            finally { _oneDownload.Release(); }
        }
        catch (Exception e) when (e is HttpRequestException or IOException or OperationCanceledException
                                  or InvalidDataException or ObjectDisposedException)
        { }
        finally
        {
            lock (_gate)
            {
                success &= !_disposed && !token.IsCancellationRequested;
                if (_pending == entry)
                {
                    _pending = null;
                    _registration.Unregister();
                    if (success)
                    {
                        if (_ready.Count == Capacity) _ready.RemoveAt(0);
                        entry.Expires = DateTimeOffset.UtcNow.AddMinutes(3);
                        _ready.Add(entry);
                    }
                }
                entry.Ready.TrySetResult(false);
                if (!success)
                    foreach (var block in entry.Blocks) block.TrySetResult(false);
                entry.Complete.SetResult(success);
                entry.Stop.Dispose();
            }
        }
    }

    // null means the next block could complete the index. Reject malformed
    // or tail-indexed files early so the player can use the original URL.
    private static bool? IsFastStart(ReadOnlySpan<byte> bytes)
    {
        for (int i = 0; i < 256; i++)
        {
            if (bytes.Length < 8) return null;
            ulong size = BinaryPrimitives.ReadUInt32BigEndian(bytes);
            ReadOnlySpan<byte> kind = bytes.Slice(4, 4);
            if (i == 0 && !kind.SequenceEqual("ftyp"u8)) return false;
            if (kind.SequenceEqual("mdat"u8)) return false;
            if (size == 1)
            {
                if (bytes.Length < 16) return null;
                size = BinaryPrimitives.ReadUInt64BigEndian(bytes[8..]);
                if (size < 16) return false;
            }
            if (size < 8 || size > PrefixSize) return false;
            if (size > (ulong)bytes.Length) return null;
            if (kind.SequenceEqual("moov"u8)) return size > 16;
            bytes = bytes[(int)size..];
        }
        return false;
    }

    internal static async Task<HttpResponseMessage> FetchAsync(HttpClient client, string source, long from,
        long to, Prefix? prefix, CancellationToken token)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, source)
        {
            Version = HttpVersion.Version20,
            VersionPolicy = HttpVersionPolicy.RequestVersionOrLower
        };
        request.Headers.Range = new RangeHeaderValue(from, to);
        request.Headers.UserAgent.ParseAdd("Togata/1.0");
        request.Headers.AcceptEncoding.ParseAdd("identity");
        if (prefix != null) request.Headers.IfRange = new RangeConditionHeaderValue(prefix.ETag);
        var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token).ConfigureAwait(false);
        var headers = response.Content.Headers;
        var range = headers.ContentRange;
        if (response.StatusCode == HttpStatusCode.PartialContent && range?.Unit == "bytes" &&
            range.From == from && range.To == to && range.Length is long total && total > to &&
            headers.ContentLength == to - from + 1 && headers.ContentEncoding.All(s => s == "identity") &&
            (prefix == null || (total == prefix.Total && prefix.ETag.Equals(response.Headers.ETag))))
            return response;
        response.Dispose();
        throw new InvalidDataException("源站范围、长度或版本已变化。");
    }

    // The writer fills blocks in order. A reader may use a block only after
    // its completion, including when cancellation interrupts a partial read.
    internal sealed class Prefix(string source)
    {
        internal string Source { get; } = source;
        internal CancellationTokenSource Stop { get; } = new(TimeSpan.FromSeconds(20));
        internal TaskCompletionSource<bool> Ready { get; } = Signal();
        internal TaskCompletionSource<bool> Complete { get; } = Signal();
        internal TaskCompletionSource<bool>[] Blocks { get; } =
            Enumerable.Range(0, PrefixSize / BlockSize).Select(_ => Signal()).ToArray();
        internal byte[] Bytes { get; set; } = [];
        internal volatile bool HeadersAccepted;
        internal long Total { get; set; }
        internal EntityTagHeaderValue ETag { get; set; } = null!;
        internal DateTimeOffset Expires { get; set; }

        private static TaskCompletionSource<bool> Signal() => new(TaskCreationOptions.RunContinuationsAsynchronously);
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            CancelPreheat();
            _active?.Dispose();
            _active = null;
            _client.Dispose();
        }
    }
}
