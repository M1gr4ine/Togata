using System.Collections.Concurrent;
using System.Net;
using System.Text;
using Togata.Streaming;

internal static class QualityChecks
{
    private const string Master = "https://films.example/main.m3u8";
    private static readonly TimeSpan Limit = TimeSpan.FromSeconds(3);
    private static readonly (int Tier, int Width, int Height)[] Sizes =
        [(720,1280,534), (1080,1920,804), (1440,2560,1440), (2160,3840,1608)];

    internal static async Task Run(HttpClient local, string folder, Func<string[],Task> encode, Action<bool,string> check)
    {
        var samples = new Dictionary<int,byte[]>();
        foreach (var (tier, width, height) in Sizes)
        {
            string file = $"tier-{tier}.ts";
            await encode(["-f","lavfi","-i",$"color=c=navy:size={width}x{height}:rate=1","-frames:v","1",
                "-c:v","libx264","-preset","ultrafast","-threads","2","-f","mpegts",file]);
            samples[tier] = File.ReadAllBytes(Path.Combine(folder, file));
        }
        var origin = new Ladder(samples);
        using var http = new HttpClient(origin);
        using var buffer = new HlsBuffer(http);
        var highest = await buffer.CheckAsync(Master);
        check(highest.Codec=="H.264" && highest.OpeningKbps==samples[2160].Length*8/1000 &&
            highest.Discontinuities==0,"report the full first segment rate and parsed codec separately from declared bandwidth");
        check(highest is { Measured:true, Width:3840, Height:1608, DeclaredWidth:3840, DeclaredHeight:2160 }
            && highest.AvailableTiers.SequenceEqual([2160,1440,1080,720])
            && highest.MeasuredTiers.SequenceEqual([2160])
            && origin.Calls("/main.m3u8") == 1 && origin.Calls("/1440.m3u8") == 0
            && buffer.TryOpen(Master,2160) == null, "auto chooses measured widescreen UHD, advertised alternatives stay cold");

        string? previous = null;
        foreach (int tier in new[] { 1440, 2160, 1080, 720, 2160, 1440 })
        {
            var size = Sizes.Single(s => s.Tier == tier);
            var info = await buffer.CheckAsync(Master,tier);
            check(info.Measured && (info.Width,info.Height) == (size.Width,size.Height) &&
                info.AvailableTiers.SequenceEqual([2160,1440,1080,720]) &&
                info.MeasuredTiers.SequenceEqual([tier]) && info.MasterRevision==highest.MasterRevision &&
                await buffer.PreheatAsync(Master,tier),
                $"measured target and two-part preheat {tier}");
            var stream = buffer.TryOpen(Master,tier) ?? throw new Exception("missing target lease");
            check(stream.Info == info && (previous == null || HlsStream.Find(previous) == null) &&
                stream.Captions is [{ Id:0, Language:"en", IsCc:true }] &&
                stream.Captions[0].Name == $"English CC {tier}" &&
                Encoding.UTF8.GetString(await stream.ReadCaptionAsync(0)).Contains($"text-{tier}"),
                $"switch closes previous lease and selects only matching caption group {tier}");
            var root = new Uri(stream.Url);
            var first = await local.GetByteArrayAsync(new Uri(root,"0.ts"));
            var second = await local.GetByteArrayAsync(new Uri(root,"1.ts"));
            check(first.SequenceEqual(samples[tier]) && second.SequenceEqual(samples[tier]) &&
                Transport.Dimensions(first) == (size.Width,size.Height), $"both loopback segments match the chosen {tier} pixels");
            previous = stream.Url;
        }
        check(origin.Calls("/main.m3u8") == 5 && origin.Calls("/1440.m3u8") == 1 &&
            origin.Calls("/2160.m3u8") == 2 && buffer.TryOpen(Master,0)?.Info == highest,
            "repeated targets keep independent checks and old auto overload never adopts the last choice");
        var interrupted=await buffer.CheckAsync(Master+"?reset");
        check(interrupted.Discontinuities==1,"discontinuity markers stay observable on playable VOD");
        await WrongClaims(samples, check);
        await Revisions(samples, check);
        await Cancellation(samples, check);
        await Invalidation(local, samples, check);
        await OverlappingRetry(check);
        await encode(["-f","lavfi","-i","color=c=navy:size=3840x1280:rate=1","-frames:v","1",
            "-c:v","libx264","-preset","ultrafast","-threads","2","-f","mpegts","wide.ts"]);
        await LargePartChecks.Run(local, samples, File.ReadAllBytes(Path.Combine(folder, "wide.ts")), check);
    }

