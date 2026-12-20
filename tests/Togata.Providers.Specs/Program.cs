using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using Togata.Providers;

if (args.Length > 0 && args[0] == "--live")
{
    using var client = new HttpClient { Timeout = TimeSpan.FromSeconds(16) };
    foreach (var query in args.Skip(1).DefaultIfEmpty("福尔摩斯二世"))
    {
        var sw = Stopwatch.StartNew();
        var hits = await new OpenFilmProvider(client).SearchAsync(query);
        Console.WriteLine($"{query} count={hits.Count} search={sw.ElapsedMilliseconds}ms");
        var movie = hits.First();
        Console.WriteLine($"{movie.Id} {movie.Title} {movie.Year} {movie.DurationSeconds}s {movie.Sources.Count} streams");
        foreach (var source in new[] { movie.Sources.First(), movie.Sources.Last() }.Distinct())
        {
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(20));
            using var request = new HttpRequestMessage(HttpMethod.Get, source.Url);
            request.Headers.Range = new RangeHeaderValue(0, 4095);
            sw.Restart();
            using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cts.Token);
            response.EnsureSuccessStatusCode();
            await using var input = await response.Content.ReadAsStreamAsync(cts.Token);
            var prefix = new byte[4096];
            await input.ReadExactlyAsync(prefix, cts.Token);
            var signature = prefix.AsSpan(4, 4).SequenceEqual("ftyp"u8) ? "ISO-BMFF"
                : prefix.AsSpan().StartsWith(new byte[] {0x1A,0x45,0xDF,0xA3}) ? "EBML"
                : prefix.AsSpan().StartsWith("OggS"u8) ? "Ogg"
                : prefix.AsSpan().StartsWith("RIFF"u8) ? "RIFF"
                : throw new InvalidDataException("No supported video signature.");
            Console.WriteLine($"{source.Url} {source.Height}p HTTP {(int)response.StatusCode} {signature} {prefix.Length} bytes {sw.ElapsedMilliseconds}ms");
        }
    }
    await CheckMacLoopback(client);
    return;
}

var checks = 0;
void Check(bool condition, string message)
{
    if (!condition) throw new Exception(message);
    checks++;
}

async Task Fails<T>(Func<Task> fn, string message) where T:Exception
{
    try { await fn(); }
    catch (T) { checks++; return; }
    throw new Exception(message);
}
HttpResponseMessage Json(string body) => new(HttpStatusCode.OK)
    { Content = new StringContent(body, System.Text.Encoding.UTF8, "application/json") };
HttpClient Fake(Func<Uri,HttpResponseMessage> fn) => new(new Handler(fn));
const string address = "https://example.invalid/api.php/provide/vod/?token=fixture&ac=stale&wd=old";
var requests = new List<Uri>();
using var macClient = Fake(uri =>
{
    requests.Add(uri);
    if (uri.Query.Contains("ids=")) return Json("""
        {"code":1,"list":[
            {"vod_id":"2","vod_name":"Film B","vod_play_url":"https://example.invalid/a.mp4?auth=1$2"},
            {"vod_id":"15","vod_name":"Unrelated","vod_play_url":"https://example.invalid/other.mp4"}]}
        """);
    return Json("""
        {"code":1,"list":[
          {"vod_id":1,"vod_name":"Film A","vod_pic":"file:///x.png","vod_year":"1924","vod_duration":"45分钟",
           "vod_content":"<p>A &amp; B</p>","vod_play_from":"主线$$$备用$$$网页$$$错误",
           "vod_play_url":"720p$https://example.invalid/a.mp4?x=1#预告$https://example.invalid/t.mp4$$$1080P$https://example.invalid/b.m3u8?signature=signed$$$正片$https://example.invalid/watch.html?url=x.mp4$$$file:///x.mp4"},
          {"vod_id":"2","vod_name":"Film B"},
          {"vod_id":"3","vod_name":"Film C","vod_play_url":"第1集$https://example.invalid/a.mp4#第2集$https://example.invalid/b.mp4"},
          {"vod_id":"4","vod_name":"Film D 预告片","vod_play_url":"https://example.invalid/a.mp4"},
          {"vod_id":"5","vod_name":"Film E","vod_play_url":"正片$javascript:alert(1)$$$正片$magnet:a.mp4$$$https://example.invalid/watch?id=x.m3u8$$$https://u:p@example.invalid/a.mp4"},
          {"vod_id":"6","vod_name":"Film F","vod_play_url":"https://example.invalid/clip.mp4","vod_pwd_play":"locked"},
          {"vod_id":"7","vod_name":"Film G","vod_play_url":"https://example.invalid/clips/trailer.mp4"},
          {"vod_id":"8&ids=bad","vod_name":"Bad Id"}
        ]}
        """);
});
var api = new MacCmsProvider(macClient,address);
var mac = await api.SearchAsync("标题 & 片名");
Check(requests.Count == 2 && requests[0].Query == "?token=fixture&ac=detail&pg=1&wd=" + Uri.EscapeDataString("标题 & 片名")
    && requests[1].Query.EndsWith("&ids=2"), "search, batch resolution, query escaping");
