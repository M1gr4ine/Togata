using Togata.Core;
using Togata.Providers;
using System.Diagnostics;
using System.Net;
using System.Text;

int passed = 0;
void Check(bool condition, string label)
{
    if (!condition) throw new Exception("FAILED " + label);
    Console.WriteLine("ok " + label);
    passed++;
}

if(args is ["--bt-scan"])
{
    await BtChecks.Scan(Path.GetFullPath("content"));
    return;
}
if(args is ["--bt-directory"])
{
    await BtChecks.Run(Path.GetFullPath("content"),Check,true);
    return;
}
if(args is ["--bt-verification"])
{
    BtVerificationChecks.Run(Path.GetFullPath("content"),Check);
    return;
}
await Mp4Checks.Run(Check);
await QualityChecks.Run(Check);
GradeFilterChecks.Run(Check);
await SiteChecks.Run(Check);
await Togata.App.PlayerPane.RunQualityChecks(Check);
Togata.App.MainWindow.CheckFullscreen(Check);
var folder = Path.GetFullPath("content");
var list = Catalog.Load(folder);
BtVerificationChecks.Run(folder,Check);
StationChecks.Run(folder,list,Check);
await BtChecks.Run(folder,Check,false);
foreach(var (label,count) in new[]{("4K",78),("2K",27),("1080p",224),("720p",16)})
{
    var mode=QualityPolicy.ShelfGrade(label)!.Value;
    var shelf=list.Where(f=>QualityPolicy.ShelfRoute(f,mode,f.Sources)!=null).ToList();
    Check(shelf.Count==count && mode.Title()==label && shelf.DistinctBy(f=>f.Id).Count()==count,$"exact {label} catalogue shelf count");
    Check(shelf.All(f=>QualityPolicy.ShelfRoute(f,mode,MovieSource.RankFor(f.Sources,mode)) is { } line &&
        line.KnownSize && line.Quality==label && f.Sources.Contains(line) && Catalog.SameCut(f.DurationSeconds,line.DurationSeconds)),
        $"each {label} card can open a measured source from its own edition");
}
Check(QualityPolicy.ShelfGrade("全部")==null && QualityPolicy.ShelfGrade("短片")==null,
    "ordinary shelves release the temporary quality choice");
var rules = Imports.Rules(File.ReadAllText(Path.Combine(folder,"sources.json")));
var features=CinemaIndex.ReadFeatures(folder);
Console.WriteLine($"featured={features.Count} studio/classics={list.Count} rules={rules.Count}");
Check(features.Count>=1500 && features.All(f=>f.Indexed && f.Sources.Length==0 && f.Year>0 && f.Poster.Length>0),
    "featured catalogue is metadata only");
Check(features.GroupBy(f=>f.Identity).All(g=>g.Count()==1) && features.GroupBy(f=>f.Id).All(g=>g.Count()==1),"unique catalogue identities");
Check(rules.Count==11 && rules.All(r=>r.Url.StartsWith("https://") && r.Id==Links.Hash(r.Url)) &&
    rules.Single(r=>r.FeatureOnly).Name=="芒果资源","eleven HTTPS rules including feature-length station");
var sites=SiteIndex.Load(folder,rules);
Check(rules.Where(r=>r.Recommended).Select(r=>r.Name).SequenceEqual(["非凡资源","魔都资源","索尼资源","闪电资源","鸭鸭资源","芒果资源"]),
    "recommended selection covers three live search providers and all three directories");
var directory=sites.Browse(rules,features);
Check(rules.Count(r=>r.DirectoryOnly)==3 && rules.Where(r=>r.DirectoryOnly).Select(sites.Count).SequenceEqual([4752,3067,2713])
    && directory.Count==10180 && directory.All(f=>f.Indexed && f.Sources.Length==0),"complete normalized offline search index, no stored media links");
Check(directory.Count(f=>f.Poster.Length>0)==10098 && directory.Single(f=>f.Title=="星际穿越" && f.Year==2014).Poster.Length>0 &&
    directory.Select(f=>f.Identity).Distinct().Count()==directory.Count,"local cover matches by exact title and year");
Check(directory.Count(f=>f.Year>=2024)==4605 && directory.Concat(features).DistinctBy(f=>f.Identity).Count()==11149,
    "count recent titles and the union with featured movies by normalized name and year");
