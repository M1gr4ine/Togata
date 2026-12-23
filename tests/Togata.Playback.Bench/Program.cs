using System.Collections.Concurrent;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.Json;
using System.Threading.Channels;
using Togata.Playback;

try
{
    if (args is ["--catalog-probe", var preset]) await CatalogCacheChecks.ProbeAsync(preset);
    else if (args is ["--catalog-cache", var root]) await CatalogCacheChecks.RunAsync(root);
    else if (args.Contains("--pause-intent")) await CheckPauseAsync(Path.GetFullPath(args[0]));
    else if (args.Contains("--burst")) await BurstChecks.RunAsync(Path.GetFullPath(args[0]), int.Parse(args[1]));
    else if (args.Contains("--fallback")) await CheckFallbackAsync(Path.GetFullPath(args[0]));
    else if (args.Contains("--online")) await CacheChecks.OnlineAsync(args);
    else await Run(args);
}
catch (Exception error)
{
    Console.Error.WriteLine(error);
    Environment.ExitCode = 1;
}

static async Task CheckPauseAsync(string root)
{
    using var timeout=new CancellationTokenSource(20000);
    await using var player=new MpvPlayer(0,headless:true,headlessGpu:true);
    var starts=Channel.CreateUnbounded<PlaybackStart>();
    player.PlaybackStarted+=t=>starts.Writer.TryWrite(t);
    player.SetMuted(true);
    foreach(var file in new[]{"1080p-h264.mp4","2160p-hevc10.mp4"})
    {
        string path=Path.Combine(root,file);
        player.Load(path,1.8,true);
        var restart=await starts.Reader.ReadAsync(timeout.Token);
        var before=player.State;
        await Task.Delay(400,timeout.Token);
        var after=player.State;
        if(!before.IsPaused || !after.IsPaused || after.IsPlaying || Math.Abs(before.Position-after.Position)>0.1 ||
            Math.Abs(after.Position-1.8)>.20 || after.Source!=path) throw new Exception($"Unexpected paused seek {before.Position} -> {after.Position} pause={after.IsPaused}");
        player.Play();
        while(!player.State.IsPlaying || player.State.Position<after.Position+0.25) await Task.Delay(20,timeout.Token);
        Console.WriteLine($"paused on load {file}: {after.Position:F2}s restart={restart.RestartMs:F1}ms resumed={player.State.Position:F2}s");
        player.Pause();
        while(!player.State.IsPaused) await Task.Delay(10,timeout.Token);
    }
}

static async Task CheckFallbackAsync(string root)
{
    await using var player = new MpvPlayer(0, headless: true, headlessGpu: true);
    var starts = Channel.CreateUnbounded<PlaybackStart>();
    var failures = new ConcurrentQueue<string>();
    player.PlaybackStarted += start => starts.Writer.TryWrite(start);
    player.Error += failures.Enqueue;
    var results = new List<object>();
    foreach (var name in new[] { "1080p-h264.mp4", "fallback-444p10.mp4", "2160p-hevc10.mp4" })
    {
        using var timeout = new CancellationTokenSource(8000);
        player.Load(Path.Combine(root, name));
        var timing = await starts.Reader.ReadAsync(timeout.Token);
        var state = player.State;
        if (!state.IsPlaying || state.Width == 0) throw new InvalidOperationException(name);
        results.Add(new { name, state.VideoCodec, state.Width, state.Height, state.PixelFormat,
            state.HardwareDecoder, timing.RestartMs });
        Console.WriteLine($"{name} {state.PixelFormat} hwdec={state.HardwareDecoder}");
        if (name.StartsWith("fallback"))
        {
            player.Pause();
            while (!player.State.IsPaused) await Task.Delay(10, timeout.Token);
            var path = Path.Combine(root, $"screenshot-{Guid.NewGuid():N}.png");
            player.Screenshot(path);
            while (!File.Exists(path) || new FileInfo(path).Length < 24)
            {
                if (failures.TryPeek(out var error)) throw new InvalidOperationException(error);
                await Task.Delay(10, timeout.Token);
            }
            byte[] bytes;
            while (true)
            {
                try { bytes = await File.ReadAllBytesAsync(path, timeout.Token); }
                catch (IOException) { await Task.Delay(10, timeout.Token); continue; }
                if (bytes.Length >= 24 && bytes.AsSpan(bytes.Length - 8, 4).SequenceEqual("IEND"u8)) break;
                await Task.Delay(10, timeout.Token);
            }
            if (!bytes.AsSpan(0, 8).SequenceEqual(new byte[] { 137, 80, 78, 71, 13, 10, 26, 10 }) ||
                System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(bytes.AsSpan(16)) != state.Width ||
                System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(bytes.AsSpan(20)) != state.Height)
                throw new InvalidDataException("Unexpected screenshot dimensions");
            results.Add(new { Screenshot = Path.GetFileName(path), Size = bytes.Length });
        }
    }
    if (failures.TryPeek(out var failure)) throw new InvalidOperationException(failure);
    await File.WriteAllTextAsync(Path.Combine(root, "fallback.json"),
        JsonSerializer.Serialize(results, new JsonSerializerOptions { WriteIndented = true }));
}

