using System.Collections.Concurrent;
using System.Net;
using System.Net.Http.Headers;
using Togata.Core;

const string Host = "https://image.tmdb.org/t/p/";
const string A = Host + "w342/Atlas.jpg", B = Host + "w342/Branch.jpg", C = Host + "w1280/Cloud.jpg";
string root = Path.Combine(AppContext.BaseDirectory, "fixture-" + Guid.NewGuid().ToString("N"));
var clock = new ManualClock();
var decoderWidths = new ConcurrentQueue<int>();
var http = new MockImages();
using var client = new HttpClient(http);
int passed = 0;
void Check(bool ok, string label)
{
    if (!ok) throw new Exception("FAILED " + label);
    Console.WriteLine("ok " + label);
    passed++;
}
PosterFrame<string>? Decode(byte[] bytes, int width)
{
    decoderWidths.Enqueue(width);
    if (bytes.Length != 4 || bytes[0] != 42) return null;
    return new PosterFrame<string>(width.ToString(), 2000, 100);
}
PosterCache<string> Cache(long disk = 1000, long memory = 1000, string[]? approved = null,
    Func<byte[], int, PosterFrame<string>?>? decode = null, SiteIndex? bundled = null) =>
    new(client, root, approved ?? [A, B, C], decode ?? Decode,
        (_, _) => Task.FromResult<byte[]?>(null), Console.WriteLine, disk, memory, clock, bundled);
string[] Files() => Directory.Exists(Path.Combine(root, "posters-v1"))
    ? Directory.GetFiles(Path.Combine(root, "posters-v1")) : [];
Task WaitFor(Task t) => t.WaitAsync(TimeSpan.FromSeconds(5));

var listing = new BtListing("测试影片","Example",2024,"tt15239678",
    "https://rutor.info/torrent/123/movie","2160p","Rutor",DurationSeconds:7200);
var title = new BtTitle("测试影片","Example",2024,[listing]);
var goodFilm = new Film {Title="测试影片",OriginalTitle="Example",Year=2024,
    DurationSeconds=7200,Origin=Origin.Classics,Poster=A};
var posters = new BtPosters([goodFilm]);
string service = "https://images.metahub.space/poster/medium/tt15239678/img";
Check(posters.LibraryPoster(title)==A && BtPosters.ServicePoster(title)==service &&
    BtPosters.IsServicePoster(service), "BT poster selects matching library image and constructs a fixed service URL");
Check(BtPosters.ServicePoster(new BtTitle(title.Title,title.OriginalTitle,title.Year,
    [listing,listing with {Imdb="tt15398776"}]))==null &&
    BtPosters.ServicePoster(new BtTitle(title.Title,title.OriginalTitle,title.Year,
    [listing with {Imdb="tt15239678/other"}]))==null &&
    !BtPosters.IsServicePoster(service+"?x=1") &&
    !BtPosters.IsServicePoster(service.Replace("images.metahub.space","images.metahub.space.example.org")) &&
    !BtPosters.IsServicePoster(service.Replace("https:","http:")),
    "BT poster rejects conflicting IDs and noncanonical service URLs");
Check(new BtPosters([goodFilm with {DurationSeconds=8000}]).LibraryPoster(title)==null &&
    new BtPosters([goodFilm,goodFilm with {Title="不同译名"}]).LibraryPoster(title)==null &&
    new BtPosters([goodFilm with {Origin=Origin.Personal}]).LibraryPoster(title)==null,
    "BT poster refuses conflicting cuts, ambiguous identity and personal media");
var serviceCache=Cache();
await serviceCache.Get(service,168);
Check(Files().Length==1 && await Cache().Get(service,168)=="168" && http.Count(service)==1,
    "canonical BT poster uses the existing disk cache");
await serviceCache.ClearAsync();
decoderWidths.Clear();


