using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Text.Json;
using Togata.Playback;

internal static class CatalogCacheChecks
{
    private static void Check(bool ok, string name)
    {
        if (!ok) throw new InvalidOperationException(name);
        Console.WriteLine("PASS " + name);
    }

    public static async Task RunAsync(string root)
    {
        CheckOrigins();
        var data = await MakeWebMAsync();
        Check(ProgressiveCache.IsWebM(data.AsSpan(0, ProgressiveCache.BlockSize), data.Length)
            && !ProgressiveCache.IsWebM(data, data.Length + 1)
            && !ProgressiveCache.IsWebM(data.AsSpan(0, 36), data.Length), "WebM DocType, tracks and finite Segment");
        var bad = data[..ProgressiveCache.BlockSize];
        bad[bad.AsSpan().IndexOf("webm"u8)] = (byte)'x';
        Check(!ProgressiveCache.IsWebM(bad, data.Length) && !ProgressiveCache.IsWebM("not media"u8, 42),
            "reject Matroska lookalikes and non-EBML responses");
        await using var origin = new RangeOrigin(root, data);
        await CacheChecks.LoopbackAsync(origin, root);
        string url = origin.Base + "catalog.webm";
        using var cache = new ProgressiveCache([url, url + "?seek", url + "?wrong-mime", url + "?no-body"], testLoopback: true);
        using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false });
        using var guard = new CancellationTokenSource(TimeSpan.FromSeconds(22));
        var token = guard.Token;
        Check(!await cache.PreheatAsync(url + "?wrong-mime", token), "wrong MIME cannot seed a WebM prefix");
        Check(cache.TryOpenForPlayback(url) == null, "old cold-open contract stays direct");
        using var lease = cache.TryOpenForPlayback(url, allowColdStart: true) ?? throw new IOException("no cold relay");
        using var head = await http.SendAsync(new HttpRequestMessage(HttpMethod.Head, lease.Url), token);
        Check(lease.Url.EndsWith(".webm") && head.Content.Headers.ContentType?.MediaType == "video/webm" &&
            head.Content.Headers.ContentLength == data.Length, "cold WebM relay publishes the verified length, MIME and suffix");
        int boundary = ProgressiveCache.PrefixSize;
        using (var req = new HttpRequestMessage(HttpMethod.Get, lease.Url))
        {
            req.Headers.Range = new RangeHeaderValue(boundary - 23, boundary + 22);
            using var response = await http.SendAsync(req, token);
            Check(response.StatusCode == HttpStatusCode.PartialContent &&
                (await response.Content.ReadAsByteArrayAsync(token)).SequenceEqual(data[(boundary - 23)..(boundary + 23)]),
                "WebM range continues exactly across the frozen prefix");
        }
        await PlaybackAsync(lease, 7.25, 1280, token);
        Check(!lease.IsFaulted, "headless WebM decoding and precise seek");
        await SeekCancellationAsync(cache, http, origin, data, token);

        var waiting = cache.PreheatAsync(url + "?no-body", token);
        await origin.PrefixHeaders.Task.WaitAsync(token);
        Check(cache.TryOpenForPlayback(url + "?no-body") == null && !await waiting.WaitAsync(token),
            "headers without playable data cannot delay direct playback");
        using var slow = cache.TryOpenForPlayback(url + "?no-body", true) ?? throw new IOException("no slow relay");
        int faults = 0;
        slow.Faulted += () => Interlocked.Increment(ref faults);
        using var failed = await http.GetAsync(slow.Url, token).WaitAsync(TimeSpan.FromSeconds(6));
        Check(failed.StatusCode == HttpStatusCode.BadGateway && faults == 1 && slow.IsFaulted &&
            !await slow.Entry.Complete.Task.WaitAsync(token) && cache.TryOpen(url + "?no-body") == null,
            "cold first-block timeout releases the stalled request and reports one recoverable fault");
    }

    private static void CheckOrigins()
    {
        const string wm = "https://upload.wikimedia.org/wikipedia/commons/1/17/Film.webm";
        const string nasa = "https://assets.science.nasa.gov/content/dam/science/cds/svs/a/film.mp4";
        string[] valid = [wm, nasa, nasa.Replace(".mp4", ".webm"), "https://svs.gsfc.nasa.gov/vis/a/film.mp4",
            "https://video.blender.org/object-storage/web_videos/movie.mp4"];
        string[] invalid = ["http://127.0.0.1/film.mp4", "https://archive.org/download/film.mp4",
            "https://other.example/movie.webm", "https://upload.wikimedia.org/another/film.webm",
            "https://user@assets.science.nasa.gov/content/dam/science/cds/svs/film.mp4",
            "https://svs.gsfc.nasa.gov:8080/vis/film.mp4", "https://svs.gsfc.nasa.gov/vis/%2e%2e/video.mp4",
            wm.Replace(".org/", ".org.example/"), wm.Replace("https:", "http:"), wm + "?q=1", wm + "#movie",
            wm.Replace(".webm", ".mp4"), nasa.Replace("svs/", "svs-copy/"), nasa.Replace(".mp4", ".mkv")];
        Check(valid.All(ProgressiveCache.SupportsCatalogUrl) && !invalid.Any(ProgressiveCache.SupportsCatalogUrl),
            "catalogue caching is limited to HTTPS origins, paths and formats");
        using var cache = new ProgressiveCache([]);
        Check(valid.All(x => cache.TryOpenForPlayback(x, true) == null),
            "even a supported URL must be registered explicitly");
        const string hex = "f6c296ad2671bff241a488b2bb9e6c03";
        static string? Read(string url, params string[] headers)
        {
            using var response = new HttpResponseMessage();
            response.Headers.TryAddWithoutValidation("ETag", headers);
            return ProgressiveCache.StrongTag(response, url)?.Tag;
        }
        Check(Read(wm, hex) == $"\"{hex}\"" && Read(nasa, hex) == null && Read(wm, "not-a-tag") == null
            && Read(wm, hex, hex) == null && Read(wm, "W/\"old\"") == null && Read(wm, "*") == null,
            "accept only a single strong tag or Commons' exact unquoted 32-hex form");
        using var dated=new HttpResponseMessage();
        var modified=new DateTimeOffset(2024,12,13,23,37,54,TimeSpan.Zero);
        dated.Content.Headers.LastModified=modified;
        Check(ProgressiveCache.Validator(dated,nasa)==null,"reject date validator without server date");
        dated.Headers.Date=modified.AddSeconds(30);
        Check(ProgressiveCache.Validator(dated,nasa)==null,"reject recent or ambiguous dates");
        dated.Headers.Date=modified.AddDays(60);
        var version=ProgressiveCache.Validator(dated,nasa);
        Check(version?.Date==modified && version.EntityTag==null && version.ToString()==modified.ToString("R") &&
            ProgressiveCache.Validator(dated,wm)==null && invalid.All(u=>ProgressiveCache.Validator(dated,u)==null),
            "restrict date-based If-Range to registered NASA paths");
        dated.Content.Headers.LastModified=modified.AddSeconds(1);
        Check(!version!.Equals(ProgressiveCache.Validator(dated,nasa)),"reject changed last modification time");
        dated.Headers.TryAddWithoutValidation("ETag","W/\"weak\"");
        Check(ProgressiveCache.Validator(dated,nasa)==null,"no date fallback for weak entity tags");
    }

    private static async Task SeekCancellationAsync(ProgressiveCache cache, HttpClient http, RangeOrigin origin,
        byte[] data, CancellationToken token)
    {
        string url = origin.Base + "catalog.webm?seek";
        using var lease = cache.TryOpenForPlayback(url, true) ?? throw new IOException("missing seek relay");
        long start = ProgressiveCache.PrefixSize + 1024;
        for (int i = 0; i < 6; i++)
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, lease.Url);
            request.Headers.Range = new RangeHeaderValue(start + i, start + i + 1233);
            using var stop = CancellationTokenSource.CreateLinkedTokenSource(token);
            var pending = http.SendAsync(request, stop.Token);
            await origin.StalledSeek.WaitAsync(token);
            stop.Cancel();
            try { using var unexpected = await pending; throw new Exception("abandoned seek completed"); }
            catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
            await origin.AbandonedSeek.WaitAsync(token).WaitAsync(TimeSpan.FromSeconds(2));
        }
        using var latest = new HttpRequestMessage(HttpMethod.Get, lease.Url);
        latest.Headers.Range = new RangeHeaderValue(null, 4096);
        using var response = await http.SendAsync(latest, token);
        Check(!lease.IsFaulted && response.StatusCode == HttpStatusCode.PartialContent &&
            (await response.Content.ReadAsByteArrayAsync(token)).SequenceEqual(data[^4096..]),
            "six abandoned seeks release their origin transfers without poisoning the latest range");

        // Saturate all relay slots, issue the final seek first, and only then
        // discard the old requests. The new connection must survive the handoff.
        Check(await lease.Entry.Complete.Task.WaitAsync(token), "prefix available before overlapping seeks");
        using var abandon = CancellationTokenSource.CreateLinkedTokenSource(token);
        async Task ObsoleteAsync(int index)
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, lease.Url);
            request.Headers.Range = new RangeHeaderValue(start + index, start + index + 1233);
            try { using var stale = await http.SendAsync(request, abandon.Token); throw new Exception("stale range completed"); }
            catch (OperationCanceledException) when (abandon.IsCancellationRequested) { }
        }
        var old = Enumerable.Range(0, 4).Select(ObsoleteAsync).ToArray();
        foreach (var _ in old) await origin.StalledSeek.WaitAsync(token);
        using var final = new HttpRequestMessage(HttpMethod.Get, lease.Url);
        final.Headers.Range = new RangeHeaderValue(start, start + 1023);
        var read = http.SendAsync(final, token);
        abandon.Cancel();
        await Task.WhenAll(old).WaitAsync(token);
        using var completed = await read.WaitAsync(TimeSpan.FromSeconds(3));
        foreach (var _ in old) await origin.AbandonedSeek.WaitAsync(token).WaitAsync(TimeSpan.FromSeconds(2));
        Check(!lease.IsFaulted && completed.StatusCode == HttpStatusCode.PartialContent &&
            (await completed.Content.ReadAsByteArrayAsync(token)).SequenceEqual(data.AsSpan((int)start, 1024).ToArray()),
            "four overlapping cancellations leave the latest range readable and byte-exact");
    }

    private static async Task<byte[]> MakeWebMAsync()
    {
        string ffmpeg = Environment.GetEnvironmentVariable("FFMPEG") ?? Path.GetFullPath(".tools/engine/ffmpeg/ffmpeg.exe");
        string path = Path.Combine(Path.GetTempPath(), "togata-" + Guid.NewGuid().ToString("N") + ".webm");
        var options = new ProcessStartInfo(ffmpeg) { UseShellExecute = false, CreateNoWindow = true };
        foreach (var arg in new[] { "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=24",
            "-t", "10", "-c:v", "libvpx", "-deadline", "realtime", "-cpu-used", "8",
            "-threads", "3", "-b:v", "8M", "-g", "24", "-an", path }) options.ArgumentList.Add(arg);
        try
        {
            using var process = Process.Start(options)!;
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(25));
            try { await process.WaitForExitAsync(timeout.Token); }
            catch (OperationCanceledException) { process.Kill(); await process.WaitForExitAsync(); throw; }
            if (process.ExitCode != 0 || new FileInfo(path).Length <= ProgressiveCache.PrefixSize + 4096)
                throw new InvalidDataException("FFmpeg could not create a multi-range fixture");
            return await File.ReadAllBytesAsync(path);
        }
        finally { File.Delete(path); }
    }

    public static async Task ProbeAsync(string preset)
    {
        bool cold = preset.EndsWith("-cold", StringComparison.Ordinal);
        if (cold) preset = preset[..^5];
        var (file, title) = preset switch
        {
            "moon" => ("modern", "月球之旅"),
            "earthrise" => ("modern", "地出"),
            "army" => ("commons", "糊涂观音兵"),
            _ => throw new ArgumentException("Choose moon, earthrise or army")
        };
        using var catalog = JsonDocument.Parse(File.ReadAllBytes(Path.Combine("content", file + ".json")));
        var film = catalog.RootElement.EnumerateArray().Single(f => f.GetProperty("title").GetString() == title);
        var source = film.GetProperty("sources")[0];
        string url = source.GetProperty("url").GetString()!;
        long bytes = source.GetProperty("bytes").GetInt64();
        if (!ProgressiveCache.SupportsCatalogUrl(url)) throw new Exception("unregistered source");
        using var cache = new ProgressiveCache([url]);
        using var limit = new CancellationTokenSource(TimeSpan.FromSeconds(35));
        var token = limit.Token;
        var watch = Stopwatch.StartNew();
        if (!cold && !await cache.PreheatAsync(url, token)) throw new IOException("probe rejected, stop");
        using var lease = cache.TryOpenForPlayback(url, cold) ?? throw new IOException("prefix unavailable, stop probe");
        Console.WriteLine($"{title} cold={cold} relay after={watch.Elapsed.TotalMilliseconds:F1}ms");
        if (preset == "army")
        {
            // Limit the live Commons check to one prefix and one distant range.
            using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false });
            foreach (long start in new[] { 0L, bytes / 2 })
            {
                if (start != 0) await Task.Delay(TimeSpan.FromSeconds(8), token);
                watch.Restart();
                using var request = new HttpRequestMessage(HttpMethod.Get, lease.Url);
                request.Headers.Range = new RangeHeaderValue(start, start + 65535);
                using var response = await http.SendAsync(request, token);
                if (response.StatusCode != HttpStatusCode.PartialContent ||
                    response.Content.Headers.ContentType?.MediaType != "video/webm" ||
                    response.Content.Headers.ContentRange?.From != start ||
                    (await response.Content.ReadAsByteArrayAsync(token)).Length != 65536) throw new Exception("bad range");
                Console.WriteLine($"webm offset={start} ms={watch.Elapsed.TotalMilliseconds:F1} cached={lease.CachedBytes} upstream={lease.UpstreamBytes}");
            }
        }
        else await PlaybackAsync(lease, 142.5, source.GetProperty("width").GetInt32(), token);
        if (lease.Entry.Total != bytes) throw new Exception("catalogue size changed");
    }

    private static async Task PlaybackAsync(ProgressiveStream lease, double target, int width, CancellationToken token)
    {
        await using var player = new MpvPlayer(0, headless: true, headlessGpu: true);
        player.SetMuted(true);
        var started = new TaskCompletionSource<PlaybackStart>(TaskCreationOptions.RunContinuationsAsynchronously);
        var sought = new TaskCompletionSource<double>(TaskCreationOptions.RunContinuationsAsynchronously);
        void Fail(string message)
        {
            started.TrySetException(new IOException(message));
            sought.TrySetException(new IOException(message));
        }
        player.PlaybackStarted += timing => started.TrySetResult(timing);
        player.SeekCompleted += ms => sought.TrySetResult(ms);
        player.Error += Fail;
        lease.Faulted += () => Fail("lease fault");
        var watch = Stopwatch.StartNew();
        try
        {
            player.Load(lease.Url, 0, true);
            var info = await started.Task.WaitAsync(token);
            var state = player.State;
            Console.WriteLine($"load={info.FileLoadedMs:F1}ms restart={info.RestartMs:F1}ms {state.Width}x{state.Height} {state.HardwareDecoder} pos={state.Position:F3} cached={lease.CachedBytes} upstream={lease.UpstreamBytes}");
            if (state.Width != width || !state.IsMuted || !state.IsPaused) throw new Exception("bad startup");
            watch.Restart();
            player.Seek(target, exact: true);
            double seek = await sought.Task.WaitAsync(token);
            Console.WriteLine($"seek={seek:F1}ms pos={player.State.Position:F3} dropped={player.State.DroppedFrames} cached={lease.CachedBytes} upstream={lease.UpstreamBytes}");
            if (Math.Abs(player.State.Position - target) > 0.15 || lease.IsFaulted) throw new Exception("bad seek");
        }
        catch
        {
            Console.WriteLine($"elapsed={watch.Elapsed.TotalMilliseconds:F1}ms pos={player.State.Position:F3} buffered={player.State.CacheSeconds:F1}s fault={lease.IsFaulted} cached={lease.CachedBytes} upstream={lease.UpstreamBytes}");
            throw;
        }
        finally { player.Stop(); }
    }
}