Check(mac.Count == 2 && mac[0].Sources.Count == 2, "line filtering");
Check(mac[0].Sources[0].Height == 1080 && mac[0].Sources[0].Url.EndsWith(".m3u8?signature=signed"), "quality, signed URL");
Check(mac[0].Sources[0].Label=="备用","keep a grade hint for probe ordering only");
using var overrated=Fake(_=>Json("""
    {"code":1,"list":[{"vod_id":1,"vod_name":"远山","vod_play_from":"m3u8$$$4K",
    "vod_play_url":"4K$https://cdn.invalid/a.m3u8#1080p$https://cdn.invalid/b.m3u8$$$4K国语$https://cdn.invalid/c.m3u8"}]}
    """));
var labels=(await new MacCmsProvider(overrated,address).SearchAsync("远山")).Single().Sources.Select(s=>s.Label).ToHashSet();
Check(labels.SetEquals(["线路 1 · 版本 1","线路 1 · 版本 2","线路 2 · 国语"]),
    "avoid station grades in route names without losing language or variant identity");
Check(mac[0].DurationSeconds == 2700 && mac[0].Year == 1924 && mac[0].Description == "A & B" && mac[0].Poster == "", "metadata");
Check(mac[1].Sources[0].Url.EndsWith("?auth=1$2"), "preserve dollars");
Check((await api.SearchAsync(" ")).Count == 0 && requests.Count == 2, "blank search");
await Fails<ArgumentException>(() => new MacCmsProvider(macClient,"file:///test.json").SearchAsync("x"), "invalid endpoint");
await Fails<OperationCanceledException>(()=>api.SearchAsync("x", new CancellationToken(true)), "cancelled");
using var html = Fake(_ => new(HttpStatusCode.OK){Content=new StringContent("<html></html>",System.Text.Encoding.UTF8,"text/html")});
await Fails<InvalidDataException>(()=>new MacCmsProvider(html,address).SearchAsync("x"),"HTML");
using var wrongMime = Fake(_ => new(HttpStatusCode.OK)
{
    Content=new StringContent("""{"code":1,"list":[{"vod_id":"12","vod_name":"小城之春1948","vod_year":"1948-9","vod_play_url":"正片$https://cdn.invalid/a.mp4"}]}""",
        System.Text.Encoding.UTF8, "text/html")
});
var legacy = await new MacCmsProvider(wrongMime,address).SearchAsync("小城之春");
Check(legacy.Single().Title=="小城之春" && legacy.Single().Year == 1948, "JSON with incorrect content type");
using var earlyCopies=Fake(_=>Json("""
    {"code":1,"list":[
      {"vod_id":1,"vod_name":"远山","vod_version":"抢先版","vod_remarks":"HD","vod_play_url":"正片$https://cdn.invalid/a.m3u8"},
      {"vod_id":2,"vod_name":"远山","vod_remarks":"HDTC中字","vod_play_url":"正片$https://cdn.invalid/b.m3u8"},
      {"vod_id":3,"vod_name":"远山","vod_duration":"01:32:22","vod_play_url":"CAM版$https://cdn.invalid/c.m3u8#高清$https://cdn.invalid/ts/d.m3u8"}]}
    """));
