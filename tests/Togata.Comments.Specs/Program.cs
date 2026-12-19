using System.Diagnostics;
using System.IO.Compression;
using System.Text;
using Togata.Core;
using Togata.Playback;

int n=0;
void Assert(bool ok,string label)
{
    if (!ok) throw new Exception("FAIL "+label);
    Console.WriteLine("ok "+label);
    n++;
}
var xml=Encoding.UTF8.GetBytes("""<?xml version="1.0"?><i><d p="1,1,25,16777215,1,0,hash,id">第一条测试弹幕</d><d p="1.1,5,25,65535,0">一起来看电影</d><d p="1.2,4,25,16777215,0">固定弹幕</d><d p="1.4,1,25,16777215,0">第一条测试弹幕</d><d p="1.5,1,25,1,0">{\pos(0,0)}台词 &amp; 剧透</d><d p="NaN,1,25,1">bad</d><d p="7,7,25,1">scripted</d></i>""");
var parsed=TimedComments.Parse(xml);
Assert(parsed.Count==5 && parsed[0].Seconds==1 && parsed[1].Mode==5 && parsed[2].Mode==4,"Bilibili XML times and modes, skip scripted content");
Assert(parsed.All(r=>!r.Text.Contains('\\')&&!r.Text.Contains('{')&&!r.Text.Contains("hash")),"inert ASS text and no author metadata");
using(var output=new MemoryStream())
{
    using(var compressor=new DeflateStream(output,CompressionMode.Compress,true)) compressor.Write(xml);
    Assert(TimedComments.Parse(output.ToArray()).SequenceEqual(parsed),"raw deflate transport");
}
try {
    TimedComments.Parse("""<!DOCTYPE i [ <!ENTITY a SYSTEM "file:///n"> ]><i><d p="3,1,25,1">&a;</d></i>"""u8.ToArray());
    throw new Exception("unsafe DTD accepted");
} catch(System.Xml.XmlException) { Assert(true,"XML document types prohibited"); }
var dan=TimedComments.Parse("""{"comments":[{"p":"1.123,1,16711680,UID","m":"字幕和弹幕"}]}"""u8.ToArray());
Assert(dan.Count==1 && dan[0].Color==16711680 && dan[0].Text=="字幕和弹幕","DandanPlay format");
var script=TimedComments.Compose(parsed,8,1920d/1080,blocked:"剧透");
Assert(script.Count==3 && script.Content.Contains(@"\move") && script.Content.Contains(@"\pos") && !script.Content.Contains("剧透"),"lane layout, deduplication and keyword filtering");
var flood=Enumerable.Range(1,1000).Select(i=>new TimedComment(5,"弹幕"+i,1,0xffffff)).ToList();
Assert(TimedComments.Compose(flood,7,2.39,0).Count==3 && TimedComments.Compose(flood,4,2.39).Count==0,"density limit and duration clipping");

var index=CommentProvider.ReadIndex("content");
var movies=Catalog.Load("content");
var charge=movies.Single(f=>f.Id=="charge");
var auto=CommentProvider.Find(index,charge,263);
var indexedFilms=CommentProvider.IndexedMovies(index,movies,CinemaIndex.ReadFeatures("content"));
Assert(index.Count>=32 && indexedFilms.Count==index.DistinctBy(row=>row.Id).Count(),"public comment collection uses catalog IDs and years");
Assert(CommentProvider.IndexedMovies(index,movies,[]).Count==23,"disabled online library hides external entries");
var bilingual=movies.Where(f=>f.Subtitles.Any(s=>CaptionChoice.IsDrivePath(s.Url))).ToArray();
Assert(bilingual.Length==14 && bilingual.Count(f=>f.Origin==Origin.Studio)==11 &&
       bilingual.All(f=>f.Subtitles.Count(s=>CaptionChoice.IsDrivePath(s.Url))==2),
    "local bilingual caption collection includes the three modern productions");
Assert(CommentProvider.IndexedMovies(index,[charge with {Origin=Origin.Personal},charge with {Year=2004}],[]).Count==0,"ignore private and mismatched index rows");
Assert(index.Count>=3 && auto.Any(x=>x.Cid==925448643 && x.SameLength(262.7)),"match known release and duration");
Assert(!auto[0].SameLength(283) && CommentProvider.Find(index,charge with { Year=1985 },263).Count==0 &&
    CommentProvider.Find(index,charge with { Origin=Origin.Personal },263).Count==0,"wrong cut, name collision and personal file isolation");
