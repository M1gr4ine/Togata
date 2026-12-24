using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Text.Json;
using Togata.Playback;

if (args.Length != 4) throw new ArgumentException("Control <fixture.exe> <samples> <rows.json> <rounds>");
string fixture = Path.GetFullPath(args[0]), clips = Path.GetFullPath(args[1]);
int rounds = int.Parse(args[3]);
if (rounds is < 1 or > 40) throw new ArgumentOutOfRangeException(nameof(rounds));

var rows = new List<object>();
var errors = new ConcurrentQueue<string>();
var trace = new TraceLog();
using var origin = new Ranges(clips, trace);
using var client = new HttpClient(new SocketsHttpHandler { UseProxy = false });
var timeout = TimeSpan.FromSeconds(15);
var header = new byte[4 * 1024 * 1024];
var continuation = new byte[16 * 1024 * 1024];
using (var input = File.OpenRead(Path.Combine(clips, "range.mp4")))
{
    input.ReadExactly(header);
    input.ReadExactly(continuation);
}

// This measures from click, not hover. The 4 MiB response must be byte-for-byte
// identical whether the hover was handed off or had to fall back to direct.
async Task ReadHead(int round, bool rust, int lead)
{
    int requests = origin.Requests;
    await using var relay = rust ? new Relay(fixture, origin.Url) : null;
    using var cache = rust ? null : new ProgressiveCache([origin.Url], testLoopback: true);
    using var hover = new CancellationTokenSource();
    if (relay != null) await relay.Receive(relay.Send("cancel")); // Start before hover.
    var warming = cache?.PreheatAsync(origin.Url, hover.Token);
    int warm = relay?.Send("warm") ?? 0;
    if (lead > 0) await Task.Delay(lead);
    long start = Stopwatch.GetTimestamp();
    using var lease = cache?.TryOpenForPlayback(origin.Url);
    string? address = lease?.Url;
    string? stream = null;
    if (relay != null)
    {
        var reply = await relay.Receive(relay.Send("open"), "not-applicable");
        if (reply.ValueKind == JsonValueKind.Object)
        {
            address = reply.GetProperty("url").GetString();
            stream = reply.GetProperty("stream").GetString();
        }
        await relay.Receive(relay.Send("cancel", request: warm));
    }
    hover.Cancel();
    using var request = new HttpRequestMessage(HttpMethod.Get, address ?? origin.Url);
    request.Headers.Range = new RangeHeaderValue(0, header.Length - 1);
    using var response = await client.SendAsync(request).WaitAsync(timeout);
    var bytes = await response.Content.ReadAsByteArrayAsync();
    double ms = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
    if (response.StatusCode != HttpStatusCode.PartialContent || !header.AsSpan().SequenceEqual(bytes))
        throw new InvalidDataException("Wrong MP4 prefix");
    rows.Add(new { round, rust, name = $"head-{lead}", hit = address != null, ms, requests = origin.Requests - requests });
    if (lead == 2300)
    {
        if (address == null) throw new InvalidOperationException("Missing relay for continuation");
        requests = origin.Requests;
        using var next = new HttpRequestMessage(HttpMethod.Get, address);
        next.Headers.Range = new RangeHeaderValue(header.Length, header.Length + continuation.Length - 1);
        start = Stopwatch.GetTimestamp();
        using var tail = await client.SendAsync(next).WaitAsync(timeout);
        var data = await tail.Content.ReadAsByteArrayAsync();
        ms = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
        if (tail.StatusCode != HttpStatusCode.PartialContent || !continuation.AsSpan().SequenceEqual(data))
            throw new InvalidDataException("Wrong MP4 continuation");
        rows.Add(new { round, rust, name = "read-16m", ms, requests = origin.Requests - requests });
    }
    if (relay != null)
    {
        await relay.Receive(warm, "cancelled");
        if (stream != null) await relay.Receive(relay.Send("close", stream: stream));
    }
    if (warming != null) await warming.WaitAsync(timeout);
}

