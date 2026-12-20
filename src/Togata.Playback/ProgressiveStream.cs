using System.Buffers;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using static Togata.Playback.ProgressiveCache;

namespace Togata.Playback;

/// <summary>A cancellable loopback lease for one registered movie, including a prefix still in flight.</summary>
public sealed class ProgressiveStream : IDisposable
{
    private readonly HttpClient _client;
    internal Prefix Entry { get; }
    private readonly Action<Prefix> _invalidate;
    private readonly Action<ProgressiveStream> _release;
    private readonly TcpListener _listener = new(IPAddress.Loopback, 0);
    private readonly CancellationTokenSource _stop = new();
    private readonly SemaphoreSlim _slots = new(4, 4);
    private readonly string _host;
    private readonly string _path;
    private long _cachedBytes, _upstreamBytes;
    private int _disposed, _faulted;

    public string Source => Entry.Source;
    public string Url => $"http://{_host}{_path}";
    public bool IsFaulted => Volatile.Read(ref _faulted) != 0;
    public event Action? Faulted;
    internal long CachedBytes => Interlocked.Read(ref _cachedBytes);
    internal long UpstreamBytes => Interlocked.Read(ref _upstreamBytes);

    internal ProgressiveStream(HttpClient client, Prefix prefix, Action<Prefix> invalidate, Action<ProgressiveStream> release)
    {
        _path = "/" + Convert.ToHexString(RandomNumberGenerator.GetBytes(24)) + (prefix.WebM ? ".webm" : ".mp4");
        _client = client;
        Entry = prefix;
        _invalidate = invalidate;
        _release = release;
        _listener.ExclusiveAddressUse = true;
        _listener.Start(8);
        _host = _listener.LocalEndpoint.ToString()!;
        _ = AcceptAsync(_stop.Token);
    }

    private async Task AcceptAsync(CancellationToken token)
    {
        try
        {
            while (!token.IsCancellationRequested)
            {
                var socket = await _listener.AcceptTcpClientAsync(token).ConfigureAwait(false);
                if (!await _slots.WaitAsync(TimeSpan.FromMilliseconds(300)).ConfigureAwait(false))
                { socket.Dispose(); continue; }
                _ = ServeAsync(socket, token);
            }
        }
        catch (Exception e) when (e is SocketException or OperationCanceledException or ObjectDisposedException)
        {
            if (!token.IsCancellationRequested) Fail();
        }
    }