Assert(CommentProvider.ParseVideo("https://www.bilibili.com/video/BV1QG4y1u7Qi/?p=2&from=other")==("BV1QG4y1u7Qi",2) &&
    CommentProvider.ParseVideo("ep123456")==("ep123456",1),"canonical Bilibili IDs and explicit page");
foreach(var bad in new[]{"https://bilibili.com.example.net/video/BV1QG4y1u7Qi","www.bilibili.com","c:/film","BV1QG4y1u7Qi/evil","ep0"})
{
    try { CommentProvider.ParseVideo(bad);throw new Exception("accepted invalid reference"); }
    catch(InvalidDataException) { Assert(true,"reject invalid video link"); }
}
foreach(var bad in new[]{"https://127.0.0.1","https://localhost","https://site.org/?token=123","http://private.example.com","https://user:pass@site.org/"})
{
    try { CommentProvider.ApiRoot(bad);throw new Exception("accepted invalid service"); }
    catch(InvalidDataException) { Assert(true,"reject unsafe service address"); }
}
Assert(CommentProvider.ApiRoot("https://example.com/private/api/v2/").AbsoluteUri=="https://example.com/private/api/v2/","v2 service prefix");
using (var transport=new CommentFixture())
using (var client=new HttpClient(transport))
{
    var service=new CommentProvider(client);
    const string endpoint="https://movies.example.org/cinema/";
    var results=await service.SearchAsync(endpoint,"小城之春 & A",default);
    Assert(results.Count==1 && results[0].Number==4900000123 && results[0].Title=="小城之春","v2 episode with long string ID");
    var entries=await service.ReadEpisodeAsync(endpoint,results[0].Number,default);
    Assert(entries.Count==1 && entries[0].Seconds==18.25,"associated v2 pool parsed");
    Assert(transport.Calls.Count==2 && transport.Calls[0].AbsoluteUri==
        "https://movies.example.org/cinema/api/v2/search/episodes?anime="+Uri.EscapeDataString("小城之春 & A") &&
        transport.Calls[1].PathAndQuery=="/cinema/api/v2/comment/4900000123?withRelated=true&chConvert=0",
        "service prefix and associated pools, send title only");
    foreach(var term in new[]{@"C:\Films\private.mp4","https://media.example.org/video?sig=private","file:///E:/Film.mkv","../hidden",""})
    {
        try { await service.SearchAsync(endpoint,term,default);throw new Exception("private name leaked"); }
        catch(InvalidDataException){ Assert(true,"no requests for file paths or direct video links"); }
    }
    Assert(transport.Calls.Count==2,"no hidden remote fallback");
    var multi=await service.ResolveVideoAsync("https://www.bilibili.com/video/BV1QG4y1u7Qi/?p=2&token=test",default);
    Assert(multi.Cid==8222222222 && multi.Page==2 && transport.Calls.Last().Query=="?bvid=BV1QG4y1u7Qi","resolve page and drop URL tracking parameters");
    var episode=await service.ResolveVideoAsync("ep345",default);
    Assert(episode.Cid==7000000001 && episode.Duration==263,"match exact episode and convert milliseconds");
    Assert((await service.ReadBiliAsync(episode.Cid,default)).Count==0,"empty public pool");
    int before=transport.Calls.Count;
    try { await service.ReadBiliAsync(99,default);throw new Exception("expected denial"); }
    catch(InvalidDataException){ Assert(transport.Calls.Count==before+1,"respect denied requests without retries"); }
}

if(args.Contains("--bili"))
{
    using var http=Network.CreateClient();
    using var deadline=new CancellationTokenSource(TimeSpan.FromSeconds(40));
    var service=new CommentProvider(http);
    var info=await service.ResolveVideoAsync("BV1QG4y1u7Qi",deadline.Token);
    Assert(info.Cid==925448643 && info.SameLength(262.7),"public Bilibili video ID lookup");
    var live=await service.ReadBiliAsync(info.Cid,deadline.Token);
    var assembled=TimedComments.Compose(live,262.7,3840d/1608);
    Assert(assembled.Count>0 && live.Count>=assembled.Count,"public comments ready without login");
    Console.WriteLine($"public={live.Count} scheduled={assembled.Count} first={live[0].Seconds:F1} visibleAt12s={live.Count(c=>c.Seconds>=6 && c.Seconds<=12)}");
}