var stationFilms=Catalog.ReadNasa(folder);
Check(stationFilms.Count==28 && stationFilms.SelectMany(f=>f.Sources).Count()==51 &&
    stationFilms.All(f=>f.Poster.Length>0 && f.Sources.Any(s=>s.Rank==2160) && f.Sources.All(s=>s.Provider==Catalog.Nasa.Id && Catalog.AllowsCache(s))
        && f.Subtitles.Any(s=>s.Language=="en" && CaptionChoice.Trusted(f,s,stationFilms))) &&
    !list.Any(f=>stationFilms.Any(n=>f.Identity==n.Identity)),"optional NASA station has independent measured media, art and trusted English captions");
var lead=features.First(f=>f.Title=="流浪地球2");
Check(lead.Year==2023 && lead.Backdrop.StartsWith("https://") && lead.Genres.Contains("科幻"),"feature art and year");
Check(CinemaIndex.InPeriod(1997,"90 年代") && !CinemaIndex.InPeriod(2000,"90 年代")
    && CinemaIndex.InRegion("中国香港","华语") && CinemaIndex.InRegion("法国","欧美")
    && !CinemaIndex.InRegion("日本","欧美") && CinemaIndex.InRegion("新加坡","其他"),"region and period filters");
Check(!CinemaIndex.SameTitle(lead with {Year=0},lead) && !CinemaIndex.SameTitle(lead with {Year=2019},lead)
    && !CinemaIndex.SameTitle(lead with {Title="流浪地球",OriginalTitle=""},lead)
    && CinemaIndex.SameTitle(lead with{Title=lead.OriginalTitle,OriginalTitle=""},lead),"same year and exact title/alias");
var alternate=lead with {Id="online:alternate",Backdrop="",Poster="",Indexed=false,DurationSeconds=6030,
    Description=new string('测',400),Sources=[new(){Url="https://test.example.org/video.m3u8",DurationSeconds=6030,Verified=true}]};
var indexed=lead with {Sources=[new(){Url="https://test.example.org/unchecked.m3u8"}]};
var fused=Catalog.Merge([alternate,indexed]).Single();
Check(fused.Id==lead.Id && fused.Backdrop==lead.Backdrop && fused.Description==lead.Description && !fused.Indexed
    && fused.Sources.Single().Verified && !Catalog.SameCut(fused.DurationSeconds,fused.Sources[0].DurationSeconds),
    "preserve feature identity, runtime and art, do not promote untested links");
Check(CinemaIndex.Enrich(lead,[alternate with{Year=0}]).Indexed && CinemaIndex.Enrich(lead,[alternate with{Year=1989}]).Indexed
    && CinemaIndex.Enrich(lead,[alternate with{Sources=indexed.Sources}]).Indexed,"reject unverified and unknown-year merges");
Check(lead.Identity!=(lead with{Title="其他影片"}).Identity && (lead with{Title="改名"}).SearchKey.Contains("改名"),
    "immutable record copy recomputes derived keys");
Check(features.Where(FilmSearch.Matcher("Interstellar 2014")).Any(f=>f.Title=="星际穿越")
    && features.Where(FilmSearch.Matcher("诺兰")).Any(f=>f.Title=="星际穿越"),"featured bilingual and director lookup");
var privateTerms=new[]{@"C:\private\a.mp4","C:/private/a.mp4","//server/影片",@"""D:\dir name\film.mkv""","https://example.org/movie?key=private","www.example.org/a","file:///C:/folder","../local/movie","magnet:?xt=abc"};
Check(privateTerms.All(x=>!FilmSearch.IsSearchTerm(x)) && FilmSearch.IsSearchTerm("星际穿越 2014")
    && !Links.IsMovieFile("//server/share/file.mp4"),"never search URLs, shares or paths");
var edge=Imports.Playlist("#EXTINF:0,"+new string('a',249)+"🍿b\nhttps://video.example.org/example.mp4").Single();
Check(edge.Title.Length==249 && edge.SearchKey.Length>0 && Display.Key("\uD800画面")=="画面" && Display.Key("𠮷")=="𠮷",
    "Unicode safe playlist title boundary");
