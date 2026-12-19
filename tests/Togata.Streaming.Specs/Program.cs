using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net.Sockets;
using System.Text;
using System.Net;
using System.Net.Http.Headers;
using Togata.Streaming;

static void Assert(bool pass, string name)
{
    if (!pass) throw new Exception(name);
    Console.WriteLine($"PASS  {name}");
}

string ffmpeg = Environment.GetEnvironmentVariable("FFMPEG") ?? Path.GetFullPath(".tools/engine/ffmpeg/ffmpeg.exe");
var dir = Directory.CreateTempSubdirectory("togata-hls-");

async Task Run(params string[] args)
{
    using var p = new Process();
    p.StartInfo = new ProcessStartInfo(ffmpeg)
    {
        WorkingDirectory = dir.FullName, UseShellExecute = false, CreateNoWindow = true,
        RedirectStandardError = true
    };
    foreach (var option in new[] { "-nostdin", "-v", "error", "-xerror" }.Concat(args))
        p.StartInfo.ArgumentList.Add(option);
    p.Start();
    var log = p.StandardError.ReadToEndAsync();
    using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(25));
    try { await p.WaitForExitAsync(deadline.Token); }
    catch { p.Kill(); throw; }
    if (p.ExitCode != 0) throw new Exception(await log);
}

