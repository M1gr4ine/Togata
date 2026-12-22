using System.Diagnostics;
using System.Text;
using Togata.Core;
using Togata.Playback;
using Togata.Streaming;

if (args is [Togata.Translation.Worker.Argument]){Environment.ExitCode=Togata.Translation.Worker.Run();return;}
Console.OutputEncoding=Encoding.UTF8;
if (args is [var title,"--quality",var target,..]) {Environment.ExitCode=await QualityRun.Test(title,int.Parse(target),args);return;}
string query=args.FirstOrDefault() ?? "小城之春";
using var http=Network.CreateClient();
using var hls=new HlsBuffer(http);
var rules=Imports.Rules(File.ReadAllText("content/sources.json"));
if (args.Contains("--recommended"))
{
    rules=rules.Where(s=>s.Recommended).ToList();
    if (rules.Count==0) throw new InvalidDataException("No recommended stations");
}
var search=new FilmSearch(http,async (u,grade,t) => {
    try{
        var p=await hls.CheckAsync(u,grade,t);
        return new CheckResult(p.Width,p.Height,p.DurationSeconds,p.LatencyMs,p.Measured,p.AvailableTiers,
            MeasuredTiers:p.MeasuredTiers,MasterRevision:p.MasterRevision,Codec:p.Codec,
            Discontinuities:p.Discontinuities,OpeningKbps:p.OpeningKbps);
    }
    catch(Exception e){Console.WriteLine("HLS "+new Uri(u).Host+" "+e.GetType().Name+" "+e.Message);throw;}
}) {Sites=SiteIndex.Load("content",rules)};
if(args is ["--upgrade-play",var movieName,var siteName])
{
    // Re-resolve a long film against the selected station, without accepting
    // untrusted command-line network locations or touching a user's profile.
    var film=CinemaIndex.ReadFeatures("content").Single(f=>f.Title==movieName && f.DurationSeconds>=3600);
    var site=rules.Single(s=>s.Name==siteName);
    using var deadline=new CancellationTokenSource(TimeSpan.FromSeconds(48));
    var ct=deadline.Token;
    MovieSource? edition=null;
    await foreach(var result in search.ResolveAsync(film,[site],ct,2160))
    {
        edition=result.Sources.FirstOrDefault(s=>s.Provider==site.Id && s.IsHls && s.Verified &&
            s.Rank==2160 && s.DurationSeconds>=3600 && Catalog.SameCut(film.DurationSeconds,s.DurationSeconds));
        if(edition!=null)break;
    }
    if(edition==null)throw new InvalidDataException("No current matching UHD edition");
    using var stream=hls.TryOpen(edition.Url,2160)??throw new InvalidDataException("HLS source not prepared");
    await using var player=new MpvPlayer(0,headless:true,headlessGpu:true);
    player.SetMuted(true);
    var start=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    player.PlaybackStarted+=_=>start.TrySetResult();
    player.Error+=_=>start.TrySetException(new IOException("Player error"));
    player.Load(stream.Url);
    await start.Task.WaitAsync(ct);
    while(player.State.Position<.25 || player.State.Width==0 || player.State.Duration==0)await Task.Delay(35,ct);
    var state=player.State;
    Console.WriteLine($"{film.Title} {site.Name} {state.Width}x{state.Height} {state.VideoCodec} {state.Duration:F1}s");
    if(VideoQuality.Tier(state.Width,state.Height)!=2160 || !Catalog.SameCut(film.DurationSeconds,(int)state.Duration))
        throw new InvalidDataException("Unexpected decoded size or duration");
    double positionGoal=state.Duration*.82;
    player.Seek(positionGoal,true);
    while(player.State.Position<positionGoal+.25 || !player.State.IsPlaying || player.State.IsBuffering)await Task.Delay(40,ct);
    if(Math.Abs(player.State.Position-positionGoal)>2 || stream.IsFaulted)throw new InvalidDataException("Seek missed");
    Console.WriteLine($"PASS selected 4K at 82%, target={positionGoal:F2} playing={player.State.Position:F2}");
    return;
}
if(args is ["--grade-sample"] or ["--grade-extras"])
{
    // Emit only measured metadata. A future play still requires a fresh search.
    var features=CinemaIndex.ReadFeatures("content");
    var picks=features.Where(f=>f.Title is "无名" or "长安三万里" or "南京照相馆" or "浪浪山小妖怪" or "八佰")
        .Concat(features.Take(18)).DistinctBy(f=>f.Identity).ToArray();
    await Parallel.ForEachAsync(rules,new ParallelOptions{MaxDegreeOfParallelism=4},async (site,ct)=>
    {
        var cards=site.DirectoryOnly?search.Sites.Browse([site],features).Select(f=>f.Id).ToHashSet():null;
        var selection=args[0]=="--grade-extras"
            ? features.Skip(20).Where(f=>cards==null || cards.Contains(f.Id))
                .Skip(Array.IndexOf(rules.ToArray(),site)*14).Take(14)
            : picks.Where(f=>cards==null || cards.Contains(f.Id));
        foreach(var film in selection)
        {
            using var limit=CancellationTokenSource.CreateLinkedTokenSource(ct);
            limit.CancelAfter(TimeSpan.FromSeconds(12));
            try
            {
                Film? found=null;
                await foreach(var match in search.ResolveAsync(film,[site],limit.Token,2160)) found=match;
                if (found==null) continue;
                foreach(var s in found.Sources.Where(s=>s.Provider==site.Id && s.KnownSize && s.Verified &&
                    s.DurationSeconds>=900 && Catalog.SameCut(film.DurationSeconds,s.DurationSeconds) &&
                    s.Rank is 720 or 1080 or 1440 or 2160).DistinctBy(s=>s.Rank))
                    Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(new {site=site.Name,title=film.Title,
                        year=film.Year,width=s.Width,height=s.Height,seconds=s.DurationSeconds}));
            }
            catch(OperationCanceledException) when(!ct.IsCancellationRequested) { }
            finally { await Task.Delay(450,ct); }
        }
    });
    return;
}
if(args is [_, "--sites", var selected])
{
    var names=selected.Split(',').ToHashSet();
    var profile=new Profile();
    profile.ChooseSites(rules,rules.Where(s=>names.Contains(s.Name)).Select(s=>s.Id),false);
    var enabled=profile.EnabledRules(rules);
    if(enabled.Length!=names.Count || names.Count==0) throw new ArgumentException("Unknown station");
    using var timeout=new CancellationTokenSource(TimeSpan.FromSeconds(40));
    int routes=0,done=0;
    var matches = FilmSearch.Matcher(query);
    await foreach(var update in search.SearchAsync(query,enabled,false,timeout.Token,targetHeight:1080))
    {
        if(!names.Contains(update.Name)) throw new InvalidDataException("Unselected provider");
        if(update.Movie is { } movie)
        {
            var s=movie.Sources.Single();
            Console.WriteLine($"{update.Name}: {movie.Title} ({movie.Year}), {s.Width}×{s.Height}, measured={s.Measured}, duration={s.DurationSeconds}s, {s.Codec}, {s.RateLabel}, resets={s.Discontinuities}");
            if(!s.Verified || !matches(movie)) throw new InvalidDataException("Unverified movie");
            routes++;
        }
        if(update.Completed)
        {
            Console.WriteLine($"{update.Name}: matched={update.Matched}, valid={update.Verified}, {update.Issue}");
            done++;
        }
    }
    Environment.ExitCode=routes>0 && done==enabled.Length ? 0 : 1;
    return;
}
if(args.Contains("--check-warmup"))
{
    var film=CinemaIndex.ReadFeatures("content").First(f=>f.Title==query);
    using var cts=new CancellationTokenSource(TimeSpan.FromSeconds(45));
    Film? resolved=null;
    await foreach(var found in search.ResolveAsync(film,rules,cts.Token)) resolved=found;
    if (resolved==null) throw new InvalidDataException("No matching release");
    // One explicit title, max two starts, no playback and no persistent segment files.
    foreach(var candidate in MovieSource.RankFor(resolved.Sources.Where(s=>s.Verified &&
        s.IsHls && Catalog.SameCut(film.DurationSeconds,s.DurationSeconds)),QualityMode.Highest).Take(2))
    {
        var sw=Stopwatch.StartNew();
        string issue="";
        bool ready=await hls.PreheatAsync(candidate.Url,cts.Token,reason=>issue=reason);
        Console.WriteLine($"candidate={candidate.Label} size={candidate.Width}x{candidate.Height} warm={ready} ms={sw.ElapsedMilliseconds} {issue}");
        if(ready) break;
    }
    return;
}
if(args.Contains("--sample"))
{
    var features=CinemaIndex.ReadFeatures("content").Take(12).ToList();
    var startup=new List<double>();
    int uhd=0,hd=0,others=0;
    Console.WriteLine($"utc={DateTimeOffset.UtcNow:O} sources={rules.Count} sample=first-{features.Count} metadata/header checks only");
    foreach(var film in features)
    {
        using var stop=new CancellationTokenSource(TimeSpan.FromSeconds(23));
        var sw=Stopwatch.StartNew();
        double? first=null;
        var sources=new List<MovieSource>();
        try
        {
            await foreach(var item in search.ResolveAsync(film,rules,stop.Token))
            {
                if (item.Indexed || !CinemaIndex.SameTitle(item,film)) throw new InvalidDataException("Wrong identity");
                sources=MovieSource.RankFor(item.Sources.Where(s=>s.Verified &&
                    Catalog.SameCut(film.DurationSeconds,s.DurationSeconds)),QualityMode.Highest).ToList();
                if (sources.Count>0) first??=sw.Elapsed.TotalMilliseconds;
            }
        }
        catch(OperationCanceledException) when(stop.IsCancellationRequested) {}
        var best=sources.FirstOrDefault();
        Console.WriteLine($"title={film.Title} year={film.Year} first_ms={first:F1} checked={sources.Count} best={best?.Width}x{best?.Height} measured={best?.KnownSize} site={rules.FirstOrDefault(s=>s.Id==best?.Provider)?.Name} seconds={best?.DurationSeconds} resets={best?.Discontinuities} end_ms={sw.ElapsedMilliseconds}");
        if (first!=null)
        {
            startup.Add(first.Value);
            if (best?.Width>=3840) uhd++; else if (best?.Rank>=1080) hd++; else others++;
        }
        await Task.Delay(450);
    }
    startup.Sort();
    var median=startup.Count>0?(startup[(startup.Count-1)/2]+startup[startup.Count/2])/2:0;
    Console.WriteLine($"sampled={features.Count} candidates={startup.Count} uhd={uhd} hd={hd} other={others} first_check_median_ms={median:F1}");
    return;
}
if(args.Contains("--feed"))
{
    var index=new CinemaIndex(http);
    var seen=new HashSet<string>();
    Console.WriteLine($"features={CinemaIndex.ReadFeatures("content").Count} rules={rules.Count}");
    for (int page=1;page<=2;page++)
    {
        var feedWatch=Stopwatch.StartNew();
        var all=new List<Film>();
        await foreach(var slice in index.BrowseAsync(rules,query,page))
        {
            Console.WriteLine($"{feedWatch.ElapsedMilliseconds} ms  {slice.Provider} {slice.Genre} {page}/{slice.Pages} received={slice.Films.Count} {slice.Error}");
            all.AddRange(slice.Films);
        }
        var unique=Catalog.Merge(all);
        int newItems=unique.Count(f=>seen.Add(f.Identity));
        Console.WriteLine($"feed unique={unique.Count} new={newItems} covers={unique.Count(f=>Links.IsPublicWeb(f.Poster))} total={seen.Count}");
        if(newItems<5 || unique.Any(f=>!f.Indexed || f.Sources.Any(s=>s.Verified))) throw new InvalidDataException("Unexpected catalogue response");
    }
    return;
}
if(args.Contains("--resolve"))
{
    var seed=CinemaIndex.ReadFeatures("content").First(f=>f.Title==query);
    var sw=Stopwatch.StartNew();
    var count=0;
    await foreach(var updated in search.ResolveAsync(seed,rules))
    {
        if (updated.Indexed || updated.Year!=seed.Year || updated.Sources.Any(s=>!s.Verified)) throw new InvalidDataException("Bad match");
        var best=MovieSource.RankFor(updated.Sources,QualityMode.Highest).First();
        count=updated.Sources.Length;
        Console.WriteLine($"{query} {updated.Year} {sw.ElapsedMilliseconds}ms count={count} best={best.Width}x{best.Height} exact");
    }
    if(count==0) throw new InvalidDataException("no usable routes");
    return;
}
if(args.Contains("--repeat"))
{
    var repeats=new List<(double First,double Full)>();
    int? expected=null;
    for(int i=0;i<6;i++)
    {
        var sw=Stopwatch.StartNew();
        double first=-1;
        var items=new List<Film>();
        await foreach (var update in search.SearchAsync(query,rules,true))
        {
            if (update.Movie==null) continue;
            if (first<0) first=sw.Elapsed.TotalMilliseconds;
            items.Add(update.Movie);
        }
        var set=Catalog.Merge(items,query);
        double total=sw.Elapsed.TotalMilliseconds;
        int n=set.Sum(x=>x.Sources.Length);
        Console.WriteLine($"pass={i} firstMs={first:F2} allMs={total:F2} films={set.Count} routes={n}");
        if (n==0 || expected!=null && n!=expected) throw new Exception("Network results changed between trials");
        expected=n;
        if (i!=0) repeats.Add((first,total));
    }
    Console.WriteLine($"5 repeats median first={repeats.OrderBy(x=>x.First).ElementAt(2).First:F3}ms all={repeats.OrderBy(x=>x.Full).ElementAt(2).Full:F3}ms");
    return;
}
bool gradeTrial=args.Contains("--play-1080");
if(gradeTrial && query!="小城之春") throw new ArgumentException("The HLS decoder trial is limited to the 1948 sample.");
var playMode=gradeTrial ? QualityMode.Hd : QualityMode.Highest;
var timer=Stopwatch.StartNew();
var movies=new List<Film>();
await foreach(var e in search.SearchAsync(gradeTrial?"小城之春 1948":query,rules,!gradeTrial,targetHeight:playMode.Target()))
{
    if(e.Movie is { } f)
    {
        var s=f.Sources[0];
        Console.WriteLine($"{timer.ElapsedMilliseconds}ms {e.Name} {f.Title} {f.Year} {s.Width}x{s.Height} {f.DurationSeconds}s signed={s.Verified} check={s.StartupMs}ms");
        movies.Add(f);
    }
    else Console.WriteLine($"{timer.ElapsedMilliseconds}ms {e.Name} matched {e.Matched}, verified {e.Verified} {e.Issue}");
}
foreach(var f in Catalog.Merge(movies,query)) Console.WriteLine($"merged {f.Title} {f.Year} • {f.Sources.Length}");
if(args.Contains("--play") || gradeTrial)
{
    var candidates=MovieSource.RankFor(movies.Where(f=>f.Year==1948 && f.Title=="小城之春")
        .SelectMany(f=>f.Sources).Where(s=>s.IsHls && s.Verified && playMode.Matches(s))
        .DistinctBy(s=>s.Url),playMode).ToArray();
    if (candidates.Length==0) throw new InvalidDataException("No 1948 HLS candidate");
    using var player=new MpvPlayer(0,headless:true,headlessGpu:true);
    player.SetMuted(true);
    int count=0;
    foreach (var s in candidates)
    {
        Console.WriteLine($"prepare {s.Label}");
        var watch=Stopwatch.StartNew();
        bool warm=await hls.PreheatAsync(s.Url,playMode.Target());
        Console.WriteLine($"warm={warm} took {watch.ElapsedMilliseconds}ms");
        using var stream=hls.TryOpen(s.Url,playMode.Target());
        if(stream==null) continue;
        var started=new TaskCompletionSource<PlaybackStart>(TaskCreationOptions.RunContinuationsAsynchronously);
        void Start(PlaybackStart p){if(p.Source==stream.Url) started.TrySetResult(p);}
        void Failed(string msg){Console.WriteLine("player "+msg);started.TrySetException(new InvalidDataException(msg));}
        player.PlaybackStarted+=Start;
        player.Error+=Failed;
        stream.Faulted+=()=>Console.WriteLine("HLS stream faulted");
        try
        {
            player.Load(stream.Url);
            var first=await started.Task.WaitAsync(TimeSpan.FromSeconds(18));
            await Task.Delay(3800);
            Console.WriteLine($"restart={first.RestartMs:0.0}ms, {player.State.Width}x{player.State.Height} {player.State.VideoCodec} {player.State.HardwareDecoder} position={player.State.Position:0.0}s duration={player.State.Duration:0}s");
            if (player.State.Position < 2 || player.State.Width<=0 || player.State.Duration<1800) throw new InvalidDataException("frame validation");
            if (gradeTrial && (s.Width!=player.State.Width || s.Height!=player.State.Height ||
                !QualityPolicy.SameRendition(s.DurationSeconds,(int)Math.Round(player.State.Duration))))
                throw new InvalidDataException("measured variant did not match decoder size or duration");
            watch.Restart();
            player.Seek(120,true);
            for (var i=0;i<100 && player.State.Position<119;i++) await Task.Delay(120);
            long landed=watch.ElapsedMilliseconds;
            await Task.Delay(1300);
            Console.WriteLine($"after seek={player.State.Position:0.0}s observed={landed}ms buffering={player.State.IsBuffering} fault={stream.IsFaulted}");
            if(player.State.Position>=119 && !stream.IsFaulted &&
              (!gradeTrial || !player.State.IsBuffering && player.State.Position is >=120 and <=125))
            {
                count++;
                if(gradeTrial)break;
            }
        }
        catch(Exception ex){Console.WriteLine(ex.Message);}
        finally {player.PlaybackStarted-=Start;player.Error-=Failed;player.Stop();await Task.Delay(250);}
    }
    if(count==0)throw new InvalidDataException("No playable route");
}