var library=new Profile {Custom=[new("Example","https://example.org/api/")]};
var inProgress=lead with{Indexed=false,Sources=alternate.Sources};
library.Toggle(inProgress);
library.Record(inProgress,lead.DurationSeconds-220,lead.DurationSeconds,false);
Check(library.Watchlist.Single().Indexed && library.Watchlist.Single().Sources.Length==0 && library.History.First().Movie.Indexed
    && library.Find(lead)?.Resume==lead.DurationSeconds-220,"revalidate saved community titles, preserve progress");
var rnd=new Random(72);
Check(Showtime.Left(lead,library)==220 && Showtime.Pick([lead],library,5,new HashSet<string>(),rnd)==lead
    && Showtime.Pick([lead],library,3,new HashSet<string>(),rnd)==null,"use remaining time for recommendations");
Check(Showtime.Pick([lead],library,0,new HashSet<string>{lead.Identity},rnd)==null,"do not deal a recommendation twice");
library.Record(lead,lead.DurationSeconds,lead.DurationSeconds,true);
Check(Showtime.Pick([lead],library,5,new HashSet<string>(),rnd)==null
    && Showtime.Pick([lead,features[0]],library,0,new HashSet<string>(),rnd)==features[0],"completed titles are not unfinished");
var watchDraw=new WatchlistDraw();
var savedOnly=new Profile {Imports=[lead]};
Check(watchDraw.Next(savedOnly,0,_=>true,rnd)==(null,0),"empty watchlist never draws from imports or catalogue");
savedOnly.Watchlist.AddRange(features.Take(3));
savedOnly.Watchlist.Add(features[0]);
var picks=Enumerable.Range(0,6).Select(_=>watchDraw.Next(savedOnly,0,_=>true,rnd)).ToArray();
Check(picks.All(p=>p.Count==3 && p.Film!=null && savedOnly.IsSaved(p.Film)) &&
    picks.Chunk(3).All(batch=>batch.Distinct().Count()==3) && picks[2]!=picks[3],
    "watchlist shuffle deduplicates saved films and avoids immediate repeats across rounds");
savedOnly.Watchlist.Clear();
savedOnly.Toggle(inProgress);
savedOnly.Record(inProgress,lead.DurationSeconds-220,lead.DurationSeconds,false);
Check(watchDraw.Next(savedOnly,3,_=>true,rnd).Count==0 && watchDraw.Next(savedOnly,5,_=>true,rnd).Film?.Identity==lead.Identity &&
    watchDraw.Next(savedOnly,0,_=>false,rnd).Count==0,"watchlist draws follow progress, filtering and live changes");
var timingProfile=new Profile();
foreach(var film in features.Take(300)) timingProfile.Record(film,10,7200,false);
var clock=Stopwatch.StartNew();
for(int i=0;i<20;i++) _=Showtime.Pick(features,timingProfile,120,new HashSet<string>(),rnd);
Console.WriteLine($"picker · {features.Count} features / 300 progress / mean {clock.Elapsed.TotalMilliseconds/20:F2} ms");
var matchFast=FilmSearch.Matcher("电影");
_=features.Count(matchFast);
clock.Restart();
for (int i=0;i<80;i++) _=features.Count(matchFast);
Console.WriteLine($"metadata match · warm mean {clock.Elapsed.TotalMilliseconds/80:F3} ms");
Check(list.Count >= 30 && list.All(m => m.Sources.Length > 0 && !string.IsNullOrEmpty(m.Title)), "catalogue");
Check(list.Any(f => f.Sources.Any(s => s.Local && File.Exists(s.Url))), "bundled offline film");
Check(list.Any(f => f.Badge == "4K") && Display.Resolution(1920,804) == "1920×804", "cinemascope");
Check(list.Any(f => f.Subtitles.Any(s => File.Exists(s.Url))), "local Chinese subtitles");
Check(list.Where(x => x.Origin == Origin.Studio).All(f => File.Exists(f.Poster) && File.Exists(f.Backdrop)), "studio artwork");
Check(list.Any(f => FilmSearch.Matches(f,"福尔摩斯二世")) && list.Any(f => FilmSearch.Matches(f,"spring")), "bilingual titles");
Check(Imports.Rules("""{"sources":[{"name":"A","url":"file:///d:/example"},{"name":"B","url":"https://api.example.org/movie"},{"name":"B","url":"https://api.example.org/movie"}]}""").Count==1, "rule validation and dedup");
Check(Imports.Playlist("#EXTM3U\n#EXTINF:1,测试片\nhttps://video.example.org/1.mp4\nfile:///C:/bad").Single().Title=="测试片", "m3u import");
Check(Imports.Playlist("""[{"title":"甲","url":"https://video.example.org/x.m3u8"},{"title":"乙","url":"javascript:bad"}]""").Count==1, "json import");
Check(Links.IsPublicWeb("https://archive.org/file") && !Links.IsPublicWeb("http://192.168.0.3/home") &&
      !Links.IsPublicWeb("http://[::ffff:127.0.0.1]/") && !Links.IsPublicWeb("https://user@example.org/x") &&
      !Links.IsPublicWeb("https://a.local/") && !Links.IsPublicWeb("http://169.254.169.254") &&
      !Links.IsPublicWeb("https://127.1/x") && !Links.IsPublicWeb("http://10.0.0.1/"), "public URI guard");