    private async Task ServeAsync(TcpClient socket, CancellationToken shutdown)
    {
        using var client = socket;
        using var request = CancellationTokenSource.CreateLinkedTokenSource(shutdown);
        var token = request.Token;
        try
        {
            client.NoDelay = true;
            using var stream = client.GetStream();
            request.CancelAfter(TimeSpan.FromSeconds(5));
            string[]? lines = await ReadHeadersAsync(stream, token).ConfigureAwait(false);
            if (lines is null || !Parse(lines, out bool head, out string? range, out string? ifRange))
            {
                await SendAsync(stream, "404 Not Found", 0, "", token).ConfigureAwait(false);
                return;
            }
            request.CancelAfter(Timeout.InfiniteTimeSpan);
            _ = CancelOnDisconnectAsync(client.Client, request, token);
            bool ready = false;
            if (!IsFaulted)
            {
                try { ready = await Entry.Ready.Task.WaitAsync(TimeSpan.FromSeconds(4), token).ConfigureAwait(false); }
                catch (TimeoutException) { }
            }
            if (!ready)
            {
                if (token.IsCancellationRequested || client.Client.Poll(0, SelectMode.SelectRead)) return;
                Fail();
                await SendAsync(stream, "502 Bad Gateway", 0, "", token).ConfigureAwait(false);
                return;
            }
            if (ifRange != null && ifRange != Entry.Version.ToString()) range = null;
            long total = Entry.Total;
            if (!Bounds(total, range, out long start, out long end))
            {
                await SendAsync(stream, "416 Range Not Satisfiable", 0, $"Content-Range: bytes */{total}\r\n", token)
                    .ConfigureAwait(false);
                return;
            }
            string partial = range == null ? "" : $"Content-Range: bytes {start}-{end}/{total}\r\n";
            string validator = Entry.Version.EntityTag!=null ? "ETag" : "Last-Modified";
            string headers = $"Accept-Ranges: bytes\r\nContent-Type: {Entry.Mime}\r\n{validator}: {Entry.Version}\r\n{partial}";
            string status = range == null ? "200 OK" : "206 Partial Content";
            if (head)
            {
                await SendAsync(stream, status, end - start + 1, headers, token).ConfigureAwait(false);
                return;
            }

            // Let the continuation start while libmpv consumes the prefix.
            long tailStart = Math.Max(start, Entry.Bytes.Length);
            // High-bitrate UHD films consume a 4 MiB range in less than half
            // a second. Stream longer bounded ranges without buffering the body.
            int rangeSize = Entry.Total >= 20L*1024*1024*1024 && Entry.Limit>PrefixSize ? PrefixSize*4 : PrefixSize;
            long tailEnd = Math.Min(end, tailStart + rangeSize - 1);
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
            deadline.CancelAfter(TimeSpan.FromSeconds(12));
            Task<HttpResponseMessage>? pending = end >= tailStart
                ? FetchAsync(_client, Source, tailStart, tailEnd, Entry, deadline.Token)
                : null;
            bool sentHeaders = false;
            HttpResponseMessage? response = null;
            try
            {
                if (start >= Entry.Bytes.Length && pending != null)
                {
                    response = await pending.ConfigureAwait(false);
                    pending = null;
                }
                await SendAsync(stream, status, end - start + 1, headers, token).ConfigureAwait(false);
                sentHeaders = true;
                for (long offset = start; offset <= end && offset < Entry.Bytes.Length;)
                {
                    int position = (int)offset;
                    int block = position / BlockSize;
                    if (!await Entry.Blocks[block].Task.WaitAsync(TimeSpan.FromSeconds(2), token).ConfigureAwait(false))
                        throw new InvalidDataException("片头传输中断。");
                    int count = (int)Math.Min(end + 1, (block + 1) * BlockSize) - position;
                    await WriteAsync(stream, Entry.Bytes.AsMemory(position, count), request).ConfigureAwait(false);
                    Interlocked.Add(ref _cachedBytes, count);
                    offset += count;
                }
                if (pending != null)
                {
                    response = await pending.ConfigureAwait(false);
                    pending = null;
                }
                if (response != null)
                {
                    using var bodyDeadline = CancellationTokenSource.CreateLinkedTokenSource(token);
                    // Finish bounded responses instead of abandoning an open-ended
                    // transfer on every seek. This keeps the pooled connection reusable.
                    while (true)
                    {
                        await ForwardAsync(response, stream, tailEnd - tailStart + 1, request, bodyDeadline).ConfigureAwait(false);
                        response.Dispose();
                        response = null;
                        if (tailEnd == end) break;
                        tailStart = tailEnd + 1;
                        tailEnd = Math.Min(end, tailStart + rangeSize - 1);
                        bodyDeadline.CancelAfter(TimeSpan.FromSeconds(12));
                        response = await FetchAsync(_client, Source, tailStart, tailEnd, Entry, bodyDeadline.Token)
                            .ConfigureAwait(false);
                    }
                }
            }
            catch (Exception e) when (e is HttpRequestException or InvalidDataException or OperationCanceledException or TimeoutException)
            {
                if (token.IsCancellationRequested || client.Client.Poll(0, SelectMode.SelectRead)) return;
                Fail();
                if (!sentHeaders) await SendAsync(stream, "502 Bad Gateway", 0, "", token).ConfigureAwait(false);
            }
            finally
            {
                response?.Dispose();
                if (pending != null)
                {
                    deadline.Cancel();
                    try { (await pending.ConfigureAwait(false)).Dispose(); }
                    catch (Exception e) when (e is HttpRequestException or InvalidDataException or OperationCanceledException
                                              or IOException or ObjectDisposedException)
                    { }
                }
            }
        }
        catch (Exception e) when (e is IOException or SocketException or ObjectDisposedException or OperationCanceledException)
        {
            // A disconnected player should not invalidate the reusable prefix.
        }
        finally
        {
            request.Cancel();
            _slots.Release();
        }
    }