var stationRules=new[]{
    new SourceRule("索尼","https://suoniapi.com/api.php/provide/vod"){DirectoryOnly=true},
    new SourceRule("闪电","https://caiji.shandianzy.vip/api.php/provide/vod"){DirectoryOnly=true},
    new SourceRule("鸭鸭","https://cj.yayazy.net/api.php/provide/vod"){DirectoryOnly=true}
};
string stationPath(string host,string id)=>$"https://{host}/upload/vod/20250102-1/{id.PadLeft(32,'0')}.jpg";
string[] stationUrls=[stationPath("snzypic.vip","1"),stationPath("shandianpic.vip","2"),stationPath("pic.yayazy.info","3")];
string indexJson=System.Text.Json.JsonSerializer.Serialize(stationRules.Select((rule,i)=>new{
    url=rule.Url,films=new[]{new{title="目录影片"+i,year=2001,ids=new[]{i+1},poster=stationUrls[i]}}
}));
var bundled=SiteIndex.Parse(indexJson,stationRules);
PosterCache<string> StationCache()=>Cache(bundled:bundled);
var stationCache=StationCache();
foreach(string url in stationUrls)await stationCache.Get(url,394);
Check(Files().Length==3 && stationUrls.All(url=>http.Count(url)==1),"bundled three station posters persist");
var reopened=StationCache();
foreach(string url in stationUrls)await reopened.Get(url,394);
Check(stationUrls.All(url=>http.Count(url)==1),"bundled station posters reuse disk after cache recreation");
int beforeDisabled=http.Count(stationUrls[0]);
var disabled=SiteIndex.CoverAllowed(stationUrls[0],stationRules.Skip(1))
    ?await StationCache().Get(stationUrls[0],394):null;
Check(disabled==null && http.Count(stationUrls[0])==beforeDisabled,
    "disabled station remains blocked before cached poster access");
Check(SiteIndex.CoverAllowed(stationUrls[0],stationRules) &&
    !SiteIndex.CoverAllowed(stationUrls[0]+"?token=private",stationRules),
    "station selection and exact URL validation stay in force");
string dynamicPoster=stationPath("snzypic.vip","99");
await StationCache().Get(dynamicPoster,394);
await StationCache().Get(stationUrls[0]+"?token=private",394);
await StationCache().Get(stationUrls[0].Replace("snzypic.vip","snzypic.vip.example.org"),394);
Check(Files().Length==3,"unlisted dynamic, query-bearing and impersonating URLs cannot enter disk cache");
await stationCache.ClearAsync();

string rejectedIndexJson=System.Text.Json.JsonSerializer.Serialize(new[]{new{
    url=stationRules[0].Url,films=new[]{new{title="错站封面",year=2001,ids=new[]{999},poster=stationUrls[1]}}
}});
var rejectedIndex=SiteIndex.Parse(rejectedIndexJson,stationRules);
Check(rejectedIndex.Browse([stationRules[0]],[]).Single().Poster=="","index rejects poster belonging to a different station");
await Cache(bundled:rejectedIndex).Get(stationUrls[1],394);
Check(Files().Length==0,"poster rejected by index validation is not whitelisted");

http.NoStore=true;await StationCache().Get(stationUrls[0],394);http.NoStore=false;
http.Private=true;await StationCache().Get(stationUrls[1],394);http.Private=false;
http.RedirectAll=true;await StationCache().Get(stationUrls[2],394);http.RedirectAll=false;
http.Expired=true;await StationCache().Get(stationUrls[0],394);http.Expired=false;
Check(Files().Length==0,"station no-store, private, expired and redirected images stay off disk");
await StationCache().Get(stationUrls[0],394);
int priorStation=http.Count(stationUrls[0]);
clock.Advance(TimeSpan.FromDays(8));
await StationCache().Get(stationUrls[0],394);
Check(http.Count(stationUrls[0])==priorStation+1,"station disk cache expires within seven days");
await StationCache().ClearAsync();
decoderWidths.Clear();

