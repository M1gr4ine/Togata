using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text.Json;
using Togata.Playback;
using Togata.Streaming;

var samples = Path.GetFullPath("artifacts/seek/samples");
var label = args[0];
var rounds = int.Parse(args[1]);
if (!label.All(c => char.IsAsciiLetterOrDigit(c) || c == '-') || rounds is < 1 or > 40)
    throw new ArgumentException("Use a result name and a repetition count from 1 to 40.");
var rows = new List<SampleRow>();
var trace = new TraceLog { StallOld = args.Contains("--stall") };
var errors = new ConcurrentQueue<string>();
using var process = Process.GetCurrentProcess();
await using var player = new MpvPlayer(0, headless: true, headlessGpu: !args.Contains("--cpu"));
player.SetMuted(true);
player.Error += s => { errors.Enqueue(s); Console.WriteLine(s); };
player.Ended += () => errors.Enqueue("Unexpected EOF");
var limit = TimeSpan.FromSeconds(15);
var random = new Random(1729);

async Task RandomSeeks(string key)
{
    var targets = Enumerable.Range(0, 8).Select(_ => .25 + random.NextDouble() * (player.State.Duration - 2)).ToArray();
    foreach (double target in targets)
        await Measure(key + "-random-paused", target, tolerance: 1000d / 24 + 1);
    player.Play();
    await Task.Delay(150);
    foreach (double target in targets)
    {
        // Non-frame-aligned targets can require the next frame, and time-pos
        // may advance one more frame before the playing callback is sampled.
        await Measure(key + "-random", target, paused: false, tolerance: 2000d / 24 + 1);
        await Task.Delay(150);
    }
    player.Pause();
    using var deadline = new CancellationTokenSource(limit);
    while (!player.State.IsPaused) await Task.Delay(10, deadline.Token);
    var before = player.State.Position;
    await Task.Delay(200);
    if (Math.Abs(player.State.Position - before) > .1) throw new Exception("Unexpected motion after pause");
}

async Task Load(string path)
{
    var ready = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    void Started(PlaybackStart info) => ready.TrySetResult();
    player.PlaybackStarted += Started;
    try
    {
        player.Load(path, 0, paused: true);
        await ready.Task.WaitAsync(limit);
        if (!player.State.IsMuted || !player.State.IsPaused || player.State.Width < 1920)
            throw new InvalidOperationException("Playback mode or size");
    }
    finally { player.PlaybackStarted -= Started; }
}

async Task Stop()
{
    player.Stop();
    using var timeout = new CancellationTokenSource(limit);
    while (player.State.Source != "") await Task.Delay(5, timeout.Token);
}

async Task Measure(string key, double target, double[]? earlier = null, int delay = 0, bool paused = true,
    double tolerance = 75)
{
    foreach (var old in earlier ?? [])
    {
        trace.Record("superseded", old);
        player.Seek(old, exact: true);
        if (delay != 0) await Task.Delay(delay);
    }
    int stale = 0;
    var done = new TaskCompletionSource<SampleRow>(TaskCreationOptions.RunContinuationsAsynchronously);
    var cpu = process.TotalProcessorTime;
    long allocated = GC.GetTotalAllocatedBytes();
    int gen0 = GC.CollectionCount(0), gen1 = GC.CollectionCount(1), gen2 = GC.CollectionCount(2);
    long start = Stopwatch.GetTimestamp();
    void Finished(double engine)
    {
        double elapsed = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
        var state = player.State;
        trace.Record("restart", state.Position);
        double error = Math.Abs(state.Position - target) * 1000;
        if (error > tolerance && earlier is { Length: > 0 })
        {
            stale++;
            return;
        }
        done.TrySetResult(new SampleRow(key, target, state.Position, error, engine, elapsed, stale,
            state.IsPaused, state.VideoCodec, state.Width, state.Height, state.HardwareDecoder, state.PixelFormat,
            (process.TotalProcessorTime - cpu).TotalMilliseconds, GC.GetTotalAllocatedBytes() - allocated,
            GC.CollectionCount(0) - gen0, GC.CollectionCount(1) - gen1, GC.CollectionCount(2) - gen2));
    }
    trace.Record("seek", target);
    player.SeekCompleted += Finished;
    try
    {
        start = Stopwatch.GetTimestamp();
        player.Seek(target, exact: true);
        var row = await done.Task.WaitAsync(limit);
        rows.Add(row);
        if (row.ErrorMs > tolerance || row.Paused != paused || !errors.IsEmpty)
            throw new InvalidOperationException($"{row} {string.Join(", ", errors)}");
        Console.WriteLine($"{key} {target:F3} -> {row.Actual:F3} {row.EngineMs:F1} ms, stale={stale}");
    }
    finally { player.SeekCompleted -= Finished; }
}

static double Percentile(IEnumerable<double> source, double p)
{
    var a = source.Order().ToArray();
    return Math.Round(a[(int)Math.Ceiling(a.Length * p) - 1], 2);
}