try
{
    await Run("-f","lavfi","-i","testsrc2=size=854x478:rate=24","-f","lavfi","-i","sine=frequency=600",
        "-t","8","-c:v","libx264","-g","48","-sc_threshold","0","-preset","veryfast","-threads","3",
        "-c:a","aac","-f","hls","-hls_time","2","-hls_playlist_type","vod","-hls_segment_filename","%d.ts","test.m3u8");
    byte[][] chunks = Enumerable.Range(0,4).Select(i => File.ReadAllBytes(Path.Combine(dir.FullName,$"{i}.ts"))).ToArray();
    string list = File.ReadAllText(Path.Combine(dir.FullName,"test.m3u8"));
    string source = "https://films.example/master.m3u8";
    var mock = new MockOrigin(chunks, list);
    using var origin = new HttpClient(mock);
    using var local = new HttpClient(new SocketsHttpHandler { UseProxy = false, AllowAutoRedirect = false });
    await QualityChecks.Run(local, dir.FullName, Run, Assert);
    await StartAndSeek.Run(local, chunks, list, Assert);
    await RangeChecks.Run(chunks[0], Assert);
    byte[] webVtt = await CaptionChecks.Run(local, chunks, list, Assert);
    File.WriteAllBytes(Path.Combine(dir.FullName,"captions.vtt"), webVtt);
    await Run("-i","captions.vtt","-map","0:s","-c:s","srt","captions.srt");
    Assert(File.ReadAllText(Path.Combine(dir.FullName,"captions.srt")).Contains("第一句"), "FFmpeg decodes rebuilt UTF-8 WebVTT");
    using var cache = new HlsBuffer(origin);
    Assert(cache.TryOpen(source) == null, "cold miss");
    using var abandon = new CancellationTokenSource();
    var detached = cache.CheckAsync(source, abandon.Token);
    var jobs = Enumerable.Range(0,8).Select(_ => cache.CheckAsync(source)).ToArray();
    abandon.Cancel();
    try { await detached; throw new Exception("cancellation ignored"); }
    catch (OperationCanceledException) { Assert(true, "cancelling one probe preserves shared callers"); }
    HlsInfo[] infos = await Task.WhenAll(jobs);
    Assert(infos.All(x => x.Width == 854 && x.Height == 478 && x.DurationSeconds == 8),
        "actual cropped H.264 SPS overrides claimed dimensions");
    Assert(mock.Hits("/master.m3u8") == 1 && mock.Hits("/high.m3u8") == 1 &&
        mock.Hits("/low.m3u8") == 0 && mock.Hits("/path/0.ts") == 1, "coalescing, best rendition and redirect basis");
    Assert(await cache.PreheatAsync(source) && mock.Hits("/path/0.ts") == 2 && mock.Resumed &&
        mock.Hits("/path/1.ts") == 1 && mock.Hits("/path/2.ts") == 0, "prefetch 2, If-Range resume");
    using var active = cache.TryOpen(source) ?? throw new Exception("missing checked source");
    var baseUri = new Uri(active.Url);
    string localList = await local.GetStringAsync(baseUri);
    Assert(baseUri.IsLoopback && baseUri.Segments[1].Length == 49 && !localList.Contains("https:") &&
        localList.Contains("#EXT-X-ENDLIST"), "private token, relative references only");
    foreach (string bad in new[] {"/index.m3u8", "index.m3u8?url=x", "00.ts", "4.ts", "1.ts?x"})
        Assert((await local.GetAsync(new Uri(baseUri, bad))).StatusCode == HttpStatusCode.NotFound, "deny " + bad);
    using var invalidHost = new HttpRequestMessage(HttpMethod.Get, baseUri);
    invalidHost.Headers.Host = "public.example";
    Assert((await local.SendAsync(invalidHost)).StatusCode == HttpStatusCode.NotFound, "reject wrong Host");
    var zero = new Uri(baseUri, "0.ts");
    using var head = await local.SendAsync(new HttpRequestMessage(HttpMethod.Head, zero));
    Assert(head.StatusCode == HttpStatusCode.OK && head.Content.Headers.ContentLength == chunks[0].Length,
        "HEAD exposes real length");
    using var pastEnd = new HttpRequestMessage(HttpMethod.Get, zero);
    pastEnd.Headers.Range = new RangeHeaderValue(chunks[0].Length, null);
    Assert((await local.SendAsync(pastEnd)).StatusCode == HttpStatusCode.RequestedRangeNotSatisfiable, "416");
    using var partial = new HttpRequestMessage(HttpMethod.Get, zero);
    partial.Headers.Range = new RangeHeaderValue(12, 511);
    using var reply = await local.SendAsync(partial);
    Assert(reply.StatusCode == HttpStatusCode.PartialContent &&
           (await reply.Content.ReadAsByteArrayAsync()).SequenceEqual(chunks[0][12..512]), "byte range");
    Assert((await local.GetByteArrayAsync(zero)).SequenceEqual(chunks[0])
           && mock.Hits("/path/0.ts") == 2, "no first segment re-download");
    Assert((await local.GetByteArrayAsync(new Uri(baseUri,"3.ts"))).SequenceEqual(chunks[3]), "seek");
    await Run("-i", active.Url, "-map", "0:v", "-map", "0:a", "-f", "null", "-");
    Assert(!active.IsFaulted, "FFmpeg decodes entire local stream including audio");

    await Run("-f","lavfi","-i","testsrc2=size=3840x2160:rate=4","-t","1","-c:v","libx265",
        "-preset","ultrafast","-x265-params","pools=2:frame-threads=1:log-level=error",
        "-f","mpegts","4k.ts");
    mock.Ultra = File.ReadAllBytes(Path.Combine(dir.FullName, "4k.ts"));
    const string ultra = "https://films.example/uhd";
    HlsInfo actual = await cache.CheckAsync(ultra);
    Assert(actual.Width == 3840 && actual.Height == 2160 && actual.MasterRevision=="" && await cache.PreheatAsync(ultra),
        "HEVC SPS without master resolution, UHD preheat");
    using var fourK = cache.TryOpen(ultra)!;
    await Run("-i", fourK.Url, "-map", "0:v", "-f", "null", "-");
    Assert(!fourK.IsFaulted, "FFmpeg plays HEVC 3840x2160 through loopback");

    async Task Reject(string name, string url)
    {
        try { await cache.CheckAsync(url); }
        catch (Exception e) when (e is InvalidDataException or HttpRequestException)
        {
            Assert(cache.TryOpen(url) == null, "deny " + name);
            return;
        }
        throw new Exception("unexpected success: " + name);
    }
    foreach (string url in new[] {"http://video.example/a", "https://127.0.0.1/a", "https://user@video.example/a",
        "https://[::1]/", "https://localhost/", "https://device.local/", "https://video.example:4444/a", "https://video.example/a%0ab"})
        await Reject(url,url);
    Assert((await cache.CheckAsync("https://films.example/none")).Width == 854, "unencrypted METHOD=NONE");
    foreach (string route in new[] { "key", "noneuri", "live", "map", "private", "redirect", "loop", "invalid", "login",
        "oversize", "byterange", "sessionkey", "html", "truncated", "novideo" })
        await Reject(route, "https://films.example/" + route);
    const string slow = "https://films.example/slow";
    await cache.CheckAsync(slow);
    var warm = cache.PreheatAsync(slow);
    await mock.Blocked.Task.WaitAsync(TimeSpan.FromSeconds(3));
    cache.CancelPreheat();
    Assert(!await warm.WaitAsync(TimeSpan.FromSeconds(2)), "cancel focus preheat");
    await mock.Cancelled.Task.WaitAsync(TimeSpan.FromSeconds(3));
    Assert(true, "upstream receives cancellation");
    // Keep the old handler blocked even after cancellation. The old request must
    // disappear before its delayed HTTP 502 can affect the current stream.
    const string seek = "https://films.example/seek";
    await cache.CheckAsync(seek);
    using var playing = cache.TryOpen(seek)!;
    int errors = 0;
    playing.Faulted += () => Interlocked.Increment(ref errors);
    var oldUrl = new Uri(new Uri(playing.Url), "1.ts");
    using (var stale = new TcpClient())
    {
        await stale.ConnectAsync(oldUrl.Host, oldUrl.Port);
        stale.Client.LingerState = new LingerOption(true, 0);
        await stale.GetStream().WriteAsync(Encoding.ASCII.GetBytes(
            $"GET {oldUrl.AbsolutePath} HTTP/1.1\r\nHost: {oldUrl.Authority}\r\n\r\n"));
        await mock.OldStarted.Task.WaitAsync(TimeSpan.FromSeconds(3));
    }
    Assert((await local.GetByteArrayAsync(new Uri(oldUrl,"2.ts"))).SequenceEqual(chunks[2]), "new seek reaches 2.ts");
    bool stopped = await Task.WhenAny(mock.OldCancelled.Task, Task.Delay(1000)) == mock.OldCancelled.Task;
    mock.OldRelease.TrySetResult();
    await mock.OldReturned.Task.WaitAsync(TimeSpan.FromSeconds(3));
    await Task.Delay(80);
    Console.WriteLine($"seek diagnostics: stopped={stopped}, faulted={playing.IsFaulted}, events={errors}");
    Assert(stopped && !playing.IsFaulted && errors == 0, "RST cancels upstream, late 502 ignored");

    const string race = "https://films.example/race";
    await cache.CheckAsync(race);
    using var live = cache.TryOpen(race)!;
    var root = new Uri(live.Url);
    var delayed = local.GetByteArrayAsync(new Uri(root, "1.ts"));
    await mock.DelayedStarted.Task.WaitAsync(TimeSpan.FromSeconds(2));
    await local.GetByteArrayAsync(new Uri(root, "2.ts"));
    await mock.AheadStarted.Task.WaitAsync(TimeSpan.FromSeconds(2));
    using (var more = new HttpRequestMessage(HttpMethod.Get, new Uri(root, "2.ts")))
    {
        more.Headers.Range = new RangeHeaderValue(188, 375);
        using var rangeReply = await local.SendAsync(more);
        Assert(rangeReply.StatusCode == HttpStatusCode.PartialContent &&
            (await rangeReply.Content.ReadAsByteArrayAsync()).SequenceEqual(chunks[2][188..376]),
            "second Range on current segment keeps successor pending");
    }
    mock.DelayedRelease.TrySetResult();
    Assert((await delayed).SequenceEqual(chunks[1]), "overlapping earlier GET can still finish");
    await Task.Delay(80);
    mock.AheadRelease.TrySetResult();
    Assert((await local.GetByteArrayAsync(new Uri(root, "3.ts"))).SequenceEqual(chunks[3]) &&
        mock.Hits("/ahead.ts") == 1 && !mock.AheadCancelled.Task.IsCompleted,
        "late older GET cannot replace newer seek prefetch");

    const string timeoutUrl = "https://films.example/timed";
    await cache.CheckAsync(timeoutUrl);
    using var timed = cache.TryOpen(timeoutUrl)!;
    Assert((await local.GetAsync(new Uri(new Uri(timed.Url), "1.ts"))).StatusCode == HttpStatusCode.BadGateway &&
        timed.IsFaulted, "real upstream timeout still faults a connected player");

    const string broken = "https://films.example/broken";
    await cache.CheckAsync(broken);
    using var faulty = cache.TryOpen(broken)!;
    int count = 0;
    faulty.Faulted += () => Interlocked.Increment(ref count);
    var missing = new Uri(new Uri(faulty.Url),"1.ts");
    for(int i = 0; i < 2; i++)
        Assert((await local.GetAsync(missing)).StatusCode == HttpStatusCode.BadGateway, "502 on upstream error");
    Assert(faulty.IsFaulted && count == 1,"single fault notification");
    cache.Dispose();
    Assert(cache.TryOpen(source) == null && (await origin.GetAsync(source)).IsSuccessStatusCode, "borrowed client survives disposal");
}
finally { dir.Delete(true); }