static async Task Run(string[] args)
{
    var root = Path.GetFullPath(args.ElementAtOrDefault(0) ?? "artifacts/engine");
    int repeat = int.Parse(args.ElementAtOrDefault(1) ?? "5");
    if (repeat is < 1 or > 50) throw new ArgumentOutOfRangeException(nameof(repeat));
    await using var origin = new RangeOrigin(root);
    long create = Stopwatch.GetTimestamp();
    bool gpu = args.Contains("--gpu");
    await using var player = new MpvPlayer(0, headless: true, headlessGpu: gpu);
    double initMs = Stopwatch.GetElapsedTime(create).TotalMilliseconds;
    Console.WriteLine($"{player.Version} init={initMs:F1} ms");
    var starts = Channel.CreateUnbounded<PlaybackStart>();
    var seeks = Channel.CreateUnbounded<double>();
    var errors = new ConcurrentQueue<string>();
    int ended = 0;
    player.PlaybackStarted += start => starts.Writer.TryWrite(start);
    player.SeekCompleted += elapsed => seeks.Writer.TryWrite(elapsed);
    player.Error += message => { Console.WriteLine(message); errors.Enqueue(message); };
    player.Ended += () => Interlocked.Increment(ref ended);

    static void Require(bool condition, string what)
    {
        if (!condition) throw new InvalidOperationException(what);
    }

    async Task Until(Func<bool> done, string action, int timeoutSeconds = 6, bool allowErrors = false)
    {
        var clock = Stopwatch.StartNew();
        while (!done())
        {
            if (!allowErrors && errors.TryPeek(out var error)) throw new InvalidOperationException(action + " " + error);
            if (clock.Elapsed.TotalSeconds > timeoutSeconds)
                throw new TimeoutException(action + " " + JsonSerializer.Serialize(player.State));
            await Task.Delay(10);
        }
    }

    async Task<PlaybackStart> Open(string source, double start = 0, int timeoutSeconds = 12)
    {
        player.Load(source, start);
        await Until(() => starts.Reader.TryPeek(out _), "open " + source, timeoutSeconds);
        var first = await starts.Reader.ReadAsync();
        Require(first.Source == source && first.RestartMs >= first.FileLoadedMs, "incorrect source or event order");
        return first;
    }

    async Task<double> Seek(double target)
    {
        player.Seek(target, exact: true);
        await Until(() => seeks.Reader.TryPeek(out _), "seek");
        var elapsed = await seeks.Reader.ReadAsync();
        await Until(() => Math.Abs(player.State.Position - target) < 0.4, "seek position");
        Require(!starts.Reader.TryPeek(out _), "seek emitted a duplicate PlaybackStarted");
        return elapsed;
    }

    var rows = new List<Measurement>();
    foreach (string sourceName in new[] { "1080p-h264.mp4", "2160p-hevc10.mp4", "stream.m3u8" })
    {
        foreach (string mode in sourceName.EndsWith("m3u8") ? new[] { "HLS" } : new[] { "local", "Range" })
        {
            string source = mode == "local" ? Path.Combine(root, sourceName) : origin.Base + sourceName;
            for (int i = 1; i <= repeat; i++)
            {
                var first = await Open(source);
                var state = player.State;
                int width = sourceName.Contains("hevc") ? 3840 : 1920;
                Require(state.IsPlaying && state.Width == width && state.Height == width * 9 / 16 &&
                        state.Duration > 7 && state.AudioCodec == "aac" && state.Fps > 23,
                    "Unexpected metadata " + JsonSerializer.Serialize(state));
                if (width == 3840)
                    Require(state.PixelFormat.Contains("10") && state.ColorPrimaries.Contains("2020") &&
                            state.ColorTransfer == "pq" && state.VideoCodec == "hevc",
                            "Missing 10-bit metadata " + JsonSerializer.Serialize(state));
                var seekMs = await Seek(4.25);
                Console.WriteLine($"{mode,-5} {sourceName} #{i} {first.FileLoadedMs:F1} + {first.RestartMs - first.FileLoadedMs:F1} = {first.RestartMs:F1} ms, seek {seekMs:F1} ms");
                rows.Add(new Measurement(mode, sourceName, i, first.FileLoadedMs, first.RestartMs, seekMs,
                    state.VideoCodec, state.PixelFormat, state.ColorPrimaries, state.ColorTransfer, state.Width, state.Height, state.HardwareDecoder));
            }
        }
    }

    Require(origin.Ranges > 0 && origin.Segments > 0, "No HTTP 206 or HLS segment requests");
    Require(ended == 0, "Unexpected end event on replace");
    var local = Path.Combine(root, "1080p-h264.mp4");
    await Open(local, 2);
    await Until(() => Math.Abs(player.State.Position - 2) < 0.4, "resume");
    player.Pause();
    player.SetVolume(37);
    player.SetMuted(true);
    player.SetSpeed(1.5);
    await Until(() => player.State is { Volume: 37, IsMuted: true, Speed: 1.5, IsPaused: true }, "controls");
    player.SelectAudio(2);
    await Until(() => player.State.Tracks.Any(t => t.Type == "audio" && t.Id == 2 && t.IsSelected), "audio");
    player.AddSubtitle(Path.Combine(root, "track.srt"));
    await Until(() => player.State.Tracks.Any(t => t.Type == "sub" && t.IsExternal && t.IsSelected), "subtitles");
    player.SelectSubtitle(0);
    await Until(() => !player.State.Tracks.Any(t => t.Type == "sub" && t.IsSelected), "subtitle off");
    player.AddWebVtt("WEBVTT\n\n00:00:00.000 --> 00:00:06.900\n测试字幕\n\n"u8.ToArray());
    await Until(() => player.State.Tracks.Any(t => t.Type == "sub" && t.IsSelected && t.Title.Contains("随片字幕")), "in-memory WebVTT");
    Require(player.State.Tracks.All(t => !t.Title.Contains("WEBVTT")), "private cue text");
    try { player.AddWebVtt("<html>"u8.ToArray()); throw new Exception("invalid WebVTT accepted"); }
    catch (InvalidDataException) { }
    player.TogglePause();
    await Until(() => player.State.IsPlaying, "toggle");
    player.SetSpeed(1);
    player.SetMuted(false);
    player.Play();
    await Seek(7.5);
    await Until(() => Volatile.Read(ref ended) == 1, "EOF");
    Require(!player.State.IsPlaying, "EOF state");

    foreach (string unsafeInput in new[] { "edl://abc", "file:///C:/abc", "ftp://abc", @"\\host\file", @"\\.\pipe\abc" })
    {
        try { player.Load(unsafeInput); throw new InvalidOperationException("Accepted " + unsafeInput); }
        catch (ArgumentException) { }
    }

    var failures = new List<object>();
    foreach (string bad in new[] { Path.Combine(root, "absent.mp4"), origin.Base + "missing.mp4",
                              origin.Base + "playlist.m3u", origin.Base + "fake.m3u8" })
    {
        var clock = Stopwatch.StartNew();
        player.Load(bad);
        await Until(() => !errors.IsEmpty, "error " + bad, allowErrors: true);
        double errorMs = clock.Elapsed.TotalMilliseconds;
        Require(errors.TryDequeue(out string? error) && !player.State.IsLoading, "error state");
        var recovered = await Open(local);
        failures.Add(new { Name = Path.GetFileName(bad), error, errorMs, recoveryMs = recovered.RestartMs });
    }
    Require(origin.Unexpected == 0, "Playlist expanded");
    for (int i = 0; i < 25; i++) player.Load(origin.Base + "2160p-hevc10.mp4");
    await Open(local);
    Require(ended == 1, "Replacement emitted EOF");
    player.Stop();
    await Until(() => player.State.Source == "", "stop");

    var external = new List<object>();
    if (args.Length > 2 && args[2] != "--gpu")
    {
        for (int i = 1; i <= Math.Min(3, repeat); i++)
        {
            var first = await Open(args[2], timeoutSeconds: 35);
            var state = player.State;
            Console.WriteLine($"External #{i} {state.Width}x{state.Height} {state.VideoCodec} load {first.FileLoadedMs:F1} restart {first.RestartMs:F1} ms");
            external.Add(new
            {
                Host = new Uri(args[2]).Host,
                Run = i,
                state.Width,
                state.Height,
                state.VideoCodec,
                state.HardwareDecoder,
                first.FileLoadedMs,
                first.RestartMs
            });
            player.Stop();
            await Until(() => player.State.Source == "", "stop external");
        }
    }
    await player.DisposeAsync();
    Require(errors.IsEmpty, "Unexpected errors");
    await CacheChecks.LoopbackAsync(origin, root);
    var summary = rows.GroupBy(r => (r.Mode, r.Name)).Select(g => new
    {
        g.Key.Mode,
        g.Key.Name,
        FirstRestartMs = g.First().RestartMs,
        FileLoadedMedianMs = Median(g.Select(r => r.FileLoadedMs)),
        RestartMedianMs = Median(g.Select(r => r.RestartMs)),
        RestartMaxMs = g.Max(r => r.RestartMs),
        SeekMedianMs = Median(g.Select(r => r.SeekMs))
    }).ToList();
    var report = new
    {
        CreatedUtc = DateTime.UtcNow,
        player.Version,
        initMs,
        RuntimeInformation.OSDescription,
        RuntimeInformation.FrameworkDescription,
        Environment.ProcessorCount,
        DllSha256 = Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "libmpv-2.dll")))),
        Mode = $"vo=null ao=null hwdec={(gpu ? "d3d11va-copy" : "no")}, timings from commands to libmpv events, 8 s samples, loopback RAM",
        repeat,
        origin.Requests,
        origin.Ranges,
        origin.Segments,
        origin.Unexpected,
        summary,
        rows,
        failures,
        external,
        Passed = new[] { "metadata", "exact seek", "resume", "double audio", "external subtitles", "controls",
        "EOF", "invalid input", "404 recovery", "playlist rejection", "rapid replacement", "stop", "dispose",
        "cache ranges", "version mismatch", "host/path/method restrictions", "preheat cancellation" }
    };
    Console.WriteLine("Decoders: " + string.Join(", ", rows.Select(x => x.HardwareDecoder).Distinct()));
    await File.WriteAllTextAsync(Path.Combine(root, gpu ? "results-gpu.json" : "results.json"),
        JsonSerializer.Serialize(report, new JsonSerializerOptions { WriteIndented = true }));
    Console.WriteLine("PASS " + JsonSerializer.Serialize(summary));
}

static double Median(IEnumerable<double> values)
{
    var ordered = values.Order().ToArray();
    return (ordered[(ordered.Length - 1) / 2] + ordered[ordered.Length / 2]) / 2;
}

internal sealed record Measurement(string Mode, string Name, int Run, double FileLoadedMs, double RestartMs, double SeekMs,
    string Codec, string PixelFormat, string ColorPrimaries, string ColorTransfer, int Width, int Height, string HardwareDecoder);