if (args.Contains("--native"))
{
    using var limit = new CancellationTokenSource(TimeSpan.FromSeconds(28));
    var root=Path.GetFullPath("artifacts/comments");
    Directory.CreateDirectory(root);
    string film=Path.GetFullPath("artifacts/engine/1080p-h264.mp4");
    string vtt=Path.Combine(root,"fixture.vtt");
    await File.WriteAllTextAsync(vtt,"WEBVTT\n\n00:00:00.000 --> 00:00:06.900\n测试字幕 · 下方保留\n\n");
    if (!File.Exists(film)) throw new FileNotFoundException("Run tools/engine-samples.ps1 before --native");
    await using var player=new MpvPlayer(0,headless:true);
    var failures=new System.Collections.Concurrent.ConcurrentQueue<string>();
    player.Error+=msg=>{ failures.Enqueue(msg); Console.WriteLine("engine error "+msg); };
    async Task Until(Func<bool> ready,string label)
    {
        while(!ready()) {
            if(failures.TryPeek(out var failure)) throw new InvalidDataException(label+" "+failure);
            await Task.Delay(10,limit.Token);
        }
        Assert(true,label);
    }
    async Task Snapshot(string name)
    {
        var path=Path.Combine(root,name+".png");
        if(File.Exists(path)) File.Delete(path);
        player.Screenshot(path);
        await Until(()=>File.Exists(path) && new FileInfo(path).Length>1024,name);
        await Task.Delay(125,limit.Token);
    }
    player.SetMuted(true);
    player.Load(film,3,true);
    await Until(()=>player.State.IsPaused && player.State.Width>0 && !player.State.IsLoading,"silent headless load");
    await Snapshot("raw");
    player.AddSubtitle(vtt);
    await Until(()=>player.State.Tracks.Any(t=>t.Type=="sub" && t.IsSelected),"primary CC");
    await Snapshot("caption");
    player.SetTimedComments(script.Content);
    await Until(()=>player.State.HasComments && player.State.Tracks.Count(t=>t.Type=="sub" && t.IsSelected)==1,"independent comment track plus caption");
    await Snapshot("combined");
    player.SelectSubtitle(0);
    await Until(()=>player.State.HasComments && !player.State.Tracks.Any(t=>t.Type=="sub" && t.IsSelected),"comment track stays visible with CC off");
    player.Seek(4.25,true);
    await Until(()=>Math.Abs(player.State.Position-4.25)<.06 && player.State.IsPaused,"comments seek while paused");
    await Snapshot("later");
    player.SetCommentDelay(30);
    await Task.Delay(150,limit.Token);
    await Snapshot("delayed");
    player.SetTimedComments(null);
    await Until(()=>!player.State.HasComments && player.State.Tracks.Count(t=>t.Type=="sub")==1,"comment track removed cleanly");
    Assert(await player.InstallTimedCommentsAsync(script.Content,0,limit.Token),"comment installation acknowledged");
    await Until(()=>player.State.HasComments,"comment track reloaded");
    player.AddWebVtt(await File.ReadAllBytesAsync(vtt,limit.Token));
    await Until(()=>player.State.HasComments && player.State.Tracks.Count(t=>t.Type=="sub")==2 &&
        player.State.Tracks.Any(t=>t.IsSelected && t.Title.Contains("随片字幕")),"HLS WebVTT and independent comments");
    Assert(player.State.Tracks.All(t=>!t.Title.Contains("WEBVTT")&&!t.Title.Contains("Dialogue:")),"no cues exposed as track labels");
    await Snapshot("vttplus");
    try { player.AddWebVtt("<html>"u8.ToArray());throw new InvalidDataException("bad track accepted"); }
    catch(InvalidDataException e) when(!e.Message.Contains("accepted")) { Assert(true,"reject invalid subtitle payload"); }
    try { await player.InstallTimedCommentsAsync(script.Content,0,new CancellationToken(true));throw new Exception("canceled command accepted"); }
    catch(OperationCanceledException) {Assert(true,"canceled comment change does not replace a valid track");}
    Assert(await player.InstallTimedCommentsAsync(null,0,limit.Token),"comment removal acknowledged");
    await Until(()=>!player.State.HasComments && player.State.Tracks.Any(t=>t.IsSelected && t.Title.Contains("随片字幕")),"CC survives disabling comments");
    await Snapshot("vttalone");
    Assert(await player.InstallTimedCommentsAsync(script.Content,0,limit.Token),"comment reattach after caption selection");
    player.Load(film,2,true);
    await Until(()=>!player.State.IsLoading && !player.State.HasComments && Math.Abs(player.State.Position-2)<.08,"new route has no stale overlay");
}
if(args.Contains("--demo"))
{
    // Bundled CC-BY film and newly written example messages. No request to a
    // third-party service is made and no viewer's messages are redistributed.
    using var until=new CancellationTokenSource(TimeSpan.FromSeconds(25));
    var path=Path.GetFullPath("artifacts/comments/dailydweebs-demo.png");
    Directory.CreateDirectory(Path.GetDirectoryName(path)!);
    if(File.Exists(path)) path=Path.ChangeExtension(path,Guid.NewGuid().ToString("N")+".png");
    await using var player=new MpvPlayer(0,headless:true);
    player.SetMuted(true);
    player.Load(Path.GetFullPath("content/videos/dailydweebs.mp4"),10.875,true);
    while(!player.State.IsPaused || player.State.IsLoading || player.State.Width==0)
        await Task.Delay(10,until.Token);
    Assert(player.State.IsPaused && player.State.Width==1920 && Math.Abs(player.State.Position-10.875)<.1,"offline clip positioned at caption");
    player.AddSubtitle(Path.GetFullPath("content/subtitles/dailydweebs.zh.vtt"));
    while(!player.State.Tracks.Any(t=>t.Type=="sub" && t.IsSelected)) await Task.Delay(10,until.Token);
    var scriptDemo=TimedComments.Compose([
        new(6.4,"小家伙，慢点吃",1,0xfff8eb),
        new(7.1,"听见那声亲亲了吗",1,0xffd392),
        new(8.7,"今天也要开心！",1,0xffffff),
        new(9.2,"我家那只也这样",1,0xccffef)
    ],61,16d/9,1,94);
    Assert(await player.InstallTimedCommentsAsync(scriptDemo.Content,0,until.Token),"offline comments on secondary track");
    while(!player.State.HasComments) await Task.Delay(10,until.Token);
    await Task.Delay(180,until.Token);
    player.Screenshot(path);
    while(!File.Exists(path) || new FileInfo(path).Length<1024) await Task.Delay(20,until.Token);
    await Task.Delay(240,until.Token);
    Console.WriteLine("demo "+Path.GetFileName(path));
}
Console.WriteLine($"{n} checks passed");