var cache = Cache();
http.Block();
var first = cache.Get(A, 168);
await WaitFor(http.Arrived.Task);
var larger = cache.Get(A, 1600);
var others = Enumerable.Range(0, 50).Select(_ => cache.Get(A, 394)).ToArray();
http.Release();
await WaitFor(Task.WhenAll(others));
Check(await first == "1600" && await larger == "1600" && http.Count(A) == 1 && decoderWidths.SequenceEqual([1600]),
    "one download and largest requested decode for simultaneous widths");
Check(await cache.Get(A, 2240) == "2240" && await cache.Get(A, 3000) == "2240" && http.Count(A) == 1,
    "reuse raw bytes when growing and reuse a native-size decode");
Check(Files().Length == 1 && await Cache().Get(A, 168) == "168" && http.Count(A) == 1, "disk reuse after restart");
var file = Files().Single();
var corrupt = File.ReadAllBytes(file);
corrupt[^1] ^= 1;
File.WriteAllBytes(file, corrupt);
Check(await Cache().Get(A, 168) == "168" && http.Count(A) == 2, "checksum failure refetches the same request");
File.WriteAllBytes(file, [1]);
Check(await Cache().Get(A, 168) == "168" && http.Count(A) == 3, "truncated cache falls back immediately");
bool rejectOnce = true;
var retry = Cache(decode: (bytes, width) =>
{
    if (!rejectOnce) return Decode(bytes, width);
    rejectOnce = false;
    throw new FormatException();
});
Check(await retry.Get(A, 168) == "168" && http.Count(A) == 4, "undecodable disk image retries over HTTP");
clock.Advance(TimeSpan.FromDays(8));
Check(await retry.Get(A, 168) == "168" && http.Count(A) == 5, "memory and disk expire together");
Check(await retry.ClearAsync() && Files().Length == 0, "clear disk");
await Cache().Get(A, 168);
clock.Advance(TimeSpan.FromDays(6));
await Cache().Get(A, 168);
clock.Advance(TimeSpan.FromDays(2));
await Cache().Get(B, 168);
Check(Files().Length == 1, "recent disk access cannot extend the original seven-day lifetime");
await Cache().ClearAsync();

string[] invalid = [Host + "w342/Unknown.jpg", A + "?token=secret", A + "#tag",
    "https://image.tmdb.org.example.org/t/p/w342/Atlas.jpg", "https://id@image.tmdb.org/t/p/w342/Atlas.jpg",
    "https://other.example.org/title.jpg", "http://image.tmdb.org/t/p/w342/Atlas.jpg", Host + "w342/%41tlas.jpg"];
var onlyApproved = Cache(approved: [A, C, ..invalid.Skip(1)]);
foreach (var url in invalid) await onlyApproved.Get(url, 394);
Check(Files().Length == 0 && http.Count(invalid[5]) == 1 && http.Count(invalid[4]) == 0, "strict allowlist for writes");
await onlyApproved.Get(C.Replace("w1280", "w300"), 168);
Check(Files().Length == 1, "thumbnail derived only from a listed backdrop");
await onlyApproved.ClearAsync();
http.Redirect = true;
await Cache().Get(A, 394);
http.Redirect = false;
http.NoStore = true;
await Cache().Get(B, 394);
http.NoStore = false;
Check(Files().Length == 0, "redirected and no-store responses stay off disk");

int beforeB = http.Count(B);
var lru = Cache(disk: 88);
await lru.Get(A, 394);
await lru.Get(B, 394);
await lru.Get(A, 394);
await lru.Get(C, 394);
var restarted = Cache(disk: 88);
int beforeA = http.Count(A);
await restarted.Get(A, 394);
await restarted.Get(B, 394);
Check(http.Count(A) == beforeA && http.Count(B) == beforeB + 2 && Files().Sum(f => new FileInfo(f).Length) == 88,
    "LRU includes memory hits, enforces disk byte limit and leaves no partials");
await restarted.ClearAsync();
var tiny = Cache(0, 208);
beforeA = http.Count(A);
beforeB = http.Count(B);
foreach (var path in new[] { A, B, A, C, A, B }) await tiny.Get(path, 394);
Check(http.Count(A) == beforeA + 1 && http.Count(B) == beforeB + 2, "memory LRU includes encoded and decoded bytes");