    private async Task ForwardAsync(HttpResponseMessage response, NetworkStream output, long remaining,
        CancellationTokenSource request, CancellationTokenSource deadline)
    {
        byte[] buffer = ArrayPool<byte>.Shared.Rent(64 * 1024);
        try
        {
            await using var input = await response.Content.ReadAsStreamAsync(request.Token).ConfigureAwait(false);
            while (remaining > 0)
            {
                deadline.CancelAfter(TimeSpan.FromSeconds(12));
                int n;
                try
                {
                    n = await input.ReadAsync(buffer.AsMemory(0, (int)Math.Min(remaining, buffer.Length)), deadline.Token)
                        .ConfigureAwait(false);
                }
                catch (IOException e) { throw new InvalidDataException("上游传输中断。", e); }
                deadline.CancelAfter(Timeout.InfiniteTimeSpan);
                if (n == 0) throw new InvalidDataException("上游文件提前结束。");
                await WriteAsync(output, buffer.AsMemory(0, n), request).ConfigureAwait(false);
                Interlocked.Add(ref _upstreamBytes, n);
                remaining -= n;
            }
        }
        finally { ArrayPool<byte>.Shared.Return(buffer); }
    }

    private static async Task WriteAsync(NetworkStream stream, ReadOnlyMemory<byte> bytes, CancellationTokenSource request)
    {
        request.CancelAfter(TimeSpan.FromMinutes(2));
        await stream.WriteAsync(bytes, request.Token).ConfigureAwait(false);
        request.CancelAfter(Timeout.InfiniteTimeSpan);
    }

    private static async Task CancelOnDisconnectAsync(Socket socket, CancellationTokenSource request, CancellationToken token)
    {
        try { await socket.ReceiveAsync(new byte[1], SocketFlags.Peek, token).ConfigureAwait(false); }
        catch (Exception e) when (e is OperationCanceledException or SocketException or ObjectDisposedException) { }
        try { if (!token.IsCancellationRequested) request.Cancel(); }
        catch (ObjectDisposedException) { }
    }


    private static async Task<string[]?> ReadHeadersAsync(NetworkStream stream, CancellationToken token)
    {
        byte[] data = new byte[8192];
        int count = 0;
        while (count < data.Length)
        {
            int n = await stream.ReadAsync(data.AsMemory(count), token).ConfigureAwait(false);
            if (n == 0) return null;
            count += n;
            int split = data.AsSpan(0, count).IndexOf("\r\n\r\n"u8);
            if (split >= 0)
                return count == split + 4 ? Encoding.ASCII.GetString(data, 0, split).Split("\r\n") : null;
        }
        return null;
    }

    private bool Parse(string[] lines, out bool head, out string? range, out string? ifRange)
    {
        head = false;
        range = ifRange = null;
        var first = lines[0].Split(' ');
        if (first is not [("GET" or "HEAD"), _, ("HTTP/1.0" or "HTTP/1.1")] ||
            first[1] != _path || lines.Length > 64) return false;
        head = first[0] == "HEAD";
        bool host = false;
        foreach (var line in lines.AsSpan(1))
        {
            int sep = line.IndexOf(':');
            if (sep <= 0) return false;
            string value = line[(sep + 1)..].Trim();
            switch (line[..sep].ToLowerInvariant())
            {
                case "host":
                    if (host || value != _host) return false;
                    host = true;
                    break;
                case "range":
                    if (range != null) return false;
                    range = value;
                    break;
                case "if-range":
                    if (ifRange != null) return false;
                    ifRange = value;
                    break;
                case "content-length" when value != "0":
                case "transfer-encoding":
                case "origin":
                    return false;
            }
        }
        return host;
    }

    private static bool Bounds(long size, string? range, out long from, out long to)
    {
        from = 0;
        to = size - 1;
        if (range == null) return true;
        if (!RangeHeaderValue.TryParse(range, out var parsed) || parsed.Unit != "bytes" ||
            parsed.Ranges.Count != 1) return false;
        var part = parsed.Ranges.Single();
        if (part.From.HasValue) { from = part.From.Value; to = Math.Min(to, part.To ?? to); }
        else if (part.To.HasValue) from = Math.Max(0, size - part.To.Value);
        else return false;
        return from <= to && from < size;
    }

    private static ValueTask SendAsync(NetworkStream stream, string status, long size, string extra, CancellationToken token)
    {
        string text = $"HTTP/1.1 {status}\r\nContent-Length: {size}\r\n{extra}Cache-Control: no-store\r\nConnection: close\r\n\r\n";
        return stream.WriteAsync(Encoding.ASCII.GetBytes(text), token);
    }

    private void Fail()
    {
        if (Volatile.Read(ref _disposed) != 0 || Interlocked.Exchange(ref _faulted, 1) != 0) return;
        _invalidate(Entry);
        try { Faulted?.Invoke(); }
        catch (Exception error) { System.Diagnostics.Trace.TraceError(error.Message); }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        _stop.Cancel();
        _listener.Stop();
        _stop.Dispose();
        _release(this);
    }
}