try
{
    if (args.Contains("--public"))
    {
        const string charge = "https://video.blender.org/object-storage/web_videos/020223f7-9721-4288-afab-71594f8d2411-1608.mp4";
        using var cache = new ProgressiveCache([charge]);
        if (!await cache.PreheatAsync(charge)) throw new Exception("Charge warm-up");
        using var stream = cache.TryOpen(charge) ?? throw new Exception("Charge lease");
        await Load(stream.Url);
        await Measure("charge-120", 120.25);
        await Measure("charge-near", 120.375);
        await Stop();
        Console.WriteLine($"Charge approximate continuation bytes delivered {stream.UpstreamBytes}");
        if (stream.IsFaulted) throw new Exception("Charge fault");
        return;
    }
    if (!args.Contains("--network"))
    {
        foreach (var (key, path) in new[] {
            ("4k", Path.GetFullPath("artifacts/engine/2160p-hevc10.mp4")),
            ("long-gop", Path.Combine(samples, "long.mp4")) })
        {
            await Load(path);
            for (int i = 0; i < rounds; i++)
            {
                var target = i % 2 == 0 ? 6.625 : 2.75;
                await Measure(key + "-paused", target);
                await Measure(key + "-burst", i % 2 == 0 ? 1.375 : 6.125, [4.25, 1.875, 5.25], 18);
                player.Play();
                await Task.Delay(130);
                await Measure(key + "-playing", i % 2 == 0 ? 4.125 : 1.75, paused: false);
                player.Pause();
                using var limitPause = new CancellationTokenSource(limit);
                while (!player.State.IsPaused) await Task.Delay(5, limitPause.Token);
            }
            if (args.Contains("--random")) await RandomSeeks(key);
            await Stop();
        }
    }

    if (!args.Contains("--local"))
    {
        using var ranges = new Ranges(samples, trace);
        using var cache = new ProgressiveCache([ranges.Url], testLoopback: true);
        if (!await cache.PreheatAsync(ranges.Url)) throw new Exception("MP4 warm-up");
        for (int i = 0; i < rounds; i++)
        {
            using var lease = cache.TryOpen(ranges.Url) ?? throw new Exception("MP4 open");
            await Load(lease.Url);
            await Measure("mp4-jump", 25.375);
            await Measure("mp4-burst", 11.25, [31.375, 4.625, 22.375], 38);
            await Measure("mp4-warm", 11.125);
            if (args.Contains("--random")) await RandomSeeks("mp4");
            await Stop();
            if (lease.IsFaulted) throw new Exception("MP4 fault");
        }
        Console.WriteLine($"Range requests {ranges.Requests}, cancelled {ranges.Cancelled}");
        for (int i = 0; i < rounds; i++)
        {
            var origin = new Segments(samples, trace);
            using var http = new HttpClient(origin);
            using var buffer = new HlsBuffer(http);
            if (!await buffer.PreheatAsync(Segments.Url)) throw new Exception("HLS warm-up");
            using var lease = buffer.TryOpen(Segments.Url) ?? throw new Exception("HLS open");
            await Load(lease.Url);
            await Measure("hls-jump", 36.375);
            await Measure("hls-burst", 14.25, [44.625, 7.625, 31.375], 38);
            await Measure("hls-warm", 14.5);
            if (args.Contains("--random")) await RandomSeeks("hls");
            await Stop();
            if (lease.IsFaulted) throw new Exception("HLS fault");
            Console.WriteLine($"HLS requests {origin.Requests}, cancelled {origin.Cancelled}");
        }
    }
}
finally
{
    var summary = rows.GroupBy(r => r.Name).Select(g => new {
        key = g.Key, n = g.Count(), p50 = Percentile(g.Select(r => r.EngineMs), .50),
        p95 = Percentile(g.Select(r => r.EngineMs), .95), maxError = Math.Round(g.Max(r => r.ErrorMs), 3),
        endToEndP50 = Percentile(g.Select(r => r.ReleaseMs), .5),
        endToEndP95 = Percentile(g.Select(r => r.ReleaseMs), .95), stale = g.Sum(r => r.Stale),
        cpuMean = Math.Round(g.Average(r => r.CpuMs), 2), allocMean = Math.Round(g.Average(r => r.Bytes)),
        collections = new[] { g.Sum(r => r.Gen0), g.Sum(r => r.Gen1), g.Sum(r => r.Gen2) }
    }).ToArray();
    foreach (var row in summary) Console.WriteLine(row);
    File.WriteAllText($"artifacts/seek/{label}.json", JsonSerializer.Serialize(new {
        createdUtc = DateTime.UtcNow, player.Version, rounds, trace.StallOld, summary, rows, errors, trace = trace.Entries
    }, new JsonSerializerOptions { WriteIndented = true }));
}

internal record SampleRow(string Name, double Target, double Actual, double ErrorMs, double EngineMs,
    double ReleaseMs, int Stale, bool Paused, string Codec, int Width, int Height, string Hardware, string Format,
    double CpuMs, long Bytes, int Gen0, int Gen1, int Gen2);
