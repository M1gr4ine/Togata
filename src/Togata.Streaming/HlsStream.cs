using System.Collections.Concurrent;
using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;

namespace Togata.Streaming;

public sealed class HlsStream : IDisposable
{
    // Only the exact, random URL of a live in-process lease can receive hints.
    private static readonly ConcurrentDictionary<string, HlsStream> Streams = new(StringComparer.Ordinal);
    internal static HlsStream? Find(string url) => Streams.GetValueOrDefault(url);
    private readonly HlsBuffer _owner;
    private readonly Asset _asset;
    private readonly TcpListener _listener = new(IPAddress.Loopback, 0);
    private readonly string _prefix = "/" + Convert.ToHexString(RandomNumberGenerator.GetBytes(24)) + "/";
    private readonly string _host;
    private readonly CancellationTokenSource _end = new();
    private readonly SemaphoreSlim _slots = new(5, 5);
    private readonly byte[] _playlist;
    private int _faulted;
    private int _disposed;
    private readonly object _lookaheadLock = new();
    private readonly Dictionary<int, CancellationTokenSource> _lookahead = [];
    private long _generation;
    private (int Index, CancellationTokenSource Consumer)? _waiting;
    private int? _hint;
    private (long Generation, int Target)? _lastRemoteSeek;
    private readonly SemaphoreSlim? _captionSlot;

    public string Url { get; }
    public HlsInfo Info => _asset.Info;
    public IReadOnlyList<HlsCaption> Captions { get; } = [];
    public bool IsFaulted => Volatile.Read(ref _faulted) != 0;
    public event Action? Faulted;

    internal HlsStream(HlsBuffer owner, Asset asset)
    {
        _owner = owner;
        _asset = asset;
        if (asset.Subtitles is { Length: > 0 } tracks)
        {
            Captions = Array.AsReadOnly(tracks.Select(t => t.Info).ToArray());
            _captionSlot = new SemaphoreSlim(1, 1);
        }
        _playlist = Encoding.ASCII.GetBytes(asset.List.Render());
        _listener.Start(8);
        _host = $"127.0.0.1:{((IPEndPoint)_listener.LocalEndpoint).Port}";
        Url = $"http://{_host}{_prefix}index.m3u8";
        // Open is playback intent. Overlap the first download with player
        // initialization and adopt a second download only if already running.
        lock (_lookaheadLock)
        {
            Prefetch(0);
            if (asset.List.Parts.Length > 1) Prefetch(1, joinOnly: true);
        }
        _ = ListenAsync(_end.Token);
        Streams[Url] = this;
    }