var m = list.First(x=>x.Id=="charge");
Check(MovieSource.RankFor(m.Sources,QualityMode.Highest).First().Width==3840, "highest resolution");
Check(MovieSource.RankFor(m.Sources,QualityMode.Hd).First().Height==1080, "HD cinemascope");
Check(!FilmSearch.HasVideoHeader("1234ftypM4A "u8) && FilmSearch.HasVideoHeader("1234ftypisom"u8), "exclude MP4 audio");
Check(MovieSource.RankFor(m.Sources,QualityMode.Economy).First().Height==720, "economy selection");
var other = m with { Id="second", Sources = [ new() {Url = "https://other.example.com/a.mp4"} ] };
var remake = m with { Year = 2001, Id = "remake" };
Check(Catalog.Merge([m,other,remake]).Count == 2 && Catalog.Merge([m,other]).Single().Sources.Length==m.Sources.Length+1, "same film, different release");
Check(FilmSearch.Matches(m,"充能（2022）") && !FilmSearch.Matches(m,"充能 2021") &&
      FilmSearch.SplitTitle("2046").Title=="2046" && FilmSearch.SplitTitle("银翼杀手 2049").Year==0, "year qualifier");
Film Version(int seconds) => new Film { Id="online:spring",Title="小城之春",Year=2002,Origin=Origin.Community,DurationSeconds=seconds,
    Sources=[new() {Url=$"https://example.org/{seconds}.m3u8",DurationSeconds=seconds,Verified=true}] };
var multiple=Catalog.Merge([Version(5663),Version(6776),Version(6786)]).Single();
Check(multiple.DurationSeconds>=6776 && multiple.Sources.Count(x=>Catalog.SameCut(x.DurationSeconds,multiple.DurationSeconds))==2,
    "alternate cut cannot dominate the matching copies");
var profile = new Profile();
Check(profile.Toggle(m) && profile.IsSaved(other) && !profile.Toggle(other), "watchlist identity");
profile.Record(m,10,100,false);
Check(profile.Find(other)?.Resume==10, "resume");
profile.Record(m,99,100,false);
Check(profile.Find(m)?.Finished==true && profile.Find(m)!.Resume==0, "completed");
var extended=m with { Sources=[..m.Sources, new() {Provider="additional",Verified=true,Url="https://example.org/x.m3u8"},
    new() {Provider="additional",Verified=true,Url="http://localhost/demo.mp4"}] };
profile.Toggle(extended);
profile.Rebind(list);
Check(profile.Watchlist.Single().Sources.Length==m.Sources.Length+1 && profile.Watchlist.Single().Sources.Last().IsHls,
    "relocate built-in files, retain verified public routes only");
profile.AddQuery("https://untrusted.example.com/a?secret=1");
Check(profile.Queries.Count==0, "stream address is not a search query");
var store = new ProfileFile(Path.GetFullPath(Path.Combine("artifacts","specs",Guid.NewGuid().ToString("N"))));
var mark=FrameMark.Create(m,33.2,m.DurationSeconds,DateTimeOffset.Now);
Check(mark.Valid && !mark.Ready(store.Folder) && !(mark with{Name="../abc.png"}).Valid && !library.Mark(mark with{Name="C:/x.png"}),
    "frame file markers limited to generated names");
