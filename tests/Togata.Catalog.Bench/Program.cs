using System.Diagnostics;
using System.Security.Cryptography;
using Togata.Core;

var features = CinemaIndex.ReadFeatures("content");
if (features.Count < 1500) throw new InvalidDataException("Missing catalogue");
var profile = new Profile();
foreach (var film in features) profile.Toggle(film);
foreach (var film in features.Take(300)) profile.Record(film, 10, 7200, false);

var titles = BtDirectory.Read("content");
var sample = features.Where(f => f.DurationSeconds >= 3600).Take(32).ToArray();
if (titles.Length < 30000 || sample.Length != 32) throw new InvalidDataException("Missing BT directory or features");
var core = typeof(Profile).Assembly;
Console.WriteLine($"catalog={features.Count} progress={profile.History.Count} bt={titles.Length} core SHA256={Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(core.Location)))}");

var draw = new WatchlistDraw();
var random = new Random(47);
int Cards()
{
    int saved = 0, resumed = 0;
    foreach (var film in features)
    {
        if (profile.IsSaved(film)) saved++;
        if (profile.Find(film)?.Resume > 0) resumed++;
    }
    if (saved != features.Count || resumed != 300) throw new InvalidDataException("Incorrect card state");
    return saved + resumed;
}

int Draw()
{
    var (film, count) = draw.Next(profile, 120, _ => true, random);
    if (film == null || Showtime.Left(film, profile) is <= 0 or > 7200)
        throw new InvalidDataException("Invalid draw");
    return count;
}

long coldStart = Stopwatch.GetTimestamp();
// For the baseline, pass -p:CompareDir=<310087c bin> -p:DefineConstants=PRE_INDEX.
#if PRE_INDEX
BtTitle? Match(Film film) => BtRouteMatch.DirectoryTitle(film, titles);
int Browse(BtBrowseFilter filter) => filter.Search(titles).Items.Length;
#else
var index = new BtTitleIndex(titles);
BtTitle? Match(Film film) => index.DirectoryTitle(film);
int Browse(BtBrowseFilter filter) => filter.Search(titles).Length;
#endif

int Routes()
{
    int matched = 0;
    foreach (var film in sample)
        if (Match(film) != null) matched++;
    return matched;
}

int coldMatches = Routes();
Console.WriteLine($"BT first 32 films={Stopwatch.GetElapsedTime(coldStart).TotalMilliseconds:F2}ms matches={coldMatches}");
Bench("search", () => features.Count(FilmSearch.Matcher("电影")));
long cardsStart = Stopwatch.GetTimestamp();
int firstCards = Cards();
Console.WriteLine($"First card state={Stopwatch.GetElapsedTime(cardsStart).TotalMilliseconds:F2}ms results={firstCards}");
Bench("card state", Cards);
Bench("watchlist draw", Draw);
Bench("BT routes (32 films)", Routes);
Bench("BT gallery", () => Browse(new()));
Bench("BT search", () => Browse(new("沙丘")));

if (args.Contains("--verify"))
{
    var results = features.Select(film => Match(film)?.Listings[0].Url ?? "-").ToArray();
    var digest = SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(string.Join('\n', results)));
    Console.WriteLine($"BT full catalogue: matches={results.Count(r => r != "-")} SHA256={Convert.ToHexString(digest)}");
}

static void Bench(string name, Func<int> action)
{
    const int rounds = 21;
    int expected = action();
    if (expected == 0) throw new InvalidDataException($"No results for {name}");
    var times = new double[rounds];
    long allocated = 0;
    for (int i = 0; i < rounds; i++)
    {
        long before = GC.GetAllocatedBytesForCurrentThread();
        long start = Stopwatch.GetTimestamp();
        int result = action();
        times[i] = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
        allocated += GC.GetAllocatedBytesForCurrentThread() - before;
        if (result != expected) throw new InvalidDataException($"Inconsistent results for {name}");
    }
    Array.Sort(times);
    Console.WriteLine($"{name} results={expected} rounds={rounds} median={times[rounds / 2]:F4}ms max={times[^1]:F3}ms bytes/op={allocated / rounds}");
}
