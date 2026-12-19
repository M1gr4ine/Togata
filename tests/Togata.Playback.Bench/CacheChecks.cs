using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Text.Json;
using Togata.Playback;

internal static class CacheChecks
{
    private static void Require(bool pass, string action)
    {
        if (!pass) throw new InvalidOperationException(action);
    }

    public static async Task LoopbackAsync(RangeOrigin origin, string root)
    {
        string source = origin.Base + "1080p-h264.mp4";
        using var cache = new ProgressiveCache([source], testLoopback: true);
        Require(!await cache.PreheatAsync(origin.Base + "2160p-hevc10.mp4"), "allow-list failure");
        Require(cache.TryOpen(source) == null, "cold open");
        using var cancelled = new CancellationTokenSource();
        cancelled.Cancel();
        Require(!await cache.PreheatAsync(source, cancelled.Token), "cancellation");
        int requests = origin.Requests;
        var first = cache.PreheatAsync(source);
        var second = cache.PreheatAsync(source);
        Require(await first && await second && origin.Requests == requests + 1, "preheat coalescing");
        using var lease = cache.TryOpen(source) ?? throw new InvalidOperationException("warm open");
        using var client = new HttpClient(new SocketsHttpHandler { UseProxy = false });
        byte[] bytes = File.ReadAllBytes(Path.Combine(root, "1080p-h264.mp4"));
        using var head = await client.SendAsync(new HttpRequestMessage(HttpMethod.Head, lease.Url));
        Require(head.StatusCode == HttpStatusCode.OK && head.Content.Headers.ContentLength == bytes.Length, "HEAD");
        using var wrong = await client.GetAsync(new Uri(new Uri(lease.Url), "/wrong.mp4"));
        Require(wrong.StatusCode == HttpStatusCode.NotFound, "wrong token");
        using var alias = new HttpRequestMessage(HttpMethod.Get, lease.Url);
        alias.Headers.Host = "unexpected.invalid";
        using var rejected = await client.SendAsync(alias);
        Require(rejected.StatusCode == HttpStatusCode.NotFound, "wrong Host");
        using var post = await client.PostAsync(lease.Url, null);
        Require(post.StatusCode == HttpStatusCode.NotFound, "POST");
        async Task<HttpResponseMessage> Get(long? from, long? to)
        {
            using var msg = new HttpRequestMessage(HttpMethod.Get, lease.Url);
            msg.Headers.Range = new RangeHeaderValue(from, to);
            return await client.SendAsync(msg);
        }
        using var bad = await Get(bytes.Length, null);
        Require(bad.StatusCode == HttpStatusCode.RequestedRangeNotSatisfiable, "416");
        int split = ProgressiveCache.PrefixSize;
        foreach (var (start, end) in new (int?, int?)[] { (0, 0), (split - 4096, split + 4095),
                     (split + 2345, split + 6789), (bytes.Length - 4096, null), (null, 61) })
        {
            using var result = await Get(start, end);
            var chunk = await result.Content.ReadAsByteArrayAsync();
            int from = start ?? bytes.Length - end!.Value;
            int to = start == null ? bytes.Length - 1 : end ?? bytes.Length - 1;
            Require(result.StatusCode == HttpStatusCode.PartialContent && result.Content.Headers.ContentRange?.From == from &&
                result.Content.Headers.ContentRange.To == to && chunk.AsSpan().SequenceEqual(bytes.AsSpan(from, to - from + 1)),
                "range " + start + ".." + end);
        }
        var full = await client.GetByteArrayAsync(lease.Url);
        Require(bytes.SequenceEqual(full), "wrong full stream");
        using (var mpv = new MpvPlayer(0, headless: true))
        {
            var ready = new TaskCompletionSource<PlaybackStart>(TaskCreationOptions.RunContinuationsAsynchronously);
            mpv.PlaybackStarted += start => ready.TrySetResult(start);
            mpv.Error += message => ready.TrySetException(new InvalidOperationException(message));
            mpv.SetMuted(true);
            mpv.Load(lease.Url);
            await ready.Task.WaitAsync(TimeSpan.FromSeconds(4));
            Require(mpv.State.Width == 1920, "loopback playback");
        }
        int faults = 0;
        lease.Faulted += () => Interlocked.Increment(ref faults);
        origin.Version++;
        using var mismatch = await Get(split + 1, split + 1024);
        Require(mismatch.StatusCode == HttpStatusCode.BadGateway && lease.IsFaulted && faults == 1 &&
                cache.TryOpen(source) == null, "changed ETag");
        Require(await cache.PreheatAsync(source), "retry after version change");
        cache.CancelPreheat();
        Require(cache.TryOpen(source) == null, "cancel stored prefix");
        var inFlight = cache.PreheatAsync(source);
        cache.CancelPreheat();
        await inFlight;
        Require(cache.TryOpen(source) == null, "stale completion after cancellation");
        Console.WriteLine("PASS cache ranges, identity, headers, 416, 502, token, cancellation and decoding");
        await CheckPartialAsync(origin, source, client, bytes);
    }

