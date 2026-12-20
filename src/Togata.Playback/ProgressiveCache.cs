using System.Buffers.Binary;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Runtime.CompilerServices;

[assembly: InternalsVisibleTo("Togata.Playback.Bench")]

namespace Togata.Playback;

/// <summary>Bounded MP4 and WebM prefixes for explicitly registered catalogue URLs.</summary>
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

    // This is only an eligibility check. A URL must also be registered, byte
    // for byte, by the owner of the bundled catalogue. Never follow redirects.
    public static bool SupportsCatalogUrl(string source)
    {
        if (string.IsNullOrWhiteSpace(source) || source.Length > 2048 ||
            !source.StartsWith("https://", StringComparison.OrdinalIgnoreCase) ||
            source.Any(c => char.IsControl(c) || char.IsWhiteSpace(c) || c is '\\' or '?' or '#' or '@') ||
            !Uri.TryCreate(source, UriKind.Absolute, out var uri) || !uri.IsDefaultPort ||
            uri.UserInfo.Length != 0 || source.Contains("/./") || source.Contains("/../") ||
            source.Contains("%2f", StringComparison.OrdinalIgnoreCase) ||
            source.Contains("%5c", StringComparison.OrdinalIgnoreCase) ||
            source.Contains("%2e", StringComparison.OrdinalIgnoreCase)) return false;
        string path = uri.AbsolutePath;
        bool Match(string prefix, string extension) => path.StartsWith(prefix, StringComparison.Ordinal)
            && path.EndsWith(extension, StringComparison.OrdinalIgnoreCase) && !path.Contains("//")
            && path.Length - path.LastIndexOf('/') > extension.Length + 1;
        return uri.Host switch
        {
            "video.blender.org" => Match("/object-storage/web_videos/", ".mp4"),
            "upload.wikimedia.org" => Match("/wikipedia/commons/", ".webm"),
            "assets.science.nasa.gov" => Match("/content/dam/science/cds/svs/", ".mp4") ||
                                          Match("/content/dam/science/cds/svs/", ".webm"),
            "svs.gsfc.nasa.gov" => Match("/vis/", ".mp4"),
            "images-assets.nasa.gov" => Match("/video/", ".mp4"),
            _ => false
        };
    }

    internal ProgressiveCache(IEnumerable<string> publicSources, bool testLoopback)
    {
        _allowed = new HashSet<string>(StringComparer.Ordinal);
        foreach (string link in publicSources)
        {
            if (SupportsCatalogUrl(link) || testLoopback && Uri.TryCreate(link, UriKind.Absolute, out var uri) &&
                uri.Scheme == "http" && uri.Host == "127.0.0.1" && uri.UserInfo.Length == 0 && uri.Fragment.Length == 0 &&
                Path.GetExtension(uri.AbsolutePath) is ".mp4" or ".webm" && !link.Any(char.IsControl))
                _allowed.Add(link);
        }
    }

    public Task<bool> PreheatAsync(string source, CancellationToken cancellationToken = default)
    {
        lock (_gate)
        {
            if (_disposed || cancellationToken.IsCancellationRequested || !_allowed.Contains(source)) return Task.FromResult(false);
            if (FindReady(source) != null) return Task.FromResult(true);
            if (_pending?.Source == source) return JoinAsync(_pending.Complete.Task, cancellationToken);
            DropPending();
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
    /// Join a partial download only after the first playable block. Cold or stalled
    /// connections yield immediately to the player's normal direct path.
    /// </summary>
    public ProgressiveStream? TryOpenForPlayback(string source) => Open(source, forPlayback: true);

    /// <summary>For an explicit play request, hand back the relay immediately.
    /// The first GET can consume each verified block before the prefix finishes.</summary>
    public ProgressiveStream? TryOpenForPlayback(string source, bool allowColdStart) =>
        Open(source, forPlayback: true, allowColdStart);

    private ProgressiveStream? Open(string source, bool forPlayback, bool allowColdStart = false)
    {
        lock (_gate)
        {
            if (_disposed || !_allowed.Contains(source)) return null;
            var entry = FindReady(source);
            if (entry == null && _pending?.Source == source) entry = _pending;
            if (entry == null && allowColdStart)
            {
                DropPending();
                entry = Begin(source, CancellationToken.None);
                entry.PlaybackOnly = true;
            }
            if (entry == null) return null;
            if (!allowColdStart && (!entry.Ready.Task.IsCompletedSuccessfully || !entry.Ready.Task.Result))
            {
                if (forPlayback && _pending == entry) DropPending();
                return null;
            }
            try
            {
                var next = new ProgressiveStream(_client, entry, Invalidate, Release);
                var prior = _active;
                if (prior?.Entry == entry) _active = null;
                prior?.Dispose();
                return _active = next;
            }
            catch (SocketException)
            {
                if (_pending == entry) DropPending();
                return null;
            }
        }
    }

    private void Invalidate(Prefix entry)
    {
        lock (_gate)
        {
            _ready.Remove(entry);
            if (_pending == entry) DropPending();
            if (!entry.Complete.Task.IsCompleted) entry.Stop.Cancel();
        }
    }

    private void Release(ProgressiveStream stream)
    {
        lock (_gate)
        {
            if (stream != _active) return;
            _active = null;
            if (_pending == stream.Entry && stream.Entry.PlaybackOnly) DropPending();
            else if (_pending != stream.Entry && !stream.Entry.Complete.Task.IsCompleted)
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
                using var response = await FetchAsync(_client, entry.Source, 0, entry.Limit - 1, null, token).ConfigureAwait(false);
                var version = Validator(response, entry.Source);
                if (version == null) return;
                long total = response.Content.Headers.ContentRange!.Length!.Value;
                if (total <= entry.Limit || total > 64L * 1024 * 1024 * 1024) return;
                entry.Total = total;
                entry.Version = version;
                entry.Bytes = new byte[entry.Limit];
                await using var input = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
                for (int offset = 0; offset < entry.Limit; offset += BlockSize)
                {
                    await input.ReadExactlyAsync(entry.Bytes.AsMemory(offset, BlockSize), token).ConfigureAwait(false);
                    entry.Blocks[offset / BlockSize].SetResult(true);
                    if (entry.Ready.Task.IsCompleted) continue;
                    bool? fastStart = entry.WebM ? IsWebM(entry.Bytes.AsSpan(0, offset + BlockSize), total)
                        : IsFastStart(entry.Bytes.AsSpan(0, offset + BlockSize), entry.Limit);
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
    private static bool? IsFastStart(ReadOnlySpan<byte> bytes, int limit)
    {
        for (int i = 0; i < 256; i++)
        {
            if (bytes.Length < 8) return null;
            ulong size = BinaryPrimitives.ReadUInt32BigEndian(bytes);
            ReadOnlySpan<byte> kind = bytes.Slice(4, 4);
            if (i == 0 && (!kind.SequenceEqual("ftyp"u8) || bytes.Length < 12 || bytes[8..11].SequenceEqual("M4A"u8)
                || bytes[8..11].SequenceEqual("M4B"u8) || bytes[8..11].SequenceEqual("M4P"u8))) return false;
            if (kind.SequenceEqual("mdat"u8)) return false;
            if (size == 1)
            {
                if (bytes.Length < 16) return null;
                size = BinaryPrimitives.ReadUInt64BigEndian(bytes[8..]);
                if (size < 16) return false;
            }
            if (size < 8 || size > (ulong)limit) return false;
            if (size > (ulong)bytes.Length) return null;
            if (kind.SequenceEqual("moov"u8)) return size > 16;
            bytes = bytes[(int)size..];
        }
        return false;
    }

    // The EBML signature also occurs on Matroska and audio-only WebM. Require
    // a webm DocType and the movie's video track before the first Cluster.
    internal static bool IsWebM(ReadOnlySpan<byte> data, long total)
    {
        int at = 0;
        if (!Element(data, ref at, out int id, out long size) || id != 0x1a45dfa3 ||
            size > 4096 || size > data.Length - at) return false;
        int end = at + (int)size;
        bool webm = false;
        while (at < end)
        {
            if (!Element(data[..end], ref at, out id, out size) || size > end - at) return false;
            if (id == 0x4282)
            {
                if (webm || !data.Slice(at, (int)size).SequenceEqual("webm"u8)) return false;
                webm = true;
            }
            at += (int)size;
        }
        if (!webm || !Element(data, ref at, out id, out size) || id != 0x18538067 || size != total - at)
            return false;
        bool info = false, video = false;
        for (int count = 0; count < 64 && Element(data, ref at, out id, out size); count++)
        {
            if (size <= 0 || size > data.Length - at) return false;
            if (id == 0x1549a966) info = true;
            if (id == 0x1654ae6b) video = VideoTrack(data.Slice(at, (int)size));
            if (id == 0x1f43b675) break;
            if (info && video) return true;
            at += (int)size;
        }
        return false;
    }

    private static bool VideoTrack(ReadOnlySpan<byte> tracks)
    {
        int at = 0;
        for (int i = 0; i < 64 && Element(tracks, ref at, out int id, out long length); i++)
        {
            if (length > tracks.Length - at) return false;
            int end = at + (int)length;
            if (id == 0xae)
            {
                bool video = false, codec = false;
                for (int j = 0; j < 128 && at < end; j++)
                {
                    if (!Element(tracks[..end], ref at, out id, out length) || length > end - at) return false;
                    var value = tracks.Slice(at, (int)length);
                    if (id == 0x83) video = value is [1];
                    if (id == 0x86) codec = value.StartsWith("V_"u8);
                    at += (int)length;
                }
                if (video && codec && at == end) return true;
            }
            at = end;
        }
        return false;
    }

    // EBML element IDs keep their leading marker. Lengths strip it. Only
    // finite sized elements can be used for a range-validated file prefix.
    private static bool Element(ReadOnlySpan<byte> data, ref int at, out int id, out long size)
    {
        id = 0;
        size = 0;
        if (at >= data.Length || data[at] < 16) return false;
        int count = System.Numerics.BitOperations.LeadingZeroCount((uint)data[at]) - 23;
        if (data.Length - at <= count) return false;
        while (count-- > 0) id = (id << 8) | data[at++];
        if (data[at] == 0) return false;
        count = System.Numerics.BitOperations.LeadingZeroCount((uint)data[at]) - 23;
        if (data.Length - at < count) return false;
        size = data[at++] & (0xff >> count);
        for (int i = 1; i < count; i++) size = (size << 8) | data[at++];
        return size != (1L << (7 * count)) - 1;
    }

    internal static EntityTagHeaderValue? StrongTag(HttpResponseMessage response, string source)
    {
        if (!response.Headers.NonValidated.TryGetValues("ETag", out var values) || values.Count != 1) return null;
        string value = values.First();
        // Commons returns an unquoted 32-hex version. Quote only this exact
        // provider form for If-Range and compare it again on every response.
        if (value.Length == 32 && value.All(char.IsAsciiHexDigit) &&
            new Uri(source).Host == "upload.wikimedia.org") value = "\"" + value + "\"";
        return EntityTagHeaderValue.TryParse(value, out var tag) && !tag.IsWeak && tag.Tag is not ("*" or "\"\"")
            ? tag : null;
    }

    internal static RangeConditionHeaderValue? Validator(HttpResponseMessage response, string source)
    {
        if (response.Headers.NonValidated.Contains("ETag"))
            return StrongTag(response,source) is { } tag ? new RangeConditionHeaderValue(tag) : null;

        // A subset of NASA SVS masters return no ETag at all. RFC 9110
        // 8.8.2.2 and 13.1.5 allow a strong Last-Modified in If-Range.
        // Only accept dated, immutable-looking exports with a full day of
        // clock separation. Never substitute a date for a weak/broken tag.
        if (!SupportsCatalogUrl(source) || new Uri(source).Host!="assets.science.nasa.gov" ||
            !response.Headers.NonValidated.TryGetValues("Date",out var dates) || dates.Count!=1 ||
            !response.Content.Headers.NonValidated.TryGetValues("Last-Modified",out var times) || times.Count!=1 ||
            response.Headers.Date is not { } date || response.Content.Headers.LastModified is not { } modified ||
            date-modified < TimeSpan.FromDays(1)) return null;
        return new RangeConditionHeaderValue(modified);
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
        request.Headers.UserAgent.ParseAdd("Togata/1.5 (https://github.com/M1gr4ine/Togata)");
        request.Headers.AcceptEncoding.ParseAdd("identity");
        if (prefix != null) request.Headers.IfRange = prefix.Version;
        var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token).ConfigureAwait(false);
        var headers = response.Content.Headers;
        var range = headers.ContentRange;
        string mime = prefix?.Mime ?? (request.RequestUri!.AbsolutePath.EndsWith(".webm", StringComparison.OrdinalIgnoreCase)
            ? "video/webm" : "video/mp4");
        if (response.StatusCode == HttpStatusCode.PartialContent && range?.Unit == "bytes" &&
            response.Headers.CacheControl?.NoStore != true &&
            (string.Equals(headers.ContentType?.MediaType, mime, StringComparison.OrdinalIgnoreCase) ||
                headers.ContentType?.MediaType == "application/octet-stream") &&
            range.From == from && range.To == to && range.Length is long total && total > to &&
            headers.ContentLength == to - from + 1 && headers.ContentEncoding.All(s => s == "identity") &&
            (prefix == null || (total == prefix.Total && prefix.Version.Equals(Validator(response, source)))))
            return response;
        response.Dispose();
        throw new InvalidDataException("源站范围、长度或版本已变化。");
    }

    // The writer fills blocks in order. A reader may use a block only after
    // its completion, including when cancellation interrupts a partial read.
    internal sealed class Prefix(string source)
    {
        // Long NASA documentary exports can carry a 4.9 MB front index.
        // Other catalogue sources keep the original prefix and request sizes.
        internal int Limit => Blocks.Length * BlockSize;
        internal string Source { get; } = source;
        internal CancellationTokenSource Stop { get; } = new(TimeSpan.FromSeconds(20));
        internal TaskCompletionSource<bool> Ready { get; } = Signal();
        internal TaskCompletionSource<bool> Complete { get; } = Signal();
        internal TaskCompletionSource<bool>[] Blocks { get; } =
            Enumerable.Range(0, (new Uri(source).Host=="images-assets.nasa.gov"?6*1024*1024:PrefixSize) / BlockSize).Select(_ => Signal()).ToArray();
        internal byte[] Bytes { get; set; } = [];
        internal bool PlaybackOnly { get; set; }
        internal bool WebM { get; } = new Uri(source).AbsolutePath.EndsWith(".webm", StringComparison.OrdinalIgnoreCase);
        internal string Mime => WebM ? "video/webm" : "video/mp4";
        internal long Total { get; set; }
        internal RangeConditionHeaderValue Version { get; set; } = null!;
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