sealed class CommentFixture:HttpMessageHandler
{
    public readonly List<Uri> Calls=[];
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage message,CancellationToken cancellation)
    {
        cancellation.ThrowIfCancellationRequested();
        var uri=message.RequestUri??throw new Exception("missing URI");
        if (message.Method!=HttpMethod.Get || message.Headers.Authorization!=null || message.Headers.Contains("Cookie"))
            throw new Exception("unexpected request");
        Calls.Add(uri);
        string body=uri.AbsolutePath switch
        {
            "/cinema/api/v2/search/episodes" => """{"animes":[{"animeTitle":"小城之春","episodes":[{"episodeTitle":"正片","episodeId":"4900000123"},{"episodeId":-1}]}]}""",
            "/cinema/api/v2/comment/4900000123" => """{"comments":[{"p":"18.25,1,16777215,unneeded","m":"测试"}]}""",
            "/x/web-interface/view" => """{"code":0,"data":{"title":"第一章","pages":[{"page":1,"cid":22222,"duration":20},{"page":2,"cid":8222222222,"duration":263}]}}""",
            "/pgc/view/web/season" => """{"code":0,"result":{"title":"第一章","episodes":[{"id":123,"cid":1111,"duration":15000},{"id":345,"cid":7000000001,"duration":262728}]}}""",
            "/x/v1/dm/list.so" => "<i></i>",
            _=>throw new Exception("unexpected query")
        };
        return Task.FromResult(new HttpResponseMessage(uri.Query=="?oid=99"?System.Net.HttpStatusCode.PreconditionFailed:System.Net.HttpStatusCode.OK)
            {Content=new StringContent(body,Encoding.UTF8)});
    }
}