var cleanCopy=(await new MacCmsProvider(earlyCopies,address).SearchAsync("远山")).Single();
Check(cleanCopy.DurationSeconds==5542 && cleanCopy.Sources.Single().Url.EndsWith("/ts/d.m3u8"),
    "reject cam versions and labels while preserving regular streams and clock durations");
using var big = Fake(_=>Json(new string(' ',2097153)));
await Fails<InvalidDataException>(()=>new MacCmsProvider(big,address).SearchAsync("x"),"large response");
using var broken = Fake(_=>Json("not JSON"));
await Fails<InvalidDataException>(()=>new MacCmsProvider(broken,address).SearchAsync("x"),"malformed JSON");
using var denied = Fake(_=>Json("""{"code":0,"list":[]}"""));
await Fails<InvalidDataException>(()=>new MacCmsProvider(denied,address).SearchAsync("x"),"denied");

const string license = "https://creativecommons.org/publicdomain/mark/1.0/";
using var archive = Fake(uri =>
{
    if (uri.AbsolutePath == "/advancedsearch.php")
    {
        Check(Uri.UnescapeDataString(uri.Query).Contains("sherlock jr"), "alias expansion");
        return Json(System.Text.Json.JsonSerializer.Serialize(new { response = new
        {
            docs = new [] {"valid", "missing-license", "private", "../bad", "error", "different"}
                .Select(id => new { identifier = id, title = "Sherlock Jr.", year=1924, licenseurl=license })
        }}));
    }
    var id = uri.Segments.Last();
    if (id == "error") return new(HttpStatusCode.BadGateway);
    if (!uri.AbsolutePath.StartsWith("/metadata/")) throw new Exception("unsafe id accepted");
    return Json(System.Text.Json.JsonSerializer.Serialize(new
    {
        metadata = new
        {
            identifier = id, mediatype="movies",collection=new[]{"feature_films"},
            title = id=="different" ? "Different" : "Sherlock Jr.", date="1924-01-01",
            licenseurl = id=="missing-license" ? "https://creativecommons.org.evil.invalid/publicdomain/mark/1.0/" : license,
            @private = id=="private"
        },
        files = new object[]
        {
            new {name="Film 1080p.mp4",size="234567890",height=480,length=2680.23,format="h.264"},
            new {name="Film HD.mp4",size="1234567890",height="1080",length="2680.25"},
            new {name="teaser.mp4",size=123456,height=4096,length=2700},
            new {name="private.mp4",@private="true",size=123456,height=2160,length=2700},
            new {name="short.mp4",size=123456,height=1440,length=100},
            new {name="../escape.mp4",size=123456,height=320,length=2600}
        }
    }));
});
var provider = new OpenFilmProvider(archive);
var films = await provider.SearchAsync("福尔摩斯二世");
Check(films.Count == 1 && films[0].Id=="archive:valid" && films[0].Title=="福尔摩斯二世", "reject restricted and unlicensed");
Check(films[0].Sources.Count == 2 && films[0].Sources[1].Height == 480, "valid feature files only");
Check(films[0].Sources[0].Url == "https://archive.org/download/valid/Film%20HD.mp4", "URL encoding");
Check(films[0].DurationSeconds == 2680 && films[0].Year == 1924, "movie metadata");
await Fails<OperationCanceledException>(()=>provider.SearchAsync("x", new CancellationToken(true)), "open provider cancelled");
var retryCalls = new List<string>();
using var fallback = Fake(uri =>
{
    retryCalls.Add(uri.Query);
    if (uri.Query.Contains("ac=detail")) return Json("""{"code":0,"msg":"不支持的操作"}""");
    return Json("""
        {"code":1,"list":[
          {"vod_id":"101","vod_name":"小城之春（1948）国语版","vod_pic":"/posters/movie.jpg","vod_duration":"01:32:10","vod_class":"爱情,剧情","vod_sub":"Spring in a Small Town",
            "vod_play_from":"原声$$$备用$$$VIP专享$$$试看","vod_play_url":"原声$https://cdn.invalid/main.m3u8?sig=abc%2f123&n=%2B&d=2$3#国语$https://cdn.invalid/dub.mp4$$$预告$https://cdn.invalid/tr.mp4$$$VIP$https://cdn.invalid/p.mp4$$$试看$https://cdn.invalid/s.mp4"},
          {"vod_id":"102","vod_name":"付费影片","vod_play_url":"https://cdn.invalid/a.mp4"},
          {"vod_id":"103","vod_name":"会员影片","vod_play_url":"https://cdn.invalid/b.mp4"},
          {"vod_id":"104","vod_name":"影片","type_name":"倫理片","vod_play_url":"https://cdn.invalid/c.mp4"},
          {"vod_id":"105","vod_name":"影片","type_name":"AI漫剧","vod_play_url":"https://cdn.invalid/d.mp4"},
          {"vod_id":"106","vod_name":"影片","type_name":"电影解说","vod_play_url":"https://cdn.invalid/e.mp4"},
          {"vod_id":"107","vod_name":"影片","type_name":"综艺","vod_play_url":"https://cdn.invalid/f.mp4"},
          {"vod_id":"108","vod_name":"影片","vod_remarks":"更新至12集","vod_play_url":"https://cdn.invalid/g.mp4"},
          {"vod_id":"109","vod_name":"影片","vod_points_play":"5","vod_play_url":"https://cdn.invalid/h.mp4"},
          {"vod_id":"110","vod_name":"影片","vod_play_from":"svip","vod_play_url":"https://cdn.invalid/i.mp4"},
          {"vod_id":"111","vod_name":"影片","vod_is_vip":1,"vod_play_url":"https://cdn.invalid/j.mp4"},
          {"vod_id":"112","vod_name":"影片","vod_trysee":120,"vod_play_url":"https://cdn.invalid/k.mp4"},
          {"vod_id":"113","vod_name":"影片","type":{"type_name":"成人影片"},"vod_play_url":"https://cdn.invalid/l.mp4"},
          {"vod_id":"114","vod_name":"影片","vod_play_url":"https://cdn.invalid/premium/x.mp4"}
        ]}
        """);
});
var retry = await new MacCmsProvider(fallback,address).SearchAsync("小城之春");
Check(retryCalls.Count == 2 && retryCalls.Last().Contains("ac=videolist"), "videolist fallback");
Check(retry.Count == 1 && retry[0].Sources.Count == 2, "non-movie and paid routes " + string.Join(',', retry.Select(f => f.Id + "=" + f.Sources.Count)));
Check(retry[0].Title=="小城之春" && retry[0].Year==1948 && retry[0].DurationSeconds==5530, "canonical title and duration");
Check(retry[0].OriginalTitle == "Spring in a Small Town" && retry[0].Poster=="https://example.invalid/posters/movie.jpg", "metadata and relative poster");
Check(retry[0].Sources[0].Url=="https://cdn.invalid/main.m3u8?sig=abc%2f123&n=%2B&d=2$3", "opaque query");
using var listOnly = Fake(uri => uri.Query.Contains("ac=list") ?
    Json("""{"code":1,"list":[{"vod_id":"17","vod_name":"电影","vod_director":"某某","vod_year":1937}]}""") :
    uri.Query.Contains("ids=17") ? Json("""{"code":1,"list":[{"vod_id":"17","vod_name":"电影","vod_play_url":"正片$https://cdn.invalid/v.mp4"}]}""")
    : throw new Exception("Unexpected endpoint"));