await using var player = new MpvPlayer(0, headless: true, headlessGpu: true);
player.SetMuted(true);
player.Error += errors.Enqueue;
player.Ended += () => errors.Enqueue("Unexpected EOF");

async Task Seek(int round, bool rust, string name, double target, params double[] earlier)
{
    int requests = origin.Requests;
    foreach (var prior in earlier)
    {
        player.Seek(prior, exact: true);
        await Task.Delay(38);
    }
    var complete = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    int stale = 0;
    long start = Stopwatch.GetTimestamp();
    void Finished(double engineMs)
    {
        double ms = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
        var state = player.State;
        double errorMs = Math.Abs(state.Position - target) * 1000;
        if (errorMs > 75 && earlier.Length > 0) { stale++; return; }
        if (errorMs > 75 || !state.IsPaused || state.HardwareDecoder != "d3d11va-copy" || !errors.IsEmpty)
        {
            complete.TrySetException(new InvalidDataException($"{name}: {errorMs}ms {string.Join(", ", errors)}"));
            return;
        }
        rows.Add(new { round, rust, name, target, actual = state.Position, errorMs, stale, ms, engineMs,
            requests = origin.Requests - requests, decoder = state.HardwareDecoder });
        complete.TrySetResult();
    }
    player.SeekCompleted += Finished;
    try
    {
        trace.Record("seek", target);
        start = Stopwatch.GetTimestamp();
        player.Seek(target, exact: true);
        await complete.Task.WaitAsync(timeout);
    }
    finally { player.SeekCompleted -= Finished; }
}

async Task Play(int round, bool rust)
{
    trace.Record(rust ? "rust" : "dotnet", round);
    await using var relay = rust ? new Relay(fixture, origin.Url) : null;
    using var cache = rust ? null : new ProgressiveCache([origin.Url], testLoopback: true);
    if (cache != null && !await cache.PreheatAsync(origin.Url)) throw new InvalidOperationException("MP4 warm failed");
    using var lease = cache?.TryOpen(origin.Url);
    string? address = lease?.Url;
    string? stream = null;
    if (relay != null)
    {
        await relay.Receive(relay.Send("warm"));
        var reply = await relay.Receive(relay.Send("open"));
        address = reply.GetProperty("url").GetString();
        stream = reply.GetProperty("stream").GetString();
    }
    var ready = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    void Started(PlaybackStart _) => ready.TrySetResult();
    player.PlaybackStarted += Started;
    try
    {
        player.Load(address ?? throw new InvalidDataException("No MP4 relay"), 0, paused: true);
        await ready.Task.WaitAsync(timeout);
        if (!player.State.IsMuted || !player.State.IsPaused || player.State.Width != 3840)
            throw new InvalidOperationException("Playback mode or size");
    }
    finally { player.PlaybackStarted -= Started; }
    await Seek(round, rust, "jump", 25.375);
    await Seek(round, rust, "burst", 11.25, 31.375, 4.625, 22.375);
    await Seek(round, rust, "near", 11.125);
    player.Stop();
    using var deadline = new CancellationTokenSource(timeout);
    while (player.State.Source != "") await Task.Delay(5, deadline.Token);
    if (lease?.IsFaulted == true) throw new InvalidOperationException("Baseline MP4 fault");
    if (relay != null) await relay.Receive(relay.Send("close", stream: stream));
    trace.Record("stop", round);
}

for (int round = 0; round <= rounds; round++)
{
    foreach (var rust in new[] { round % 2 == 0, round % 2 != 0 })
    {
        await Play(round, rust);
        foreach (var lead in new[] { 0, 200, 600, 2300 }) await ReadHead(round, rust, lead);
    }
    Console.WriteLine($"Same player and origin: pair {round}/{rounds} (0 = warmup)");
}
if (!errors.IsEmpty) throw new InvalidOperationException(string.Join(", ", errors));
File.WriteAllText(args[2], JsonSerializer.Serialize(new { rows, rounds, player.Version, trace = trace.Entries },
    new JsonSerializerOptions { WriteIndented = true }));