    private static async Task CheckPartialAsync(RangeOrigin origin, string source, HttpClient client, byte[] bytes)
    {
        string[] links = ["?a", "?b", "?c", "?d", "?weak", "?no-store", "?tail"];
        links = links.Select(s => source + s).ToArray();
        using var cache = new ProgressiveCache(links, testLoopback: true);
        Require(cache.TryOpenForPlayback(source) == null, "cold open escaped allow-list");
        using var hover = new CancellationTokenSource();
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(8));
        var token = timeout.Token;
        int requests = origin.Requests;
        int split = ProgressiveCache.BlockSize;
        var gate = origin.ResumePrefix = new(TaskCreationOptions.RunContinuationsAsynchronously);
        var warming = cache.PreheatAsync(links[0], hover.Token);
        async Task<ProgressiveStream> WaitForBlock(string link)
        {
            while (true)
            {
                if (cache.TryOpen(link) is { } available) return available;
                await Task.Delay(5, token);
            }
        }
        using var claimed = await WaitForBlock(links[0]);
        Require(!warming.IsCompleted, "early index");
        using var lease = cache.TryOpenForPlayback(links[0]) ?? throw new IOException("in-flight handoff");
        hover.Cancel();
        cache.CancelPreheat();
        using var request = new HttpRequestMessage(HttpMethod.Get, lease.Url);
        request.Headers.Range = new RangeHeaderValue(split - 128, split + 127);
        using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token);
        await using var input = await response.Content.ReadAsStreamAsync(token);
        byte[] actual = new byte[256];
        await input.ReadExactlyAsync(actual.AsMemory(0, 128), token);
        Require(!warming.IsCompleted && actual.AsSpan(0, 128).SequenceEqual(bytes.AsSpan(split - 128, 128)),
            "published bytes before full prefix");
        gate.SetResult(true);
        await input.ReadExactlyAsync(actual.AsMemory(128, 128), token);
        Require(await warming && origin.Requests == requests + 1 && cache.TryOpen(links[0]) == null &&
                actual.AsSpan().SequenceEqual(bytes.AsSpan(split - 128, 256)), "handoff cancellation or duplicate request");

        var drop = origin.ResumePrefix = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Require(cache.TryOpenForPlayback(links[1]) == null, "cold play should use direct URL");
        var interrupted = cache.PreheatAsync(links[1]);
        using var broken = await WaitForBlock(links[1]);
        int faults = 0;
        broken.Faulted += () => Interlocked.Increment(ref faults);
        using var incomplete = new HttpRequestMessage(HttpMethod.Get, broken.Url);
        incomplete.Headers.Range = new RangeHeaderValue(split - 8, split + 7);
        using var partial = await client.SendAsync(incomplete, HttpCompletionOption.ResponseHeadersRead, token);
        drop.SetResult(false);
        try
        {
            await partial.Content.ReadAsByteArrayAsync(token);
            throw new InvalidOperationException("sent bytes beyond truncated prefix");
        }
        catch (HttpRequestException) { }
        Require(!await interrupted && broken.IsFaulted && faults == 1 && cache.TryOpen(links[1]) == null, "interrupted prefix invalidation");
        var held = origin.ResumePrefix = new(TaskCreationOptions.RunContinuationsAsynchronously);
        foreach (string invalid in links.Skip(4))
        {
            Require(!await cache.PreheatAsync(invalid, token) && cache.TryOpenForPlayback(invalid) == null, "weak ETag, no-store or tail index");
        }
        held.SetResult(false);
        origin.ResumePrefix = null;
        foreach (string link in links.Take(3)) Require(await cache.PreheatAsync(link), "populate LRU");
        int warmCount = origin.Requests;
        Require(await cache.PreheatAsync(links[0]) && await cache.PreheatAsync(links[3]) &&
                origin.Requests == warmCount + 1, "unnecessary refetch");
        using var retained = cache.TryOpen(links[0]);
        Require(retained != null && cache.TryOpen(links[1]) == null, "LRU eviction");
        Console.WriteLine("PASS early block, handoff, no duplicate request, interruption, no-store, weak ETag and LRU");
    }

    public static async Task OnlineAsync(string[] args)
    {
        string root = Path.GetFullPath(args[0]);
        int repeat = Math.Clamp(int.Parse(args[1]), 1, 3);
        bool gpu = args.Contains("--gpu");
        var films = new[]
        {
            (Name: "Charge", Url: "https://video.blender.org/object-storage/web_videos/020223f7-9721-4288-afab-71594f8d2411-1608.mp4"),
            (Name: "Spring", Url: "https://video.blender.org/object-storage/web_videos/3d95fb3d-c866-42c8-9db1-fe82f48ccb95-804.mp4")
        };
        if (args.Contains("--pipeline"))
        {
            await PipelineChecks.RunAsync(root, repeat, gpu, films, args.Contains("--legacy"));
            return;
        }
        using var cache = new ProgressiveCache(films.Select(f => f.Url));
        await using var mpv = new MpvPlayer(0, headless: true, headlessGpu: gpu);
        var rows = new List<object>();
        foreach (var film in films)
        {
            for (int run = 1; run <= repeat; run++)
            {
                cache.CancelPreheat();
                foreach (bool warmed in new[] { false, true })
                {
                    double? preheatMs = null;
                    if (warmed)
                    {
                        var watch = Stopwatch.StartNew();
                        Require(await cache.PreheatAsync(film.Url), film.Name + " preheat failed");
                        preheatMs = watch.Elapsed.TotalMilliseconds;
                    }
                    using var stream = cache.TryOpen(film.Url);
                    Require(warmed == (stream != null), "cache state");
                    var start = new TaskCompletionSource<PlaybackStart>(TaskCreationOptions.RunContinuationsAsynchronously);
                    var seek = new TaskCompletionSource<double>(TaskCreationOptions.RunContinuationsAsynchronously);
                    void Failed(string reason)
                    {
                        start.TrySetException(new IOException(reason));
                        seek.TrySetException(new IOException(reason));
                    }
                    void Started(PlaybackStart info) => start.TrySetResult(info);
                    void Sought(double ms) => seek.TrySetResult(ms);
                    mpv.Error += Failed;
                    mpv.PlaybackStarted += Started;
                    mpv.SeekCompleted += Sought;
                    try
                    {
                        mpv.Load(stream?.Url ?? film.Url);
                        var info = await start.Task.WaitAsync(TimeSpan.FromSeconds(30));
                        Console.WriteLine($"{film.Name} #{run} warm={warmed} preheat {preheatMs:F0}, load {info.FileLoadedMs:F0}, restart {info.RestartMs:F0} ms");
                        var state = mpv.State;
                        Require(state.Width > 0 && state.Duration > 100, "metadata");
                        var playback = Stopwatch.StartNew();
                        do
                        {
                            await Task.Delay(50);
                            Require(playback.Elapsed.TotalSeconds < 20 && stream?.IsFaulted != true, "continuous playback");
                        }
                        while (mpv.State.Position < 6 || (stream != null && stream.UpstreamBytes < 65536));
                        double position = mpv.State.Position;
                        double elapsed = playback.Elapsed.TotalSeconds;
                        long? cached = stream?.CachedBytes, upstream = stream?.UpstreamBytes;
                        mpv.Seek(120, exact: true);
                        double seekMs = await seek.Task.WaitAsync(TimeSpan.FromSeconds(30));
                        double afterSeek = mpv.State.Position;
                        Require(Math.Abs(afterSeek - 120) < 0.5 && stream?.IsFaulted != true, "seek beyond prefix");
                        Console.WriteLine($"played {position:F1}s in {elapsed:F1}s, prefix={cached} tail={upstream}, seek={seekMs:F0}ms");
                        rows.Add(new
                        {
                            film.Name,
                            film.Url,
                            run,
                            warmed,
                            preheatMs,
                            info.FileLoadedMs,
                            info.RestartMs,
                            position,
                            elapsed,
                            cached,
                            upstream,
                            seekMs,
                            afterSeek,
                            state.Width,
                            state.Height,
                            state.VideoCodec,
                            state.HardwareDecoder
                        });
                        await File.WriteAllTextAsync(Path.Combine(root, gpu ? "online-gpu.json" : "online.json"),
                            JsonSerializer.Serialize(new { CreatedUtc = DateTime.UtcNow, mpv.Version, repeat, rows },
                                new JsonSerializerOptions { WriteIndented = true }));
                    }
                    finally
                    {
                        mpv.Error -= Failed;
                        mpv.PlaybackStarted -= Started;
                        mpv.SeekCompleted -= Sought;
                        mpv.Stop();
                        using var timeout = new CancellationTokenSource(5000);
                        while (mpv.State.Source != "") await Task.Delay(20, timeout.Token);
                    }
                }
            }
        }
        Console.WriteLine("PASS online MP4 decode, continuity, seek");
    }
}
