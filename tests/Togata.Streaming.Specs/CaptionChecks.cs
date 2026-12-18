using System.Collections.Concurrent;
using System.Net;
using System.Text;
using Togata.Streaming;

internal static class CaptionChecks
{
    private const string Source = "https://films.example/master.m3u8";
    private const string Master = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="other",NAME="Other",URI="other.m3u8"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="cc",NAME="简体中文",LANGUAGE="zh-Hans",DEFAULT=YES,AUTOSELECT=YES,URI="sub/index.vtt?signature=PRIVATE"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="cc",NAME="繁體, 字幕",LANGUAGE="zh-Hant",FORCED=YES,CHARACTERISTICS="public.accessibility.transcribes-spoken-dialog,public.accessibility.describes-music-and-sound",URI="sub/list.m3u8"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="cc",NAME="English (SDH)",LANGUAGE="en",URI="sub/en.vtt"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="cc",NAME="unsafe",URI="https://127.0.0.1/danger"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="cc",NAME="unsafe2",URI="file:///x"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="cc",NAME="unsafe3",URI="http://example.com/sub.vtt"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="cc",NAME="{\bad}",URI="bad.vtt"
        #EXT-X-MEDIA:TYPE=CLOSED-CAPTIONS,GROUP-ID="native",NAME="English",INSTREAM-ID="CC1",LANGUAGE="en"
        #EXT-X-STREAM-INF:BANDWIDTH=1000,RESOLUTION=320x240,SUBTITLES="other"
        low.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2000,RESOLUTION=1280x720,CODECS="avc1.42E01E,mp4a.40.2",SUBTITLES="cc",CLOSED-CAPTIONS="native"
        video.m3u8
        """;
    private const string Direct = """
        WEBVTT Title

        NOTE private
        https://private.example/secret

        STYLE
        ::cue { color: red; }

        REGION
        id:fred

        my-cue-id
        00:01.250 --> 00:03.500 line:50% position:30%
        <i>第一句</i>
        {\pos(1,2)}<c.green>第二句</c>