http.Block(4);
var queue = Cache();
var cards = Enumerable.Range(0, 150).Select(n => queue.Get($"https://other.example.org/{n}.jpg", 394)).ToArray();
await WaitFor(http.Arrived.Task);
var hero = queue.Get(C, 2240);
await WaitFor(http.Priority.Task);
Check(http.Peak <= 5 && cards.Count(t => t.IsCompleted) >= 82, "bounded queue, reserved hero slot and limited workers");
await queue.ClearAsync();
Check(await hero == null && (await Task.WhenAll(cards)).All(x => x == null), "clear invalidates all pending work");
http.Release();
Check(await queue.Get(C, 1024) == "1024" && Files().Length == 1, "fresh request works after cancellation");
int priorC = http.Count(C);
http.Block(4);
const string former = "https://former.example.org/";
var oldCards = Enumerable.Range(0, 32).Select(n => queue.Get($"{former}{n}.jpg", 394)).ToArray();
await WaitFor(http.Arrived.Task);
queue.CancelPending();
Check((await Task.WhenAll(oldCards)).All(x => x == null), "source switch drops active and queued work");
http.Release();
Check(await queue.Get(C, 1024) == "1024" && http.Count(C) == priorC && Files().Length == 1,
    "source switch leaves existing memory and disk caches alone");
Check(await queue.Get(B, 394) == "394" && Enumerable.Range(0, 32).Sum(n => http.Count($"{former}{n}.jpg")) == 4,
    "new shelf works without issuing queued requests for the old station");
Check(await queue.ClearAsync() && Files().Length == 0, "no stale writes after clear");
Directory.Delete(Path.Combine(root, "posters-v1"));
Directory.Delete(root);
Console.WriteLine($"{passed} checks passed using offline mock images");

sealed class ManualClock : TimeProvider
{
    private DateTimeOffset _now = DateTimeOffset.UtcNow;
    public override DateTimeOffset GetUtcNow() => _now;
    public void Advance(TimeSpan span) => _now += span;
}

sealed class MockImages : HttpMessageHandler
{
    private readonly ConcurrentDictionary<string, int> _counts = new();
    private TaskCompletionSource? _block;
    public TaskCompletionSource Arrived = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public TaskCompletionSource Priority = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private int _expected, _active;
    public int Peak;
    public bool Redirect, RedirectAll, NoStore, Private, Expired;
    public int Count(string url) => _counts.GetValueOrDefault(url);
    public void Block(int n = 1)
    {
        _block = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Arrived = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Priority = new(TaskCreationOptions.RunContinuationsAsynchronously);
        _expected = n;
    }
    public void Release() => Interlocked.Exchange(ref _block, null)?.TrySetResult();
    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
    {
        string path = request.RequestUri!.OriginalString;
        _counts.AddOrUpdate(path, 1, (_, count) => count + 1);
        int active = Interlocked.Increment(ref _active);
        try
        {
            lock (_counts) Peak = Math.Max(Peak, active);
            if (_block is { } gate)
            {
                if (active >= _expected) Arrived.TrySetResult();
                if (path.EndsWith("Cloud.jpg", StringComparison.Ordinal)) Priority.TrySetResult();
                await gate.Task.WaitAsync(token);
            }
            if ((Redirect && path.Contains("image.tmdb.org")) || RedirectAll && !path.Contains("other.example.org"))
                return new HttpResponseMessage(HttpStatusCode.Redirect)
                { RequestMessage = request, Headers = { Location = new Uri("https://other.example.org/redirect.jpg") } };
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                RequestMessage = request, Content = new ByteArrayContent([42, 1, 2, 3]),
                Headers = { CacheControl = new CacheControlHeaderValue { NoStore = NoStore, Private = Private, MaxAge = Expired ? TimeSpan.Zero : null } }
            };
        }
        finally { Interlocked.Decrement(ref _active); }
    }
}