    private static async Task Revisions(Dictionary<int,byte[]> samples, Action<bool,string> check)
    {
        var origin=new Ladder(samples);
        using var http=new HttpClient(origin);
        using var buffer=new HlsBuffer(http);
        var first=await buffer.CheckAsync(Master,1440);
        var other=await buffer.CheckAsync(Master,1080);
        check(first.MasterRevision.Length==64 && first.MasterRevision.All(Uri.IsHexDigit) &&
              first.MasterRevision==other.MasterRevision,
            "same root master and text give the same private fingerprint across targets");
        var signed1=await buffer.CheckAsync(Master+"?sig1",1440);
        var signed2=await buffer.CheckAsync(Master+"?sig2",1440);
        check(signed1.MasterRevision!=signed2.MasterRevision && signed1.MasterRevision!=first.MasterRevision,
            "identical master contents at different signed root URLs cannot share samples");
        origin.MasterChanged=true;
        buffer.Forget(Master);
        var revised=await buffer.CheckAsync(Master,1440);
        check(first.MasterRevision!=revised.MasterRevision && first.MeasuredTiers.SequenceEqual([1440]),
            "same root URL with changed master text invalidates prior sample revision");
        var single=await buffer.CheckAsync(Master+"?unknown",2160);
        check(single.MasterRevision=="","single-variant master cannot establish multi-rendition revision");
    }

    private static async Task WrongClaims(Dictionary<int,byte[]> samples, Action<bool,string> check)
    {
        var origin = new Ladder(samples);
        using var http = new HttpClient(origin);
        using var buffer = new HlsBuffer(http);
        string Url(string scenario) => Master + "?" + scenario;
        var auto = await buffer.CheckAsync(Url("inflated"));
        check(auto is { Measured:true, Width:2560, Height:1440 } && !auto.AvailableTiers.Contains(2160),
            "inflated 4K whose SPS is only 720 does not outrank a real 1440");
        var missing = await buffer.CheckAsync(Url("inflated"),2160);
        check(missing is { Measured:true, Width:2560, Height:1440 } &&
            missing.AvailableTiers.SequenceEqual([1440,1080,720]) &&
            missing.MeasuredTiers.SequenceEqual([1440,1080,720]) &&
            buffer.TryOpen(Url("inflated"),2160)?.Captions.Single().Name == "English CC 1440",
            "missing target reports nearest measured variant, its real dimensions and its own captions");
        var swapped = await buffer.CheckAsync(Url("swapped"),1440);
        check(swapped is { Measured:true, Width:2560, Height:1440, DeclaredHeight:1080 } &&
            buffer.TryOpen(Url("swapped"),1440)?.Captions.Single().Name == "English CC 1080",
            "wrong 2K label cannot hide the actual 2K rendition advertised as 1080p");
        var claim = await buffer.CheckAsync(Url("unknown"),2160);
        check(claim is { Measured:false, Width:3840, Height:2160, DeclaredHeight:2160 } && claim.MeasuredTiers.Length==0,
            "missing SPS keeps the declaration explicitly unmeasured");
        var cuts = await buffer.CheckAsync(Url("different"),2160);
        check(cuts is {Measured:true, Width:2560, Height:1440} &&
            cuts.MeasuredTiers.SequenceEqual([1440]) && cuts.AvailableTiers.Contains(720),
            "exclude actual video samples with an incompatible edit duration");
        var under = await buffer.CheckAsync(Url("nores"),1440);
        check(under is { Measured:true, DeclaredWidth:0, DeclaredHeight:0, Width:2560, Height:1440 },
            "resolution-free child playlists are probed for the requested picture");
        var failed = await buffer.CheckAsync(Url("broken"),1440);
        check(failed is { Measured:true, Width:1920, Height:804 } && !failed.AvailableTiers.Contains(1440),
            "drop broken rendition from active candidates and fall back to nearest playable tier");
        var measured = await buffer.CheckAsync(Url("declared"),2160);
        check(measured is { Measured:true, Width:2560, Height:1440 },
            "SPS-backed fallback takes precedence over an unmeasured 4K declaration");
        check(await buffer.PreheatAsync(Master,1440), "stash exact focused tier");
        for (int i = 0; i < 10; i++) await buffer.CheckAsync(Url($"fill{i}"),720);
        check(buffer.TryOpen(Master,2160) == null && buffer.TryOpen(Master) == null &&
            buffer.TryOpen(Master,1440)?.Info.Height == 1440, "focused tier survives LRU pressure without leaking to auto or UHD");
    }

