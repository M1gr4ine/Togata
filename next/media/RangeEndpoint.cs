using System.Buffers;
using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;

namespace Togata.Media;

internal sealed class RangeEndpoint : IAsyncDisposable
{
    private const int MaximumHandlers = 16;
    private readonly TcpListener listener = new(IPAddress.Loopback, 0);
    private readonly CancellationTokenSource stop = new();
    private readonly string path = "/" + Convert.ToHexString(RandomNumberGenerator.GetBytes(24)).ToLowerInvariant() + "/video";
    private readonly string host;
    private readonly Task server;
    private readonly long length;
    private readonly Func<long, Memory<byte>, CancellationToken, ValueTask<int>> read;
    private readonly object requestGate = new();
    private CancellationTokenSource? currentBody;
    private long readSequence, activeRead;
    public string Url { get; }

    public RangeEndpoint(long length, Func<long, Memory<byte>, CancellationToken, ValueTask<int>> read)
    {
        this.length = length;
        this.read = read;
        listener.Server.ExclusiveAddressUse = true;
        listener.Start(MaximumHandlers);
        host = $"127.0.0.1:{((IPEndPoint)listener.LocalEndpoint).Port}";
        Url = "http://" + host + path;
        server = Serve();
    }

    public long? CaptureRead()
    {
        lock (requestGate) return activeRead == 0 ? null : activeRead;
    }

    public bool InterruptRead(long ticket)
    {
        lock (requestGate)
        {
            if (ticket <= 0 || activeRead != ticket) return false;
            activeRead = 0;
            // A response with an interrupted body cannot resume on the same HTTP connection.
            currentBody!.Cancel();
            return true;
        }
    }