var batch = await new MacCmsProvider(listOnly, "https://example.invalid/api?ac=list").SearchAsync("电影");
Check(batch.Count == 1 && batch[0].Director=="某某" && batch[0].Year==1937, "list and id metadata merge");
using var bigStream = Fake(_ => new(HttpStatusCode.OK)
    { Content = new StreamContent(new NonSeekable(new byte[2*1024*1024+1])) });
await Fails<InvalidDataException>(()=>new MacCmsProvider(bigStream,address).SearchAsync("x"),"chunked over limit");
using var slow = new HttpClient(new SlowHandler());
using var ctsSlow = new CancellationTokenSource(TimeSpan.FromMilliseconds(80));
await Fails<OperationCanceledException>(()=>new MacCmsProvider(slow,address).SearchAsync("x", ctsSlow.Token), "in-flight cancel");
foreach (var (value, allowed) in new (object? Value, bool Allowed)[]
{
    (true, true), ("  tRuE ", true), ("Yes", true), (1, true), ("1", true),
    ("", true), (null, true), (false, false), ("false", false), ("FALSE", false),
    (" no ", false), (0, false), ("0", false), ("unknown", false), (2, false),
    (new[] { true, false }, false), (new { paid = true }, false)
})
{
    using var flags = Fake(_ => Json(System.Text.Json.JsonSerializer.Serialize(new
    {
        code = 1, list = new[] { new { vod_id = "71", vod_name = "电影", is_free = value,
            vod_play_url = "https://example.invalid/movie.mp4" } }
    })));
    var matches = await new MacCmsProvider(flags,address).SearchAsync("电影");
    Check(matches.Count == (allowed ? 1 : 0), $"unexpected is_free handling for {value}");
}
using var unpaired = Fake(_ => Json("""{"code":1,"list":[{"vod_id":1,"vod_name":"\uD800","vod_play_url":"https://cdn.invalid/x.mp4"}]}"""));
await Fails<InvalidDataException>(() => new MacCmsProvider(unpaired,address).SearchAsync("电影"), "unpaired UTF-16");
using var paired = Fake(_ => Json("""{"code":1,"list":[{"vod_id":1,"vod_name":"电影\uD83C\uDFAC","vod_play_url":"https://cdn.invalid/x.mp4"}]}"""));
Check((await new MacCmsProvider(paired,address).SearchAsync("电影")).Single().Title == "电影🎬", "valid surrogate pair");