Check(mark.Find([m])==m && mark.Find([m with{DurationSeconds=m.DurationSeconds*4}])==null &&
    mark.Find([m with{Year=1982}])==null,"frame mark links only to same release and cut");
var privacy=new Profile {Remember=false};
Check(!privacy.Mark(mark) && privacy.Frames.Count==0 && library.Mark(mark) && !library.Mark(mark),"frame markers honor history preference and deduplicate");
Directory.CreateDirectory(store.Folder);
File.WriteAllText(Path.Combine(store.Folder,"library.json"),"""{"online":true,"disabled":["inactive"]}""");
Check(store.Load().SelectedSites==null && store.LoadedExisting,"legacy site selection is offered first");
store.Save(new Profile());
Check(store.Load().SelectedSites==null && !store.LoadedExisting,"dismissing a fresh picker does not enable legacy defaults");
var still=Directory.EnumerateFiles(Path.Combine(folder,"images"),"*.png",SearchOption.AllDirectories).First();
File.Copy(still,mark.PathIn(store.Folder));
Check(mark.Ready(store.Folder),"wait for completed PNG");
using (var incomplete=File.OpenWrite(mark.PathIn(store.Folder))) incomplete.SetLength(incomplete.Length-5);
Check(!mark.Ready(store.Folder),"incomplete PNG not accepted");
store.Save(library);
Check(store.Load().Frames.Single()==mark,"frame mark survives restart");
Check(store.Load().Custom.Single().Id==library.Custom.Single().Id && store.Load().History.Single().Movie.Sources.Length==0,
    "custom provider and metadata-only profile round trip");
store.Save(profile);
Check(store.Load().History.Single().Movie.Title==m.Title, "profile round trip");
foreach(var look in new[]{"editorial","dusk","poster","weekend"})
{
    profile.Appearance=look;
    store.Save(profile);
    Check(store.Load().Appearance==look,"saved desktop theme "+look);
}
profile.Appearance="material";
store.Save(profile);
Check(store.Load().Appearance=="material","material preference survives restart");
foreach(var old in new[]{"glass","paper","unknown"})
{
    var path=Path.Combine(store.Folder,"library.json");
    File.WriteAllText(path,File.ReadAllText(path).Replace("\"material\"",$"\"{old}\""));
    var migrated=store.Load();
    Check(migrated.Appearance=="editorial" && migrated.History.Single().Movie.Title==m.Title,
        "older theme falls back without discarding history "+old);
    store.Save(profile);
}
File.WriteAllText(Path.Combine(store.Folder, "library.json"),"{broken");
Check(store.Load().History.Count==0 && Directory.GetFiles(store.Folder,"*.bak").Length==1, "corrupt profile backup");
File.WriteAllText(Path.Combine(store.Folder, "library.json"),"""{"history":[null]}""");
Check(store.Load().History.Count==0 && Directory.GetFiles(store.Folder,"*.bak").Length==2, "null nested record backup");

