using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text;

internal sealed class TraceLog
{
    public bool StallOld { get; init; }
    public readonly ConcurrentQueue<object> Entries = new();
    public readonly Stopwatch Clock = Stopwatch.StartNew();
    public void Record(string kind, double target) =>
        Entries.Enqueue(new { ms = Math.Round(Clock.Elapsed.TotalMilliseconds, 2), kind, target });
}

internal sealed class Segments(string folder, TraceLog trace) : HttpMessageHandler
{
    public const string Url = "https://seek.example/stream.m3u8";
    public int Requests, Cancelled;
    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage msg, CancellationToken token)
    {
        var name = Path.GetFileName(msg.RequestUri!.AbsolutePath);
        if (name == "stream.m3u8")
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(File.ReadAllText(Path.Combine(folder, name))) };
        int index = int.Parse(Path.GetFileNameWithoutExtension(name));
        if (msg.Headers.Range == null)
        {
            Interlocked.Increment(ref Requests);
            trace.Record("segment", index);
            try { await Task.Delay(trace.StallOld && index is 19 or 22 ? 1600 : 220, token); }
            catch (OperationCanceledException)
            {
                trace.Record("abort segment", index);
                Interlocked.Increment(ref Cancelled);
                throw;
            }
            trace.Record("ready segment", index);
        }
        var input = File.OpenRead(Path.Combine(folder, $"{index}.ts"));
        return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StreamContent(input) };
    }
}

// TCP for both legs of the MP4 proxy. Cancellation is counted at the simulated
// origin, including disconnects while the first response byte is still pending.
internal sealed class Ranges : IDisposable
{
    private readonly TcpListener _server = new(IPAddress.Loopback, 0);
    private readonly CancellationTokenSource _stop = new();
    private readonly byte[] _bytes;
    private readonly TraceLog _trace;
    public string Url => $"http://{_server.LocalEndpoint}/range.mp4";
    public int Requests, Cancelled;
    public Ranges(string folder, TraceLog trace)
    {
        _bytes = File.ReadAllBytes(Path.Combine(folder, "range.mp4"));
        _trace = trace;
        _server.Start();
        _ = Run(_stop.Token);
    }

    public void Dispose()
    {
        _stop.Cancel();
        _server.Stop();
        _stop.Dispose();
    }

    private async Task Run(CancellationToken token)
    {
        try
        {
            while (true)
                _ = Send(await _server.AcceptTcpClientAsync(token), token);
        }
        catch (Exception) when (token.IsCancellationRequested) { }
    }

    private static async Task Watch(Socket socket, CancellationTokenSource stop)
    {
        try { await socket.ReceiveAsync(new byte[1], SocketFlags.Peek, stop.Token); }
        catch (Exception e) when (e is SocketException or OperationCanceledException or ObjectDisposedException) { }
        if (!stop.IsCancellationRequested) stop.Cancel();
    }

    private async Task Send(TcpClient client, CancellationToken stop)
    {
        using var connection = client;
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop);
        var ct = timeout.Token;
        int from = -1, to = -1;
        Task watcher = Task.CompletedTask;
        try
        {
            client.NoDelay = true;
            using var output = client.GetStream();
            using var input = new StreamReader(output, Encoding.ASCII, leaveOpen: true);
            if (await input.ReadLineAsync(ct) != "GET /range.mp4 HTTP/1.1") return;
            while (await input.ReadLineAsync(ct) is { Length: > 0 } line)
            {
                if (!line.StartsWith("Range: bytes=", StringComparison.OrdinalIgnoreCase)) continue;
                var parts = line[13..].Split('-');
                if (parts.Length != 2 || !int.TryParse(parts[0], out from) || !int.TryParse(parts[1], out to)) return;
            }
            if (from < 0 || from > to || to >= _bytes.Length) return;
            watcher = Watch(client.Client, timeout);
            Interlocked.Increment(ref Requests);
            _trace.Record("range", from);
            await Task.Delay(_trace.StallOld && from is > 120000000 and < 130000000 ? 1600 : 135, ct);
            string headers = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nAccept-Ranges: bytes\r\n" +
                $"ETag: \"sample-1\"\r\nContent-Range: bytes {from}-{to}/{_bytes.Length}\r\n" +
                $"Content-Length: {to - from + 1}\r\nConnection: close\r\n\r\n";
            await output.WriteAsync(Encoding.ASCII.GetBytes(headers), ct);
            const int block = 256 * 1024;
            for (int offset = from; offset <= to; offset += block)
            {
                if (offset > from) await Task.Delay(8, ct);
                await output.WriteAsync(_bytes.AsMemory(offset, Math.Min(block, to - offset + 1)), ct);
            }
            _trace.Record("done range", from);
        }
        catch (Exception e) when (e is IOException or SocketException or OperationCanceledException or ObjectDisposedException)
        {
            if (from > 0 && !stop.IsCancellationRequested)
            {
                Interlocked.Increment(ref Cancelled);
                _trace.Record("abort range", from);
            }
        }
        finally
        {
            timeout.Cancel();
            await watcher;
        }
    }
}