HttpResponseMessage BrokenBody(CancellationTokenSource? cancel = null) => new(HttpStatusCode.OK)
    { Content = new StreamContent(new TruncatedStream(cancel)) };
const string mixedList = """
    {"code":1,"list":[{"vod_id":1,"vod_name":"ready","vod_play_url":"https://cdn.invalid/x.mp4"},
                      {"vod_id":2,"vod_name":"pending"}]}
    """;
using var mixedMac = Fake(uri => uri.Query.Contains("ids=") ? BrokenBody() : Json(mixedList));
var kept = await new MacCmsProvider(mixedMac,address).SearchAsync("电影");
Check(kept.Single().Title == "ready", "detail read failure must retain playable rows");
using var noMac = Fake(uri => uri.Query.Contains("ids=") ? BrokenBody()
    : Json("""{"code":1,"list":[{"vod_id":2,"vod_name":"pending"}]}"""));
await Fails<IOException>(() => new MacCmsProvider(noMac,address).SearchAsync("电影"), "surface detail I/O without playable rows");
using var cancelMac = new CancellationTokenSource();
using var cancelledMac = Fake(uri => uri.Query.Contains("ids=") ? BrokenBody(cancelMac) : Json(mixedList));
await Fails<OperationCanceledException>(() => new MacCmsProvider(cancelledMac,address).SearchAsync("电影",cancelMac.Token),
    "external cancellation takes priority over detail failure");

HttpClient MixedArchive(CancellationTokenSource? cancel = null, bool failAll = false) => Fake(uri =>
{
    if (uri.AbsolutePath == "/advancedsearch.php")
        return Json(System.Text.Json.JsonSerializer.Serialize(new { response = new
        {
            docs = new[] { "ready", "pending" }.Select(id => new { identifier = id, title = "Film", licenseurl = license })
        }}));
    if (failAll || uri.AbsolutePath == "/metadata/pending") return BrokenBody(cancel);
    return Json(System.Text.Json.JsonSerializer.Serialize(new
    {
        metadata = new { identifier = "ready", mediatype = "movies", collection = "feature_films", title = "Film", licenseurl = license },
        files = new[] { new { name = "Film.mp4", size = 123456789, height = 1080, length = 4200 } }
    }));
});
using var mixedArchive = MixedArchive();
var retained = await new OpenFilmProvider(mixedArchive).SearchAsync("Film");
Check(retained.Single().Id == "archive:ready", "metadata read failure must retain other archive copies");
using var noArchive = MixedArchive(failAll:true);
await Fails<HttpRequestException>(() => new OpenFilmProvider(noArchive).SearchAsync("Film"), "all metadata reads failed");
using var cancelArchive = new CancellationTokenSource();
using var cancelledArchive = MixedArchive(cancelArchive);
await Fails<OperationCanceledException>(() => new OpenFilmProvider(cancelledArchive).SearchAsync("Film",cancelArchive.Token),
    "external cancellation takes priority over metadata failure");