sealed class MockOrigin(byte[][] chunks, string list) : HttpMessageHandler
{
    public TaskCompletionSource Blocked { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public TaskCompletionSource Cancelled { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public TaskCompletionSource OldStarted { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public TaskCompletionSource OldCancelled { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public TaskCompletionSource OldRelease { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public TaskCompletionSource OldReturned { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public TaskCompletionSource DelayedStarted { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public TaskCompletionSource DelayedRelease { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public TaskCompletionSource AheadStarted { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public TaskCompletionSource AheadCancelled { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public TaskCompletionSource AheadRelease { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public byte[] Ultra = [];
    public bool Resumed;
    readonly ConcurrentDictionary<string,int> _hits = new();
    public int Hits(string key) => _hits.GetValueOrDefault(key);
    static HttpResponseMessage Text(string body) => new(HttpStatusCode.OK) { Content = new StringContent(body) };
    static HttpResponseMessage Redirect(string url) => new(HttpStatusCode.Found) { Headers = { Location = new Uri(url,UriKind.RelativeOrAbsolute) } };

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage req, CancellationToken token)
    {
        var path = req.RequestUri!.AbsolutePath;
        _hits.AddOrUpdate(path,1,(_,n)=>n+1);
        switch(path)
        {
            case "/master.m3u8":
                await Task.Delay(25,token);
                return Text("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=10,RESOLUTION=320x240\nlow.m3u8\n"
                    +"#EXT-X-STREAM-INF:BANDWIDTH=50,CODECS=\"avc1.640028,mp4a.40.2\",RESOLUTION=1920x1080\nhigh.m3u8");
            case "/high.m3u8": return Redirect("/path/list.m3u8");
            case "/path/list.m3u8": return Text(list);
            case "/redirect": return Redirect("https://127.0.0.1/l");
            case "/loop": return Redirect("/loop");
            case "/private": return Text(list.Replace("3.ts","https://169.254.169.254/3.ts"));
            case "/none": return Text(list.Replace("0.ts","#EXT-X-KEY:METHOD=NONE\n0.ts"));
            case "/noneuri": return Text(list.Replace("0.ts","#EXT-X-KEY:METHOD=NONE,URI=\"key\"\n0.ts"));
            case "/key": return Text(list.Replace("0.ts","#EXT-X-KEY:METHOD=AES-128,URI=\"key\"\n0.ts"));
            case "/map": return Text(list.Replace("0.ts","#EXT-X-MAP:URI=\"init.mp4\"\n0.ts"));
            case "/byterange": return Text(list.Replace("0.ts","#EXT-X-BYTERANGE:1@0\n0.ts"));
            case "/sessionkey": return Text("#EXTM3U\n#EXT-X-SESSION-KEY:METHOD=AES-128,URI=\"key\"\n#EXT-X-STREAM-INF:BANDWIDTH=50\nhigh.m3u8");
            case "/live": return Text(list.Replace("#EXT-X-ENDLIST",""));
            case "/oversize": return Text(new string('x', 1048577));
            case "/invalid": return Text(list.Replace("0.ts","bad.ts"));
            case "/novideo": return Text(list.Replace("0.ts","empty.ts"));
            case "/empty.ts":
                var nullPacket = new byte[188];
                nullPacket[0] = 0x47; nullPacket[1] = 31; nullPacket[2] = 255; nullPacket[3] = 0x10;
                return new(HttpStatusCode.OK) { Content = new ByteArrayContent([..nullPacket, ..nullPacket, ..nullPacket]) };
            case "/bad.ts": return Text("not a TS file");
            case "/login": return new(HttpStatusCode.Unauthorized);
            case "/html": return Text("<html/>");
            case "/truncated": return Text(list.Replace("0.ts","short.ts"));
            case "/short.ts": return new(HttpStatusCode.PartialContent) { Content = new ByteArrayContent(chunks[0][..4096]) {
                Headers = { ContentRange = new ContentRangeHeaderValue(0,65535,chunks[0].Length) }} };
            case "/uhd": return Text("#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\n4k.ts\n#EXT-X-ENDLIST");
            case "/race": return Text(list.Replace("1.ts","delayed.ts").Replace("3.ts","ahead.ts"));
            case "/delayed.ts":
                DelayedStarted.TrySetResult();
                await DelayedRelease.Task.WaitAsync(TimeSpan.FromSeconds(4), token);
                return new(HttpStatusCode.OK) { Content = new ByteArrayContent(chunks[1]) };
            case "/ahead.ts":
                using (token.Register(() => AheadCancelled.TrySetResult()))
                {
                    AheadStarted.TrySetResult();
                    await AheadRelease.Task.WaitAsync(TimeSpan.FromSeconds(4), token);
                    return new(HttpStatusCode.OK) { Content = new ByteArrayContent(chunks[3]) };
                }
            case "/timed": return Text(list.Replace("1.ts","expire.ts"));
            case "/expire.ts": throw new TaskCanceledException("origin request timed out", new TimeoutException());
            case "/seek": return Text(list.Replace("1.ts","previous.ts"));
            case "/previous.ts":
                using (token.Register(() => OldCancelled.TrySetResult()))
                {
                    OldStarted.TrySetResult();
                    await OldRelease.Task.WaitAsync(TimeSpan.FromSeconds(5));
                    OldReturned.TrySetResult();
                    return new(HttpStatusCode.BadGateway);
                }
            case "/slow": return Text(list.Replace("0.ts","stall.ts"));
            case "/broken": return Text(list.Replace("1.ts","missing.ts"));
            case "/missing.ts": return new(HttpStatusCode.NotFound);
            case "/stall.ts" when req.Headers.Range?.Ranges.First().To == null:
                Blocked.TrySetResult();
                try { await Task.Delay(Timeout.Infinite,token); }
                finally { Cancelled.TrySetResult(); }
                throw new Exception();
        }
        var data = path switch
        {
            "/stall.ts" => chunks[0],
            "/4k.ts" => Ultra,
            _ => chunks[int.Parse(Path.GetFileNameWithoutExtension(path))]
        };
        var range = req.Headers.Range?.Ranges.First();
        var msg = new HttpResponseMessage(range == null ? HttpStatusCode.OK : HttpStatusCode.PartialContent);
        msg.Headers.ETag = new EntityTagHeaderValue("\"fixed\"");
        if (range != null)
        {
            int start = (int)range.From!.Value;
            int end = (int)Math.Min(range.To ?? long.MaxValue, data.Length - 1);
            msg.Content = new ByteArrayContent(data, start, end-start+1);
            msg.Content.Headers.ContentRange = new ContentRangeHeaderValue(start,end,data.Length);
            if (start > 0 && req.Headers.IfRange?.EntityTag?.Tag == "\"fixed\"") Resumed = true;
        }
        else msg.Content = new ByteArrayContent(data);
        return msg;
    }
}
