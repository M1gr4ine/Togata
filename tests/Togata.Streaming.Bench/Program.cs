using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using Togata.Streaming;

const string source = "https://films.example/movie.m3u8";
const int startupMs = 70, clickMs = 55;
int runs = args.Length == 0 ? 5 : Math.Clamp(int.Parse(args[0]), 1, 20);
using var local = new HttpClient(new SocketsHttpHandler { UseProxy = false, AllowAutoRedirect = false })
    { Timeout = TimeSpan.FromSeconds(5) };
Console.WriteLine($"Offline relay, simulated {Model.RequestMs} ms/request + {Model.MiBPerSecond} MiB/s shared, " +
    $"player init {startupMs} ms, click after {clickMs} ms. Warm-up + {runs} measured passes.");
Console.WriteLine("Times include HTTP through loopback. TS packets are synthetic. No decoder or screen timing.");
foreach (int kib in new[] { 768, 8192 })
{
    byte[] data = Model.Packets(kib * 1024);
    foreach (string test in new[] { "checked", "preheat", "takeover", "seek-range" })
    {
        var samples = new List<(double First, double Both, int A, int B)>();
        for (int n = 0; n <= runs; n++)
        {
            var model = new Model(data);
            using var origin = new HttpClient(model);
            using var cache = new HlsBuffer(origin);
            await cache.CheckAsync(source);
            int index = test == "seek-range" ? 4 : 0;
            var clock = Stopwatch.StartNew();
            Task<bool>? warming = null;
            if (test == "preheat" && !await cache.PreheatAsync(source))
                throw new InvalidOperationException("Preheat failed");
            if (test == "takeover")
            {
                warming = cache.PreheatAsync(source);
                await model.FirstStarted.Task.WaitAsync(TimeSpan.FromSeconds(2));
                await Task.Delay(clickMs);
            }
            if (test != "preheat") clock.Restart();
            using var stream = cache.TryOpen(source) ?? throw new Exception("Cache miss");
            if (warming != null) cache.CancelPreheat();
            if (test is "takeover" or "checked") await Task.Delay(startupMs);
            var root = new Uri(stream.Url);
            await local.GetStringAsync(root);
            var a = new Uri(root, $"{index}.ts");
            var b = new Uri(root, $"{index+1}.ts");
            if (test == "seek-range")
            {
                await local.GetByteArrayAsync(a);
                await model.NextStarted.Task.WaitAsync(TimeSpan.FromSeconds(2));
                await Task.Delay(startupMs);
                clock.Restart();
                // Read more of the same segment; its successor should keep downloading.
                using var range = new HttpRequestMessage(HttpMethod.Get, a);
                range.Headers.Range = new(4096, 8191);
                using var reply = await local.SendAsync(range);
                if (reply.StatusCode != HttpStatusCode.PartialContent ||
                    !(await reply.Content.ReadAsByteArrayAsync()).AsSpan().SequenceEqual(data.AsSpan(4096, 4096)))
                    throw new Exception("Bad range");
            }
            else if (!(await local.GetByteArrayAsync(a)).AsSpan().SequenceEqual(data)) throw new Exception("Bad first segment");
            double first = clock.Elapsed.TotalMilliseconds;
            var bytes = await local.GetByteArrayAsync(b);
            double both = clock.Elapsed.TotalMilliseconds;
            if (!bytes.AsSpan().SequenceEqual(data) || stream.IsFaulted) throw new Exception("Bad successor");
            if (warming != null) await warming;
            if (n > 0) samples.Add((first, both, model.Hits[index], model.Hits[index+1]));
        }
        var aCounts = samples.Select(s => s.A).Distinct().Order();
        var bCounts = samples.Select(s => s.B).Distinct().Order();
        Console.WriteLine($"{kib,4} KiB {test,-10} median first={samples.OrderBy(s => s.First).ElementAt(runs/2).First,6:F1} ms " +
            $"both={samples.OrderBy(s => s.Both).ElementAt(runs/2).Both,6:F1} ms " +
            $"origin requests={string.Join('/',aCounts)}+{string.Join('/',bCounts)} " +
            $"raw first/both={string.Join(' ', samples.Select(s => $"{s.First:F1}/{s.Both:F1}"))}");
    }
}

// Independent request latency, shared bandwidth for complete bodies. Only the
// checked prefix is returned immediately. No packets leave the test process
// except HTTP over loopback to the actual HlsStream listener.
sealed class Model(byte[] data) : HttpMessageHandler
{
    public const int RequestMs = 100, MiBPerSecond = 32;
    private readonly SemaphoreSlim _link = new(1, 1);
    public readonly ConcurrentDictionary<int,int> Hits = [];
    public readonly TaskCompletionSource FirstStarted = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public readonly TaskCompletionSource NextStarted = new(TaskCreationOptions.RunContinuationsAsynchronously);

    public static byte[] Packets(int capacity)
    {
        var result = new byte[capacity / 188 * 188];
        for (int i = 0; i < result.Length; i += 188)
        {
            result[i] = 0x47;
            result[i+1] = 0x41;
            result[i+3] = (byte)(0x10 | (i/188 & 15));
            result[i+6] = 1;
            result[i+7] = 0xe0;
        }
        return result;
    }

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
    {
        if (request.RequestUri!.AbsolutePath == "/movie.m3u8")
            return new(HttpStatusCode.OK) { Content = new StringContent("#EXTM3U\n#EXT-X-TARGETDURATION:6\n" +
                string.Concat(Enumerable.Range(0, 6).Select(i => $"#EXTINF:6,\n{i}.ts\n")) + "#EXT-X-ENDLIST\n") };
        int index = int.Parse(Path.GetFileNameWithoutExtension(request.RequestUri.AbsolutePath));
        var range = request.Headers.Range?.Ranges.Single();
        int start = (int)(range?.From ?? 0);
        int end = (int)(range?.To ?? data.Length-1);
        bool probe = start == 0 && range != null;
        if (!probe)
        {
            Hits.AddOrUpdate(index, 1, (_,v) => v+1);
            if (index == 0) FirstStarted.TrySetResult();
            if (index == 5) NextStarted.TrySetResult();
            await Task.Delay(RequestMs, token);
        }
        var msg = new HttpResponseMessage(range == null ? HttpStatusCode.OK : HttpStatusCode.PartialContent);
        msg.Headers.ETag = new EntityTagHeaderValue("\"v1\"");
        msg.Content = probe ? new ByteArrayContent(data, start, end-start+1)
            : new StreamContent(new Link(data, start, end-start+1, _link));
        msg.Content.Headers.ContentLength = end-start+1;
        if (range != null) msg.Content.Headers.ContentRange = new ContentRangeHeaderValue(start, end, data.Length);
        return msg;
    }

    private sealed class Link(byte[] bytes, int start, int length, SemaphoreSlim link) : MemoryStream(bytes, start, length, false)
    {
        public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken token = default)
        {
            int available = (int)Math.Min(buffer.Length, Length-Position);
            if (available == 0) return 0;
            await link.WaitAsync(token);
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(available / (MiBPerSecond * 1024d * 1024)), token);
                return await base.ReadAsync(buffer, token);
            }
            finally { link.Release(); }
        }
    }
}