Console.WriteLine($"PASS {checks} provider checks");

// Test real TCP and a public media prefix without shipping third-party MacCMS endpoints.
static async Task CheckMacLoopback(HttpClient client)
{
    const string video = "https://archive.org/download/sherlock-jr_202506/Sherlock%20Jr.mp4";
    using var listener = new System.Net.Sockets.TcpListener(IPAddress.Loopback, 0);
    listener.Start(1);
    var endpoint = "http://" + listener.LocalEndpoint + "/api.php/provide/vod/";
    using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(20));
    var token = deadline.Token;
    async Task Serve()
    {
        using var connection = await listener.AcceptTcpClientAsync(token);
        await using var stream = connection.GetStream();
        using var reader = new StreamReader(stream, leaveOpen: true);
        var request = await reader.ReadLineAsync(token);
        if (request is null || !request.Contains("wd=" + Uri.EscapeDataString("福尔摩斯二世")))
            throw new Exception("Expected a search by title.");
        while (await reader.ReadLineAsync(token) is { Length: > 0 }) { }
        var body = System.Text.Json.JsonSerializer.SerializeToUtf8Bytes(new
        {
            code=1, list=new[] { new { vod_id=1, vod_name="福尔摩斯二世", vod_play_url="1080p$"+video } }
        });
        var headers = System.Text.Encoding.ASCII.GetBytes(
            $"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.Length}\r\nConnection: close\r\n\r\n");
        await stream.WriteAsync(headers,token);
        await stream.WriteAsync(body,token);
    }
    var server = Serve();
    using var localClient = new HttpClient(new HttpClientHandler { UseProxy=false });
    var hits = await new MacCmsProvider(localClient,endpoint).SearchAsync("福尔摩斯二世",token);
    await server;
    if (hits.Single().Sources.Single().Url != video) throw new Exception("Unexpected stream.");
    using var request = new HttpRequestMessage(HttpMethod.Get, video);
    request.Headers.Range = new RangeHeaderValue(0,4095);
    using var response = await client.SendAsync(request,HttpCompletionOption.ResponseHeadersRead,token);
    await using var input = await response.Content.ReadAsStreamAsync(token);
    var prefix = new byte[4096];
    await input.ReadExactlyAsync(prefix,token);
    if (response.StatusCode != HttpStatusCode.PartialContent || !prefix.AsSpan(4,4).SequenceEqual("ftyp"u8))
        throw new Exception("Expected a partial MP4 response.");
    Console.WriteLine("PASS MacCMS loopback JSON → public MP4 HTTP 206, 4096 bytes");
}

sealed class SlowHandler : HttpMessageHandler
{
    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
    {
        await Task.Delay(TimeSpan.FromSeconds(15),token);
        throw new InvalidOperationException("Cancellation not observed");
    }
}

sealed class NonSeekable(byte[] bytes) : MemoryStream(bytes)
{
    public override bool CanSeek => false;
}

sealed class Handler(Func<Uri,HttpResponseMessage> response) : HttpMessageHandler
{
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        return Task.FromResult(response(request.RequestUri!));
    }
}

sealed class TruncatedStream(CancellationTokenSource? cancel) : MemoryStream("{"u8.ToArray())
{
    public override bool CanSeek => false;
    public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
    {
        if (Position == 0) return base.ReadAsync(buffer,cancellationToken);
        cancel?.Cancel();
        return ValueTask.FromException<int>(new IOException("simulated response stream interruption"));
    }
}