// Hold the first disk write, issue many snapshots while the disk is busy, and
// verify that a later clear cannot be undone by a stale completion.
using (var writing=new ManualResetEventSlim())
using (var release=new ManualResetEventSlim())
{
    var seen=new List<Profile>();
    var failures=new List<Exception>();
    var writer=new ProfileWriter(p=>
    {
        seen.Add(p);
        if (seen.Count==1)
        {
            writing.Set();
            if (!release.Wait(TimeSpan.FromSeconds(5))) throw new TimeoutException("stuck writer");
        }
        store.Save(p);
    }, failures.Add);
    var data=new Profile{History=[..profile.History],Queries=["电影"],Custom=[..library.Custom],
        Frames=[mark],Disabled=["hidden"],SelectedSites=["visible"],Watchlist=[m],Imports=[m],Volume=34};
    Task firstWrite=writer.SaveAsync(data);
    Check(writing.Wait(TimeSpan.FromSeconds(5)) && !firstWrite.IsCompleted, "save releases caller before storage completes");
    data.Queries.Clear();data.Custom.Clear();data.History.Clear();data.Frames.Clear();
    data.Disabled.Clear();data.SelectedSites.Clear();data.Watchlist.Clear();data.Imports.Clear();
    for(int n=0;n<100;n++) { data.Volume=n; _=writer.SaveAsync(data); }
    var lastWrite=writer.SaveAsync(data);
    data.Volume=27;
    release.Set();
    await Task.WhenAll(firstWrite,lastWrite).WaitAsync(TimeSpan.FromSeconds(10));
    var initial=seen[0];
    Check(initial.Volume==34 && initial.Queries.Count==1 && initial.History.Count==1 &&
        initial.Frames.Count==1 && initial.Custom.Count==1 && initial.Disabled.Count==1 &&
        initial.SelectedSites!.SetEquals(["visible"]) && initial.Watchlist.Count==1 && initial.Imports.Count==1,
        "save snapshots isolate every mutable collection");
    var last=store.Load();
    Check(seen.Count==2 && last.Volume==99 && last.History.Count==0 && last.Queries.Count==0 &&
        last.Frames.Count==0 && failures.Count==0,"writer coalesces pending updates and flushes latest clear");
    int attempts=0;
    var retry=new ProfileWriter(p=>{ if (++attempts==1) throw new IOException(); store.Save(p); },failures.Add);
    await retry.SaveAsync(data);
    await retry.SaveAsync(data);
    Check(failures.Count==1 && store.Load().Volume==27,"failed background save permits later retry");
}

var fake = new FilmSearch(new HttpClient(new Fixture()), (url, ct) =>
    url.Contains("invalid") ? Task.FromException<CheckResult>(new InvalidDataException()) : Task.FromResult(new CheckResult(1920,800,5622,80)));
List<Film> hits = [];
var fixtureRule=new SourceRule("mock","https://api.example.org/vod");
var mockSeed=new Film{Id="feature:test",Title="远山",Year=2000,Indexed=true,Origin=Origin.Community,DurationSeconds=5622};
var fromSeed=new List<Film>();
await foreach(var hit in fake.ResolveAsync(mockSeed,[fixtureRule])) fromSeed.Add(hit);
Check(fromSeed.Count==1 && fromSeed.Single().Sources.Single().Verified && fromSeed.Single().Id==mockSeed.Id &&
    !fromSeed.Single().Indexed,"online title resolves only to verified streams");
var noQueries=new CountingFixture();
var privateSearch=new FilmSearch(new HttpClient(noQueries),(url,ct)=>throw new InvalidOperationException());
foreach (var term in privateTerms)
    await foreach (var item in privateSearch.SearchAsync(term,[fixtureRule],true)) throw new Exception("private query");
Check(noQueries.Requests==0,"no provider requests for private input");
await foreach (var page in fake.SearchAsync("远山",[new("mock","https://api.example.org/vod")], false))
    if (page.Movie != null) hits.Add(page.Movie);
Check(hits.Count==1 && hits[0].DurationSeconds==5622 && hits[0].Sources.Single().Verified, "only verified matching full movies");
int probes=0;
var slow=new FilmSearch(new HttpClient(new Fixture()),async (url,ct)=>
{
    Interlocked.Increment(ref probes);
    if (url.EndsWith("/1.m3u8") || url.EndsWith("/2.m3u8")) await Task.Delay(4000,ct);
    return new CheckResult(1920,1080,5622,20);
});
var sw=Stopwatch.StartNew();
await foreach(var page in slow.SearchAsync("雨 1948",[new("mock","https://api.example.org/vod")],false))
{
    if (page.Movie==null) continue;
    Check(page.Movie.Year==1948 && page.Movie.Sources[0].Url.EndsWith("/3.m3u8") && sw.ElapsedMilliseconds<2500,
        "two slow routes do not block the third");
    break;
}
Check(probes==3,"only requested year is probed");
var verified=new FilmSearch(new HttpClient(new Fixture()),(url,ct)=>
{
    Interlocked.Increment(ref probes);
    return Task.FromResult(new CheckResult(1920,1080,5622,20));
});
async Task<int> Repeat()
{
    int n=0;
    await foreach(var page in verified.SearchAsync("远山 2000",[new("mock","https://api.example.org/vod")],false))
        if (page.Movie!=null) n++;
    return n;
}
Check(await Repeat()==1 && await Repeat()==1 && probes==4,"reuse recently validated result");
verified.Forget("https://pub.example.org/1.m3u8");
Check(await Repeat()==1 && probes==5,"failed routes rechecked");
verified.Reset();
Check(await Repeat()==1 && probes==6,"manual reload rechecks");
using var cancel = new CancellationTokenSource();
cancel.Cancel();
try
{
    await foreach (var item in fake.SearchAsync("test",rules, true, cancel.Token)) { }
    Check(false,"cancel");
}
catch(OperationCanceledException) { Check(true,"cancel"); }