    private static async Task Cancellation(Dictionary<int,byte[]> samples, Action<bool,string> check)
    {
        var origin = new Ladder(samples) { Stall = true };
        using var http = new HttpClient(origin);
        using var buffer = new HlsBuffer(http);
        var warming = buffer.PreheatAsync(Master,720);
        await origin.Warming.Task.WaitAsync(Limit);
        await buffer.CheckAsync(Master,1440);
        using var stream = buffer.TryOpen(Master,1440);
        await origin.Stopped.Task.WaitAsync(Limit);
        check(!await warming.WaitAsync(Limit) && stream?.Info.Height == 1440 && !stream.IsFaulted,
            "switching tier on the same master cancels a blocked startup segment of the previous tier");
        using var cancel = new CancellationTokenSource();
        string slow = Master + "?delayed";
        var delayed = buffer.CheckAsync(slow,2160,cancel.Token);
        await origin.Probing.Task.WaitAsync(Limit);
        var another = buffer.CheckAsync(slow,1080);
        cancel.Cancel();
        try { await delayed; throw new Exception("ignored cancelled probe"); }
        catch (OperationCanceledException)
        {
            await origin.Detached.Task.WaitAsync(Limit);
            check((await another.WaitAsync(Limit)).Width == 1920 && buffer.TryOpen(slow,2160) == null &&
                !await buffer.PreheatAsync(slow,2160,cancel.Token) && !stream!.IsFaulted,
                "cancelling a UHD probe neither caches its result nor cancels a concurrent 1080p request");
        }
    }

    private static async Task Invalidation(HttpClient local, Dictionary<int,byte[]> samples, Action<bool,string> check)
    {
        const string other = Master + "?retained";
        var origin = new Ladder(samples) { Stall = true };
        using var http = new HttpClient(origin);
        using var buffer = new HlsBuffer(http);
        await buffer.CheckAsync(Master);
        await buffer.CheckAsync(Master,2160);
        var retained = await buffer.CheckAsync(other,1080);
        check(await buffer.PreheatAsync(Master,1440), "preheat rendition before dropping the master");
        using var active = buffer.TryOpen(Master,1440) ?? throw new Exception("missing focused lease");
        var warming = buffer.PreheatAsync(Master,720);
        await origin.Warming.Task.WaitAsync(Limit);
        buffer.Forget(Master);
        await origin.Stopped.Task.WaitAsync(Limit);
        check(!await warming.WaitAsync(Limit) && new[] {0,720,1440,2160}.All(t => buffer.TryOpen(Master,t) == null),
            "forget drops automatic, fixed, warming and focused entries for one master");
        check(HlsStream.Find(active.Url) == active && !active.IsFaulted &&
            (await local.GetByteArrayAsync(new Uri(new Uri(active.Url),"1.ts"))).SequenceEqual(samples[1440]) &&
            Encoding.UTF8.GetString(await active.ReadCaptionAsync(0)).Contains("text-1440"),
            "forget preserves an existing lease, its cached segments and caption group");
        check(buffer.TryOpen(other,1080)?.Info == retained, "forget matches the complete URL, including query");
        int calls = origin.Calls("/main.m3u8");
        origin.Reassigned = true;
        var fresh = await buffer.CheckAsync(Master,2160);
        check(origin.Calls("/main.m3u8") == calls + 1 && fresh.Measured && fresh.Height == 1440
            && buffer.TryOpen(Master,2160)?.Info == fresh, "immediate retry re-reads changed playlist and reports new pixels");

        const string delayed = Master + "?delayed";
        var probe = buffer.CheckAsync(delayed,2160);
        await origin.Probing.Task.WaitAsync(Limit);
        buffer.Forget(delayed);
        await origin.Detached.Task.WaitAsync(Limit);
        try { await probe.WaitAsync(Limit); throw new Exception("invalidated probe succeeded"); }
        catch (HttpRequestException)
        {
            check(buffer.TryOpen(delayed,2160) == null, "forget cancels pending manifest checks before retry");
        }
    }