    /// Load one optional text track for this lease as sanitized UTF-8 WebVTT.
    public async Task<byte[]> ReadCaptionAsync(int id, CancellationToken token = default)
    {
        if (_captionSlot == null || (uint)id >= (uint)Captions.Count)
            throw new InvalidDataException("找不到所选字幕。");
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token, _end.Token);
        deadline.CancelAfter(TimeSpan.FromSeconds(20));
        try
        {
            await _captionSlot.WaitAsync(deadline.Token).ConfigureAwait(false);
            try
            {
                var result = await _owner.CaptionAsync(_asset, _asset.Subtitles![id].Url, deadline.Token)
                    .ConfigureAwait(false);
                deadline.Token.ThrowIfCancellationRequested();
                return result;
            }
            finally { _captionSlot.Release(); }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested || _end.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception ex) when (ex is HttpRequestException or IOException or InvalidDataException
            or FormatException or ArgumentException or TimeoutException or OperationCanceledException or ObjectDisposedException)
        {
            // Never report a signed URL or treat an optional track as a video fault.
            throw new InvalidDataException("此字幕暂时不可用或格式不受支持。");
        }
    }

    internal void PrepareSeek(double seconds, bool outsideCache)
    {
        lock (_lookaheadLock)
        {
            if (Volatile.Read(ref _disposed) != 0) return;
            if (!outsideCache || seconds < 0 || seconds >= _asset.List.Duration || !double.IsFinite(seconds))
            {
                // An in-cache seek may have no HTTP GET at all. Keep the
                // current read and its successor, retire only a stale hint.
                if (_hint is int old && _lookahead.TryGetValue(old, out var stale)) stale.Cancel();
                _hint = null;
                _lastRemoteSeek = null;
                return;
            }
            int target = _asset.List.SegmentAt(seconds);
            if (_hint == target) return;
            // A late GET for the previous position must not start more work.
            _lastRemoteSeek = (++_generation, target);
            _hint = target;
            foreach (var (part, source) in _lookahead.ToArray())
                if (part != target) source.Cancel();
            Prefetch(target);
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        Streams.TryRemove(Url, out _);
        _end.Cancel();
        _listener.Stop();
        Faulted = null;
    }

    private void Fail()
    {
        if (_end.IsCancellationRequested || Interlocked.Exchange(ref _faulted, 1) != 0) return;
        try { Faulted?.Invoke(); }
        catch (Exception) { /* A consumer callback must not terminate the TCP accept loop. */ }
    }

    private async Task ListenAsync(CancellationToken token)
    {
        try
        {
            while (!token.IsCancellationRequested)
            {
                await _slots.WaitAsync(token).ConfigureAwait(false);
                var client = await _listener.AcceptTcpClientAsync(token).ConfigureAwait(false);
                _ = ServeAsync(client, token);
            }
        }
        catch (Exception e) when (e is SocketException or OperationCanceledException or ObjectDisposedException)
        {
            if (!token.IsCancellationRequested) Fail();
        }
    }

    private async Task ServeAsync(TcpClient client, CancellationToken lifetime)
    {
        using var connection = client;
        using var consumer = CancellationTokenSource.CreateLinkedTokenSource(lifetime);
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(consumer.Token);
        Task monitor = Task.CompletedTask;
        var ct = deadline.Token;
        deadline.CancelAfter(TimeSpan.FromSeconds(5));
        try
        {
            connection.NoDelay = true;
            var stream = connection.GetStream();
            var request = await RequestAsync(stream, ct).ConfigureAwait(false);
            if (request == null)
            {
                await ErrorAsync(stream, "404 Not Found", ct).ConfigureAwait(false);
                return;
            }
            deadline.CancelAfter(TimeSpan.FromSeconds(32));
            var (index, head, range) = request.Value;
            long generation = 0;
            byte[] data;
            if (index < 0) data = _playlist;
            else
            {
                monitor = WatchDisconnectAsync(connection.Client, consumer);
                try
                {
                    Task<byte[]> pending;
                    if (head) pending = _owner.ReadAsync(_asset, index, ct);
                    else
                    {
                        lock (_lookaheadLock)
                        {
                            // Attach the real consumer before retiring the speculative one.
                            // The shared fetch survives handoff but stops on a seek/RST.
                            generation = ++_generation;
                            _waiting = (index, consumer);
                            if (_hint == index) _hint = null;
                            pending = _owner.ReadAsync(_asset, index, ct);
                            foreach (var (part, source) in _lookahead.ToArray())
                            {
                                // A Range retry of the same segment still needs
                                // its successor. A real seek retires stale work.
                                if (part != index + 1 && part != _hint) source.Cancel();
                            }
                        }
                        if (index > 0) _owner.LeaveStart(this, _asset);
                    }
                    data = await pending.ConfigureAwait(false);
                }
                catch (Exception ex) when (ex is IOException or HttpRequestException or InvalidDataException
                    or OperationCanceledException or TimeoutException or FormatException or ArgumentException)
                {
                    if (!consumer.IsCancellationRequested && !PeerClosed(connection.Client))
                    {
                        // The old upstream may time out before its replacement
                        // is ready. Report the failure on that socket only.
                        bool obsolete;
                        lock (_lookaheadLock)
                            obsolete = !head && _lastRemoteSeek is { } seek &&
                                generation < seek.Generation && Math.Abs(index - seek.Target) > 1;
                        if (!obsolete) Fail();
                        await ErrorAsync(stream, "502 Bad Gateway", ct).ConfigureAwait(false);
                    }
                    return;
                }
                finally
                {
                    lock (_lookaheadLock)
                        if (_waiting?.Consumer == consumer) _waiting = null;
                }
            }

            int start = 0, end = data.Length - 1;
            if (range != null)
            {
                if (range.From is { } first)
                {
                    start = (int)Math.Min(first, data.Length);
                    end = (int)Math.Min(range.To ?? end, end);
                }
                else start = (int)Math.Max(0, data.Length - range.To!.Value);
                if (start > end)
                {
                    await ErrorAsync(stream, "416 Range Not Satisfiable", ct, $"Content-Range: bytes */{data.Length}\r\n")
                        .ConfigureAwait(false);
                    return;
                }
            }
            var mime = index < 0 ? "application/vnd.apple.mpegurl" : "video/mp2t";
            string status = range == null ? "200 OK" : "206 Partial Content";
            string partial = range == null ? "" : $"Content-Range: bytes {start}-{end}/{data.Length}\r\n";
            string headers = $"HTTP/1.1 {status}\r\nContent-Type: {mime}\r\nContent-Length: {end-start+1}\r\n"
                + partial + "Cache-Control: no-store\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n";
            await stream.WriteAsync(Encoding.ASCII.GetBytes(headers), ct).ConfigureAwait(false);
            if (!head)
            {
                if (index >= 0) ScheduleNext(index, generation);
                await stream.WriteAsync(data.AsMemory(start, end-start+1), ct).ConfigureAwait(false);
            }
        }
        catch (Exception e) when (e is IOException or SocketException or OperationCanceledException
            or ObjectDisposedException or InvalidOperationException) { /* Client closed or timed out. */ }
        finally
        {
            consumer.Cancel();
            await monitor.ConfigureAwait(false);
            _slots.Release();
        }
    }

    // Exactly one request per TCP connection. FIN, RST or extra input means the
    // consumer is gone. Its token is distinct from the upstream timeout.
    private static async Task WatchDisconnectAsync(Socket socket, CancellationTokenSource consumer)
    {
        try { await socket.ReceiveAsync(new byte[1], SocketFlags.Peek, consumer.Token).ConfigureAwait(false); }
        catch (Exception e) when (e is SocketException or OperationCanceledException or ObjectDisposedException) { }
        if (!consumer.IsCancellationRequested) consumer.Cancel();
    }

    private static bool PeerClosed(Socket socket)
    {
        // A reset may race the completion callback of ReceiveAsync.
        try { return !socket.Connected || socket.Poll(0, SelectMode.SelectRead); }
        catch (Exception e) when (e is SocketException or ObjectDisposedException) { return true; }
    }

    private void ScheduleNext(int index, long generation)
    {
        lock (_lookaheadLock)
        {
            if (_generation != generation || _end.IsCancellationRequested || _hint != null) return;
            if (index + 1 < _asset.List.Parts.Length) Prefetch(index + 1);
        }
    }

    private void Prefetch(int index, bool joinOnly = false)
    {
        if (_lookahead.TryGetValue(index, out var existing) && !existing.IsCancellationRequested) return;
        var source = CancellationTokenSource.CreateLinkedTokenSource(_end.Token);
        var pending = joinOnly ? _owner.JoinAsync(_asset, index, source.Token)
            : _owner.ReadAsync(_asset, index, source.Token);
        if (pending == null)
        {
            source.Dispose();
            return;
        }
        _lookahead[index] = source;
        _ = PrefetchAsync(index, pending, source, _waiting?.Consumer);
    }

    private async Task PrefetchAsync(int index, Task<byte[]> pending, CancellationTokenSource source,
        CancellationTokenSource? previous)
    {
        try { await pending.ConfigureAwait(false); }
        catch (Exception) { /* Speculative. A player request retries before signalling a fault. */ }
        finally
        {
            lock (_lookaheadLock)
            {
                if (_lookahead.GetValueOrDefault(index) == source)
                {
                    _lookahead.Remove(index);
                    if (_hint == index)
                    {
                        _hint = null;
                        // Only retire an older, still unanswered GET after a
                        // distant, uncached target passed whole-TS validation.
                        // A newer GET or another seek makes this hint obsolete.
                        if (pending.IsCompletedSuccessfully && !source.IsCancellationRequested &&
                            _waiting is { } old && old.Consumer == previous &&
                            Math.Abs(old.Index - index) > 1)
                            old.Consumer.Cancel();
                    }
                }
            }
            source.Dispose();
        }
    }

    private async Task<(int Index, bool Head, RangeItemHeaderValue? Range)?> RequestAsync(NetworkStream stream,
        CancellationToken token)
    {
        byte[] data = new byte[8192];
        int length = 0;
        while (length < data.Length)
        {
            int read = await stream.ReadAsync(data.AsMemory(length), token).ConfigureAwait(false);
            if (read == 0) return null;
            length += read;
            if (!data.AsSpan(0, length).EndsWith("\r\n\r\n"u8)) continue;
            var lines = Encoding.ASCII.GetString(data, 0, length - 4).Split("\r\n");
            var fields = lines[0].Split(' ');
            if (fields.Length != 3 || fields[0] is not ("GET" or "HEAD")
                || fields[2] is not ("HTTP/1.1" or "HTTP/1.0")
                || !fields[1].StartsWith(_prefix, StringComparison.Ordinal)) return null;
            bool host = false;
            RangeItemHeaderValue? range = null;
            foreach (var line in lines.Skip(1))
            {
                var sep = line.IndexOf(':');
                if (sep <= 0 || char.IsWhiteSpace(line[0]) || char.IsWhiteSpace(line[sep-1])) return null;
                var value = line[(sep + 1)..].Trim();
                switch (line[..sep].ToLowerInvariant())
                {
                    case "host":
                        if (host || value != _host) return null;
                        host = true;
                        break;
                    case "range":
                        if (range != null || !RangeHeaderValue.TryParse(value, out var parsed)
                            || parsed.Unit != "bytes" || parsed.Ranges.Count != 1) return null;
                        range = parsed.Ranges.First();
                        break;
                    case "transfer-encoding" or "origin" or "upgrade":
                    case "content-length" when value != "0":
                        return null;
                }
            }
            if (!host) return null;
            string name = fields[1][_prefix.Length..];
            int index = -1;
            if (name != "index.m3u8" && (!name.EndsWith(".ts", StringComparison.Ordinal)
                || !int.TryParse(name.AsSpan(0, name.Length-3), NumberStyles.None, CultureInfo.InvariantCulture, out index)
                || index < 0 || index >= _asset.List.Parts.Length || name != $"{index}.ts")) return null;
            return (index, fields[0] == "HEAD", range);
        }
        return null;
    }

    private static ValueTask ErrorAsync(NetworkStream stream, string status, CancellationToken ct, string extra = "") =>
        stream.WriteAsync(Encoding.ASCII.GetBytes($"HTTP/1.1 {status}\r\n{extra}Content-Length: 0\r\nConnection: close\r\n\r\n"), ct);
}