if (args.Contains("--live"))
{
    using var http = Network.CreateClient();
    foreach (var rule in rules.Append(new SourceRule("Archive","archive")))
    {
        var timer = Stopwatch.StartNew();
        try
        {
            var q = args.Length > 1 ? args[1] : "小城之春";
            var films = rule.Url=="archive" ? await new OpenFilmProvider(http).SearchAsync(q) : await sites.SearchAsync(http,rule,q,0,default);
            Console.WriteLine($"{rule.Name} {timer.ElapsedMilliseconds}ms " +
                string.Join(" | ", films.Take(5).Select(f => $"{f.Title} ({f.Year}) {f.Sources.Count}x {new Uri(f.Sources[0].Url).Host}")));
        }
        catch(Exception e){ Console.WriteLine(rule.Name+" "+e.GetBaseException().Message); }
    }
}
{
    var routing=new WarmSelection();
    var a=new MovieSource {Url="a",Width=1920,Height=1080,Verified=true,StartupMs=150};
    var b=a with {Url="b",StartupMs=40};
    var uhd=b with {Url="u",Width=3840,Height=1608,StartupMs=210};
    MovieSource First(long time,params MovieSource[] items)=>MovieSource.RankFor(items,QualityMode.Highest,x=>routing.Priority(x,time)).First();
    Check(routing.TryBegin("a",100) && !routing.TryBegin("a",110),"skip duplicate preheat");
    Check(First(200,a,b)==a,"retain active start against faster equal resolution metadata");
    Check(First(200,a,b,uhd)==uhd,"prefer better quality despite a warm lower-quality option");
    Check(routing.TryBegin("u",200),"switch to 4K");
    routing.Reject("a",201);
    Check(routing.Priority("u",202)==1 && routing.Priority("a",202)==0,"stale failures do not affect new focus");
    routing.Reject("u",203);
    Check(!routing.TryBegin("u",204) && First(204,a,uhd)==uhd,"temporary warmup failure does not hide the only 4K line");
    Check(routing.TryBegin("b",205),"warm another eligible video");
    routing.Reject("b",301);
    Check(First(555,a,b)==a && First(26000,a,b)==b,"avoid failed equal-quality line, allow retry after cooldown");
    Check(routing.TryBegin("b",26001) && routing.TryBegin("b",91002),"warmth expires");
    routing.Cancel();
    Check(routing.Priority("b",91003)==0,"cancellation clears readiness");
}
Console.WriteLine($"{passed} passed");

sealed class CountingFixture : HttpMessageHandler
{
    public int Requests;
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken token)
    { Interlocked.Increment(ref Requests); return Task.FromResult(new HttpResponseMessage(HttpStatusCode.BadRequest)); }
}

sealed class Fixture : HttpMessageHandler
{
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        var json = """
        {"code":1,"list":[
          {"vod_id":2,"vod_name":"远山","vod_year":"2000","vod_play_url":"正片$https://pub.example.org/1.m3u8"},
          {"vod_id":3,"vod_name":"远山","vod_year":"2026","vod_play_url":"正片$https://pub.example.org/invalid.m3u8"},
          {"vod_id":4,"vod_name":"完全无关","vod_year":"2026","vod_play_url":"正片$https://pub.example.org/x.m3u8"},
          {"vod_id":5,"vod_name":"雨","vod_year":"1948","vod_play_from":"a$$$b$$$c","vod_play_url":"正片$https://pub.example.org/1.m3u8$$$正片$https://pub.example.org/2.m3u8$$$正片$https://pub.example.org/3.m3u8"},
          {"vod_id":6,"vod_name":"雨","vod_year":"2003","vod_play_url":"正片$https://pub.example.org/new.m3u8"}
        ]}
        """;
        return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) {Content = new StringContent(json,Encoding.UTF8,"application/json")});
    }
}