        00:04.000 --> 00:06.000
        &lt;b&gt;尾声&lt;/b&gt;&#123;&#92;an1&#125;
        """;
    private const string List = "#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-TARGETDURATION:4\n" +
        "#EXTINF:4,\na.vtt\n#EXTINF:4,\nb.vtt\n#EXT-X-ENDLIST";

    public static async Task<byte[]> Run(HttpClient local, byte[][] chunks, string video, Action<bool, string> check)
    {
        var mock = new Mock(chunks, video);
        using var origin = new HttpClient(mock);
        using var cache = new HlsBuffer(origin);
        check(await cache.PreheatAsync(Source), "master with in-band CC and independent WebVTT preheats");
        using var active = cache.TryOpen(Source)!;
        var captions = active.Captions;
        check(captions.Count == 3 && captions[0] == new HlsCaption(0,"zh-Hans","简体中文",false,false,true)
            && captions[1] == new HlsCaption(1,"zh-Hant","繁體, 字幕",true,true,false) && captions[2].IsCc,
            "only selected group, safe URIs, language, SDH, forced and default flags");
        string proxy = await local.GetStringAsync(active.Url);
        check(!proxy.Contains("PRIVATE") && !proxy.Contains("MEDIA:") && !proxy.Contains("vtt") &&
            !mock.Paths.Any(p => p.StartsWith("/sub/") || p.Contains("low")),
            "open and preheat never load captions, expose tags or switch variants");
        int faults = 0;
        active.Faulted += () => faults++;
        byte[] direct = await active.ReadCaptionAsync(0);
        check(Encoding.UTF8.GetString(direct) == "WEBVTT\n\n00:00:01.250 --> 00:00:03.500\n第一句\n第二句\n\n" +
            "00:00:04.000 --> 00:00:06.000\n尾声\n\n", "strip markup, entities, style, notes, cue IDs and ASS directives");
        long pts = Transport.FirstVideoPts(chunks[0]) ?? throw new Exception("missing generated video PTS");
        check(pts > 0, "generated H264 TS has a non-zero time base");
        mock.PartA = $"WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:01.000,MPEGTS:{pts}\n\n00:04.000 --> 00:06.000\n跨片";
        mock.PartB = $"WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:{pts+270000},LOCAL:00:00:00.000\n\n" +
            "00:00.000 --> 00:02.000\n跨片\n\n00:02.000 --> 00:03.000\n结尾";
        check(Encoding.UTF8.GetString(await active.ReadCaptionAsync(1)) ==
            "WEBVTT\n\n00:00:03.000 --> 00:00:05.000\n跨片\n\n00:00:05.000 --> 00:00:06.000\n结尾\n\n",
            "redirect basis, mapped PTS, local shifts, cross-segment deduplication");
        mock.PartA = "WEBVTT\n\n";
        mock.PartB = "WEBVTT\n\n00:06.000 --> 00:07.000\nPES";
        string unmapped = Encoding.UTF8.GetString(await active.ReadCaptionAsync(1));
        check(unmapped.Contains(TimeSpan.FromMilliseconds(6000 - Math.Round(pts / 90d)).ToString(@"hh\:mm\:ss\.fff")),
            "empty segment and implicit zero-to-zero PES mapping");
        await TestWrap(mock, chunks[0], origin, check);

        async Task Reject(int id, string reason)
        {
            try { await active.ReadCaptionAsync(id); }
            catch (InvalidDataException e)
            {
                check(!active.IsFaulted && faults == 0 && !e.ToString().Contains("PRIVATE"), "caption rejects " + reason);
                return;
            }
            throw new Exception("unexpected caption success: " + reason);
        }
        await Reject(-1, "invalid ID");
        await Reject(3, "out-of-range ID");
        foreach (var (name, text) in new (string, string)[]
        {
            ("out-of-time cue", "WEBVTT\n\n00:09.000 --> 00:10.000\nlate"),
            ("standalone timestamp does not wrap into movie", "WEBVTT\n\n26:30:44.000 --> 26:30:45.000\nlate"),
            ("invalid time", "WEBVTT\n\n00:60.000 --> 00:00.000\nbad"),
            ("empty subtitle", "WEBVTT\n\n"),
            ("non-WebVTT data", "[Script Info]\n[Events]"),
            ("out-of-range PES", $"WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:{1L<<33},LOCAL:00:00.000\n\n00:01.000 --> 00:02.000\nbad"),
            ("oversized file", new string('x', 2 * 1024 * 1024 + 1)),
            ("rewritten UTF-8 over 2 MiB", "WEBVTT\n\n" + string.Concat(Enumerable.Range(0,200)
                .Select(i => "00:01.000 --> 00:02.000\n" + i + new string('\\',3600) + "\n\n"))),
            ("live playlist", List.Replace("#EXT-X-ENDLIST","")),
            ("encrypted playlist", List.Replace("#EXT-X-PLAYLIST-TYPE:VOD","#EXT-X-KEY:METHOD=AES-128,URI=\"key\"")),
            ("private URI", List.Replace("b.vtt","https://192.168.0.1/file")),
            ("discontinuities", List.Replace("#EXT-X-PLAYLIST-TYPE:VOD","#EXT-X-DISCONTINUITY")),
            ("unsupported initialization", List.Replace("#EXT-X-PLAYLIST-TYPE:VOD","#EXT-X-MAP:URI=\"init\"")),
            ("timeline mismatch", List.Replace("#EXTINF:4","#EXTINF:6")),
            ("more than 64 parts", "#EXTM3U\n"+string.Concat(Enumerable.Repeat("#EXTINF:0.12,\nx.vtt\n",65))+"#EXT-X-ENDLIST")
        })
        {
            mock.DirectText = text;
            await Reject(0, name);
        }
        mock.PartB = "WEBVTT\n\n00:00.000 --> 00:00.500\nwrong epoch";
        await Reject(1,"local timestamp reset without map");
        mock.PartA = "WEBVTT\n\nNOTE\n" + string.Concat(Enumerable.Repeat(new string('x',3600) + "\n",300));
        mock.PartB = mock.PartA.Replace("WEBVTT\n", "WEBVTT\n\n00:06.000 --> 00:07.000\nvalid\n");
        await Reject(1,"aggregate playlist and segment budget");
        mock.Broken = "partial";
        await Reject(0,"partial HTTP response");
        mock.Broken = "html";
        await Reject(0,"HTML content type despite playable text");
        mock.Broken = "utf8";
        await Reject(0,"invalid UTF-8");
        mock.Broken = null;
        await Reject(2,"redirect to loopback");
        check(mock.Paths.All(p => !p.EndsWith("/key") && !p.EndsWith("/init") && !p.EndsWith("/x.vtt")) &&
            (await local.GetByteArrayAsync(new Uri(new Uri(active.Url),"2.ts"))).SequenceEqual(chunks[2]) &&
            !active.IsFaulted && faults == 0, "bad subtitles do not trigger video faults or prevent seeking");

        foreach (string kind in new[] {"AUDIO","VIDEO","CCURI","CCBAD","KEY"})
        {
            string url = "https://films.example/" + kind;
            try { await cache.CheckAsync(url); throw new Exception("accepted " + kind); }
            catch (InvalidDataException) { check(cache.TryOpen(url) == null, "deny external master " + kind); }
        }
        mock.Slow = true;
        var pending = active.ReadCaptionAsync(0);
        await mock.Started.Task.WaitAsync(TimeSpan.FromSeconds(2));
        using var cancel = new CancellationTokenSource();
        var queued = active.ReadCaptionAsync(0, cancel.Token);
        cancel.Cancel();
        try { await queued; throw new Exception("ignored cancellation"); }
        catch (OperationCanceledException) { check(!active.IsFaulted, "cancel queued caption without touching video"); }
        active.Dispose();
        try { await pending.WaitAsync(TimeSpan.FromSeconds(2)); throw new Exception("ignored close"); }
        catch (OperationCanceledException) { check(!active.IsFaulted, "lease closure cancels in-flight caption"); }
        return direct;
    }

    private static async Task TestWrap(Mock mock, byte[] chunk, HttpClient http, Action<bool,string> check)
    {
        var sample = chunk.ToArray();
        for (int i = 0; i < sample.Length; i += 188)
        {
            int at = i + ((sample[i+3] & 32) == 0 ? 4 : 5 + sample[i+4]);
            if ((sample[i+1] & 64) == 0 || at + 14 > i + 188 || sample[at+3] is < 224 or > 239) continue;
            long value = (1L << 33) - 90000;
            sample[at+9] = (byte)((sample[at+9] & 240) | 1 | ((int)(value >> 29) & 14));
            sample[at+10] = (byte)(value >> 22);
            sample[at+11] = (byte)((value >> 14) | 1);
            sample[at+12] = (byte)(value >> 7);
            sample[at+13] = (byte)((value << 1) | 1);
            break;
        }
        mock.DirectText = "WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00.000,MPEGTS:0\n\n00:00.000 --> 00:02.000\nwrapped";
        var uri = new Uri("https://films.example/sub/index.vtt");
        var asset = new Asset(Manifest.Parse(uri,Manifest.Lines(List)), new Sample(sample,null,sample.Length), new HlsInfo(0,0,8,0));
        var result = await WebVtt.LoadAsync(new Origin(http), asset, uri, default);
        check(Encoding.UTF8.GetString(result).Contains("00:00:01.000 --> 00:00:03.000"), "33-bit PTS rollover");
    }

    private sealed class Mock(byte[][] chunks, string video) : HttpMessageHandler
    {
        public string DirectText = Direct, PartA = "", PartB = "";
        public string? Broken;
        public readonly ConcurrentBag<string> Paths = new();
        public bool Slow;
        public readonly TaskCompletionSource Started = new(TaskCreationOptions.RunContinuationsAsynchronously);

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage req, CancellationToken token)
        {
            var uri = req.RequestUri!;
            if (uri.Host != "films.example" || uri.Scheme != "https" || req.Method != HttpMethod.Get)
                throw new Exception("unexpected destination");
            string path = uri.AbsolutePath;
            Paths.Add(path);
            if (path == "/sub/index.vtt" && Broken != null)
                return Broken switch
                {
                    "partial" => new HttpResponseMessage(HttpStatusCode.PartialContent) { Content = new StringContent(Direct) },
                    "html" => new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(Direct, Encoding.UTF8, "text/html") },
                    _ => new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent([0xff, 0xff]) }
                };
            if (path == "/sub/index.vtt" && Slow)
            {
                Started.TrySetResult();
                await Task.Delay(Timeout.InfiniteTimeSpan, token);
            }
            if (path is "/sub/list.m3u8" or "/sub/en.vtt")
                return new HttpResponseMessage(HttpStatusCode.Redirect) { Headers = {
                    Location = new Uri(path.EndsWith("vtt") ? "https://localhost/internal" : "https://films.example/new/playlist") } };
            if (path.EndsWith(".ts"))
                return new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(chunks[int.Parse(path[1..2])]) };
            var content = path switch
            {
                "/master.m3u8" => Master,
                "/video.m3u8" => video,
                "/sub/index.vtt" => DirectText,
                "/new/playlist" => List,
                "/new/a.vtt" => PartA,
                "/new/b.vtt" => PartB,
                "/AUDIO" or "/VIDEO" => Master.Replace("TYPE=SUBTITLES", "TYPE="+path[1..]),
                "/CCURI" => Master.Replace("INSTREAM-ID=", "URI=\"ext.vtt\",INSTREAM-ID="),
                "/CCBAD" => Master.Replace("\"CC1\"", "\"SERVICE64\""),
                "/KEY" => Master.Replace("#EXTM3U","#EXTM3U\n#EXT-X-SESSION-KEY:METHOD=AES-128,URI=\"key\""),
                _ => throw new Exception("unexpected subtitle path")
            };
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(content) };
        }
    }
}