    private async Task Serve()
    {
        var handlers = new List<Task>();
        try
        {
            while (!stop.IsCancellationRequested)
            {
                var client = await listener.AcceptTcpClientAsync(stop.Token);
                handlers.RemoveAll(t => t.IsCompleted);
                if (handlers.Count == MaximumHandlers) client.Dispose();
                else handlers.Add(Respond(client));
            }
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
        finally
        {
            await Task.WhenAll(handlers);
        }
    }

    private async Task Respond(TcpClient client)
    {
        using (client)
        using (var deadline = CancellationTokenSource.CreateLinkedTokenSource(stop.Token))
        {
            try
            {
                deadline.CancelAfter(TimeSpan.FromSeconds(5));
                client.NoDelay = true;
                NetworkStream net = client.GetStream();
                string? headers = await ReadHeaders(net, deadline.Token);
                if (headers is null) return;
                string[] lines = headers.Split("\r\n");
                string[] request = lines[0].Split(' ');
                var hosts = lines.Skip(1).Where(h => h.StartsWith("Host:", StringComparison.OrdinalIgnoreCase)).ToArray();
                if (request.Length != 3 || request[0] is not ("GET" or "HEAD") || request[1] != path ||
                    hosts.Length != 1 || !hosts[0][5..].Trim().Equals(host, StringComparison.OrdinalIgnoreCase))
                {
                    await SendHeaders(net, "404 Not Found", "Content-Length: 0\r\n", deadline.Token);
                    return;
                }

                string[] ranges = lines.Skip(1).Where(h => h.StartsWith("Range:", StringComparison.OrdinalIgnoreCase)).ToArray();
                string? range = ranges.Length == 1 ? ranges[0][6..].Trim() : null;
                if (ranges.Length > 1 || !TryRange(range, length, out long first, out long last))
                {
                    await SendHeaders(net, "416 Range Not Satisfiable", $"Content-Range: bytes */{length}\r\nContent-Length: 0\r\n", deadline.Token);
                    return;
                }

                string content = $"Accept-Ranges: bytes\r\nContent-Type: application/octet-stream\r\nContent-Length: {last - first + 1}\r\n";
                if (range is not null) content += $"Content-Range: bytes {first}-{last}/{length}\r\n";
                await SendHeaders(net, range is null ? "200 OK" : "206 Partial Content", content, deadline.Token);
                if (request[0] == "HEAD") return;

                using var body = CancellationTokenSource.CreateLinkedTokenSource(stop.Token);
                lock (requestGate)
                {
                    currentBody?.Cancel();
                    currentBody = body;
                    activeRead = 0;
                }
                byte[] buffer = ArrayPool<byte>.Shared.Rent(256 << 10);
                try
                {
                    for (long offset = first; offset <= last;)
                    {
                        body.CancelAfter(TimeSpan.FromSeconds(85));
                        int count = await ReadBody(body, offset, buffer.AsMemory(0, (int)Math.Min(256 << 10, last - offset + 1)));
                        if (count == 0) throw new EndOfStreamException("BT 正片片段尚未完整读取。");
                        body.Token.ThrowIfCancellationRequested();
                        await net.WriteAsync(buffer.AsMemory(0, count), body.Token);
                        offset += count;
                    }
                }
                finally
                {
                    lock (requestGate) if (ReferenceEquals(currentBody, body)) currentBody = null;
                    ArrayPool<byte>.Shared.Return(buffer);
                }
            }
            catch (OperationCanceledException) { } // HTTP client disconnected, sought again, or stream closed.
            catch (ScanRejected e) { Console.Error.WriteLine(e.Message); }
            catch (IOException) { } // MPV may abandon any open-ended request when seeking.
            catch (Exception ex) { Console.Error.WriteLine($"BT 区间读取失败：{ex.GetType().Name}"); }
        }
    }

    private async ValueTask<int> ReadBody(CancellationTokenSource body, long offset, Memory<byte> buffer)
    {
        lock (requestGate)
        {
            body.Token.ThrowIfCancellationRequested();
            activeRead = ++readSequence;
        }
        try { return await read(offset, buffer, body.Token); }
        finally
        {
            lock (requestGate) if (ReferenceEquals(currentBody, body)) activeRead = 0;
        }
    }

    private static async Task<string?> ReadHeaders(NetworkStream net, CancellationToken token)
    {
        byte[] buffer = new byte[8192];
        int filled = 0;
        while (filled < buffer.Length)
        {
            int count = await net.ReadAsync(buffer.AsMemory(filled), token);
            if (count == 0) return null;
            int tail = buffer.AsSpan(Math.Max(0, filled - 3), count + Math.Min(filled, 3)).IndexOf("\r\n\r\n"u8);
            if (tail >= 0) return Encoding.ASCII.GetString(buffer, 0, Math.Max(0, filled - 3) + tail);
            filled += count;
        }
        return null;
    }

    private static ValueTask SendHeaders(NetworkStream net, string status, string extra, CancellationToken token) =>
        net.WriteAsync(Encoding.ASCII.GetBytes($"HTTP/1.1 {status}\r\nConnection: close\r\n{extra}\r\n"), token);

    internal static bool TryRange(string? input, long length, out long start, out long end)
    {
        start = 0;
        end = length - 1;
        if (length < 1) return false;
        if (input is null) return true;
        if (!input.StartsWith("bytes=", StringComparison.OrdinalIgnoreCase)) return false;
        ReadOnlySpan<char> range = input.AsSpan(6);
        int split = range.IndexOf('-');
        if (split < 0) return false;
        var before = range[..split];
        var after = range[(split + 1)..];
        if (before.IsEmpty)
        {
            if (!Parse(after, out long suffix) || suffix == 0) return false;
            start = Math.Max(0, length - suffix);
            return true;
        }
        if (!Parse(before, out start) || start >= length) return false;
        if (after.IsEmpty) return true;
        if (!Parse(after, out long last) || last < start) return false;
        end = Math.Min(last, length - 1);
        return true;
    }

    private static bool Parse(ReadOnlySpan<char> text, out long number) => long.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out number);

    public async ValueTask DisposeAsync()
    {
        stop.Cancel();
        try { await server; }
        finally
        {
            listener.Stop();
            stop.Dispose();
        }
    }
}
