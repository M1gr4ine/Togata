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
Assert(movies.Count(f=>f.Subtitles.Any(s=>CaptionChoice.IsDrivePath(s.Url)))==11,"local caption collection");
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
Console.WriteLine($"{n} checks passed");
