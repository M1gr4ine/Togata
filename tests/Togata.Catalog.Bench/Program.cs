using Togata.Core;
using System.Diagnostics;
using System.Reflection;
using System.Security.Cryptography;

var features=CinemaIndex.ReadFeatures("content");
if (features.Count<1500) throw new InvalidDataException("Missing catalogue");
var profile=new Profile();
foreach(var film in features.Take(300)) profile.Record(film,10,7200,false);
var core=typeof(Showtime).Assembly;
var match=typeof(FilmSearch).GetMethod("Matcher",BindingFlags.Public|BindingFlags.Static);
Console.WriteLine($"catalog={features.Count}, progress={profile.History.Count}, core SHA256={Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(core.Location)))}");
var recent=new HashSet<string>();
var rng=new Random(47);
int count=0;
void Query()
{
    string word="电影";
    Func<Film,bool> predicate=match==null? (f=>FilmSearch.Matches(f,word))
        : (Func<Film,bool>)match.Invoke(null,[word])!;
    count=features.Count(predicate);
    if(count<1) throw new Exception("Empty results");
}
void Pick()
{
    var f=Showtime.Pick(features,profile,120,recent,rng)??throw new Exception("Missing draw");
    if (Showtime.Left(f,profile) is <=0 or >7200) throw new Exception("Bad runtime");
}
void Bench(string name, Action action, int rounds)
{
    action();
    var times=new double[rounds];
    long total=0;
    for(int i=0;i<rounds;i++)
    {
        var before=GC.GetAllocatedBytesForCurrentThread();
        var start=Stopwatch.GetTimestamp();
        action();
        times[i]=Stopwatch.GetElapsedTime(start).TotalMilliseconds;
        total+=GC.GetAllocatedBytesForCurrentThread()-before;
    }
    Array.Sort(times);
    Console.WriteLine($"{name} {rounds} rounds median={times[rounds/2]:F4}ms max={times[^1]:F3}ms allocations/op={total/rounds}");
}
Bench("search",Query,41);
Console.WriteLine($"matches={count}");
Bench("choose",Pick,9);