    private static async Task OverlappingRetry(Action<bool,string> check)
    {
        // Simulate a transport that finishes only after another request has taken its place.
        var jobs = new Shared<string,string>(2, 2, 90, 14, CancellationToken.None);
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var old = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        var fresh = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        var forgotten = jobs.GetAsync(Master, _ => { started.TrySetResult(); return old.Task; }, default);
        await started.Task.WaitAsync(Limit);
        jobs.ForgetWhere(key => key == Master);
        var retry = jobs.GetAsync(Master, _ => fresh.Task, default);
        old.SetResult("stale");
        try { await forgotten.WaitAsync(Limit); throw new Exception("stale result accepted"); }
        catch (HttpRequestException) { check(jobs.Peek(Master) == null, "late invalidated result cannot repopulate cache"); }
        var joined = jobs.JoinAsync(Master, default);
        fresh.SetResult("new");
        check(await retry.WaitAsync(Limit) == "new" && joined != null && await joined.WaitAsync(Limit) == "new"
            && jobs.Peek(Master) == "new", "late cleanup cannot detach the retry or its coalesced waiter");
    }

    private sealed class Ladder(Dictionary<int,byte[]> samples) : HttpMessageHandler
    {
        private readonly ConcurrentDictionary<string,int> _calls = new();
        public int Calls(string path) => _calls.GetValueOrDefault(path);
        public bool Stall { get; init; }
        public bool Reassigned { get; set; }
        public bool MasterChanged { get; set; }
        public readonly TaskCompletionSource Warming = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource Stopped = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource Probing = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource Detached = new(TaskCreationOptions.RunContinuationsAsynchronously);

        private static HttpResponseMessage Text(string data) => new(HttpStatusCode.OK) { Content = new StringContent(data) };
        private static string MasterText(string query)
        {
            var lines = new StringBuilder("#EXTM3U\n");
            foreach (var (tier,width,_) in Sizes)
            {
                if (query == "?unknown" && tier != 2160) continue;
                lines.AppendLine($"#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"s{tier}\",LANGUAGE=\"en\",NAME=\"English CC {tier}\",URI=\"{tier}.vtt\"");
                string size = query == "?nores" ? "" : $",RESOLUTION={width}x{tier}";
                lines.AppendLine($"#EXT-X-STREAM-INF:BANDWIDTH={tier}{size},SUBTITLES=\"s{tier}\"");
                lines.AppendLine($"{tier}.m3u8{query}");
            }
            return lines.ToString();
        }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            var url = request.RequestUri!;
            string path = url.AbsolutePath;
            _calls.AddOrUpdate(path,1,(_,n)=>n+1);
            if (path == "/main.m3u8") return Text(MasterText(url.Query.StartsWith("?sig") ? "" : url.Query)
                +(MasterChanged ? "# changed version\n" : ""));
            int tier = int.Parse(path[1..path.IndexOf('.')]);
            if (path.EndsWith(".vtt")) return Text($"WEBVTT\n\n00:00.000 --> 00:00.500\ntext-{tier}\n");
            if (path.EndsWith(".m3u8"))
            {
                if (url.Query == "?broken" && tier == 1440) return new(HttpStatusCode.NotFound);
                if (url.Query == "?delayed" && tier == 2160)
                {
                    Probing.TrySetResult();
                    try { await Task.Delay(Timeout.Infinite,token); }
                    finally { Detached.TrySetResult(); }
                }
                int actual = (url.Query,tier) switch
                {
                    ("",2160) when Reassigned => 720,
                    ("?inflated",2160) => 720,
                    ("?different",2160) => 720,
                    ("?swapped",1440) => 1080,
                    ("?swapped",1080) => 1440,
                    ("?declared" or "?unknown",2160) => 0,
                    _ => tier
                };
                var duration=url.Query=="?different" && tier==1440 ? 10 : 1;
                var reset=url.Query=="?reset"?"#EXT-X-DISCONTINUITY\n":"";
                return Text($"#EXTM3U\n#EXT-X-TARGETDURATION:{duration}\n#EXTINF:{duration},\n{actual}.a.ts\n{reset}#EXTINF:{duration},\n{actual}.b.ts\n#EXT-X-ENDLIST");
            }
            if (Stall && path == "/720.b.ts")
            {
                Warming.TrySetResult();
                try { await Task.Delay(Timeout.Infinite,token); }
                finally { Stopped.TrySetResult(); }
            }
            if (tier == 0)
            {
                byte[] pes = new byte[188];
                new byte[] { 0x47,0x41,0,0x10,0,0,1,0xe0 }.CopyTo(pes,0);
                return new(HttpStatusCode.OK) { Content = new ByteArrayContent([..pes,..pes,..pes]) };
            }
            return new(HttpStatusCode.OK) { Content = new ByteArrayContent(samples[tier]) };
        }
    }
}
