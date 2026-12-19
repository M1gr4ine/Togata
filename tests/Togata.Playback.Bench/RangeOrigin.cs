using System.Net;
using System.Net.Sockets;
using System.Text;

// Ephemeral loopback origin serving only the known, generated fixtures.
// Force connection-close responses so each Range transaction is visible.
internal sealed class RangeOrigin : IAsyncDisposable
{
    private readonly TcpListener _listener = new(IPAddress.Loopback, 0);
    private readonly CancellationTokenSource _stopping = new();
    private readonly Dictionary<string, byte[]> _fixtures = new();
    private readonly Task _accept;
    private int _requests, _ranges, _segments, _unexpected;

    public string Base => $"http://127.0.0.1:{((IPEndPoint)_listener.LocalEndpoint).Port}/";
    public int Requests => _requests;
    public int Ranges => _ranges;
    public int Segments => _segments;
    public int Unexpected => _unexpected;
    public int Version { get; set; } = 1;
    public TaskCompletionSource<bool>? ResumePrefix { get; set; }

    public TaskCompletionSource PrefixHeaders { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public SemaphoreSlim StalledSeek { get; } = new(0);
    public SemaphoreSlim AbandonedSeek { get; } = new(0);

    public RangeOrigin(string root, byte[]? webm = null)
    {
        foreach (string name in new[] { "1080p-h264.mp4", "2160p-hevc10.mp4", "stream.m3u8",
                     "segment0.ts", "segment1.ts", "segment2.ts", "segment3.ts" })
            _fixtures["/" + name] = File.ReadAllBytes(Path.Combine(root, name));
        if (webm != null) _fixtures["/catalog.webm"] = webm;
        _listener.Start();
        _fixtures["/playlist.m3u"] = _fixtures["/fake.m3u8"] =
            Encoding.ASCII.GetBytes("#EXTM3U\n" + Base + "unexpected.mp4\n");
        _accept = AcceptAsync(_stopping.Token);
    }

    private async Task AcceptAsync(CancellationToken token)
    {
        try
        {
            while (!token.IsCancellationRequested)
            {
                var socket = await _listener.AcceptTcpClientAsync(token);
                _ = ServeAsync(socket, token);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }

    private async Task ServeAsync(TcpClient client, CancellationToken token)
    {
        using var connection = client;
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(TimeSpan.FromSeconds(15));
        token = timeout.Token;
        try
        {
            using var stream = client.GetStream();
            using var reader = new StreamReader(stream, Encoding.ASCII, leaveOpen: true);
            string[]? first = (await reader.ReadLineAsync(token))?.Split(' ');
            if (first is not [("GET" or "HEAD"), _, ..]) return;
            string path = first[1].Split('?')[0];
            string? range = null;
            while (await reader.ReadLineAsync(token) is { Length: > 0 } line)
            {
                if (line.StartsWith("Range: bytes=", StringComparison.OrdinalIgnoreCase))
                    range = line[13..];
            }
            Interlocked.Increment(ref _requests);
            if (path == "/unexpected.mp4") Interlocked.Increment(ref _unexpected);
            if (path.EndsWith(".ts")) Interlocked.Increment(ref _segments);

            if (!_fixtures.TryGetValue(path, out var data))
            {
                await stream.WriteAsync("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"u8.ToArray(), token);
                return;
            }
            int from = 0, to = data.Length - 1;
            string status = "200 OK", contentRange = "";
            if (range != null)
            {
                string[] bounds = range.Split('-');
                if (bounds.Length != 2 || !int.TryParse(bounds[0], out from) ||
                    (bounds[1].Length != 0 && !int.TryParse(bounds[1], out to)) ||
                    from < 0 || from >= data.Length || from > to)
                {
                    await stream.WriteAsync("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"u8.ToArray(), token);
                    return;
                }
                to = Math.Min(to, data.Length - 1);
                Interlocked.Increment(ref _ranges);
                status = "206 Partial Content";
                contentRange = $"Content-Range: bytes {from}-{to}/{data.Length}\r\n";
            }
            string type = Path.GetExtension(path) switch
            {
                ".webm" => "video/webm",
                ".m3u8" => "application/vnd.apple.mpegurl",
                ".m3u" => "audio/x-mpegurl",
                ".ts" => "video/mp2t",
                _ => "video/mp4"
            };
            if (first[1].EndsWith("?wrong-mime")) type = "video/mp4";
            int length = to - from + 1;
            if (first[1].EndsWith("?seek") && from >= Togata.Playback.ProgressiveCache.PrefixSize && length == 1234)
            {
                StalledSeek.Release();
                try { _ = await stream.ReadAsync(new byte[1], token); }
                finally { AbandonedSeek.Release(); }
                return;
            }
            string tag = first[1].EndsWith("?weak") ? "W/" : "";
            string policy = first[1].EndsWith("?no-store") ? "Cache-Control: no-store\r\n" : "";
            string header = $"HTTP/1.1 {status}\r\nContent-Type: {type}\r\nETag: {tag}\"rev-{Version}\"\r\nAccept-Ranges: bytes\r\n{policy}" +
                            $"{contentRange}Content-Length: {length}\r\nConnection: close\r\n\r\n";
            await stream.WriteAsync(Encoding.ASCII.GetBytes(header), token);
            if (first[0] != "GET") return;
            if (first[1].EndsWith("?no-body"))
            {
                PrefixHeaders.TrySetResult();
                _ = await stream.ReadAsync(new byte[1], token);
                return;
            }
            if (first[1].EndsWith("?tail"))
            {
                var head = new byte[Togata.Playback.ProgressiveCache.BlockSize];
                "\0\0\0\u0008ftyp\0\0\0\u0008mdat"u8.CopyTo(head);
                await stream.WriteAsync(head, token);
                if (ResumePrefix is { } pending) await pending.Task.WaitAsync(token);
                return;
            }
            if (from == 0 && length == Togata.Playback.ProgressiveCache.PrefixSize && ResumePrefix is { } gate)
            {
                int block = Togata.Playback.ProgressiveCache.BlockSize;
                await stream.WriteAsync(data.AsMemory(0, block), token);
                if (!await gate.Task.WaitAsync(token)) return;
                from += block;
                length -= block;
            }
            await stream.WriteAsync(data.AsMemory(from, length), token);
        }
        catch (IOException) { /* libmpv drops requests when seeking and switching. */ }
        catch (OperationCanceledException) { }
    }

    public async ValueTask DisposeAsync()
    {
        await _stopping.CancelAsync();
        _listener.Stop();
        await _accept;
        _stopping.Dispose();
    }
}
