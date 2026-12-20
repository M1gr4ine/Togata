using System.Text.Encodings.Web;
using System.Text.Json;
using Togata.Core;
using Togata.Streaming;

// Output is evidence for review only, never a playlist or an automatic catalogue update.
internal static class RecentHd
{
    private static readonly JsonSerializerOptions Json=new(){Encoder=JavaScriptEncoder.UnsafeRelaxedJsonEscaping};
    private static void Log(object row)=>Console.WriteLine(JsonSerializer.Serialize(row,Json));

    public static async Task RunAsync(string[] args)
    {
        var options=new Dictionary<string,string>();
        for(int i=0;i<args.Length;i++)
        {
            string key=args[i];
            if(key is not ("--live" or "--only" or "--recent-hd" or "--skip" or "--title") ||
               key!="--live" && (i+1==args.Length || args[i+1].StartsWith("--")) ||
               !options.TryAdd(key,key=="--live"?"":args[++i]))
                throw new ArgumentException("Invalid or repeated option: "+key);
        }
        if(!int.TryParse(options["--recent-hd"],out int limit) || limit is <1 or >80 ||
           !int.TryParse(options.GetValueOrDefault("--skip","0"),out int offset) || offset<0)
            throw new ArgumentException("Select 1..80 films and a non-negative offset.");
        bool live=options.ContainsKey("--live");
        var requested=options.GetValueOrDefault("--only","").Split(',',StringSplitOptions.TrimEntries|StringSplitOptions.RemoveEmptyEntries).ToHashSet();
        var rules=Imports.Rules(File.ReadAllText("content/sources.json")).Where(s=>requested.Contains(s.Name)).ToArray();
        if(rules.Length!=requested.Count || rules.Length>3 || live && rules.Length==0)
            throw new ArgumentException("Select one to three known stations with --only for live checks.");
        var films=CinemaIndex.ReadFeatures("content")
            .Where(f=>f.Year>=2018 && f.Year<=DateTime.UtcNow.Year && f.DurationSeconds>=3600 &&
                !f.Genres.Any(g=>g.Contains("纪录")) && (!options.TryGetValue("--title",out var title) || title==f.Title))
            .DistinctBy(f=>f.Identity).OrderByDescending(f=>f.Year).ToList();
        var batch=films.Skip(offset).Take(limit).ToList();
        Log(new {kind="batch",live,eligible=films.Count,offset,count=batch.Count,sites=rules.Select(s=>s.Name)});
        if(!live)
        {
            foreach(var f in batch) Log(new {kind="candidate",f.Title,f.Year,f.DurationSeconds});
            return;
        }
        using var http=Network.CreateClient();
        var index=SiteIndex.Load("content",rules);
        using var stop=new CancellationTokenSource(TimeSpan.FromMinutes(10));
        // One queue per host. No credentials, cookies, signed URLs or private catalogue data in the report.
        await Parallel.ForEachAsync(rules.GroupBy(r=>new Uri(r.Url).Host),
            new ParallelOptions{MaxDegreeOfParallelism=3,CancellationToken=stop.Token},async (group,ct)=>
        {
            foreach(var rule in group)
            foreach(var film in batch)
            {
                await Task.Delay(950,ct);
                using var deadline=CancellationTokenSource.CreateLinkedTokenSource(ct);
                deadline.CancelAfter(TimeSpan.FromSeconds(22));
                var token=deadline.Token;
                void Result(string status,int line=0,object? sample=null)=>Log(new {
                    kind="check",utc=DateTime.UtcNow,site=rule.Name,film.Title,film.Year,expected=film.DurationSeconds,line,status,sample
                });
                try
                {
                    var rows=await index.SearchAsync(http,rule,film.Title,film.Year,token,exactOnly:true);
                    var urls=rows.Where(f=>f.Title==film.Title && f.Year==film.Year)
                        .SelectMany(f=>f.Sources).Select(r=>r.Url).Where(u=>Uri.TryCreate(u,UriKind.Absolute,out var uri) &&
                            uri.Scheme=="https" && uri.AbsolutePath.EndsWith(".m3u8",StringComparison.OrdinalIgnoreCase))
                        .Distinct().Take(3).ToList();
                    if(urls.Count==0) Result("no_matching_hls");
                    var origin=new Togata.Streaming.Origin(http);
                    for(int i=0;i<urls.Count;i++)
                    {
                        try
                        {
                            if(i>0) await Task.Delay(950,token);
                            var video=await Manifest.CheckAsync(origin,urls[i],2160,token);
                            var list=video.List;
                            int seconds=(int)Math.Round(list.Duration);
                            if(list.Duration<3600 || Math.Abs(seconds-film.DurationSeconds)>Math.Max(60,Math.Min(seconds,film.DurationSeconds)/20))
                            {
                                Result("duration_mismatch",i+1,new {seconds});
                                continue;
                            }
                            if(video.Prefix.Dimensions is not { } size)
                            {
                                Result("missing_header",i+1);
                                continue;
                            }
                            var points=new[]{0,list.SegmentAt(list.Duration*.5),list.SegmentAt(list.Duration*.9)};
                            if(points.Distinct().Count()!=3) {Result("insufficient_segments",i+1);continue;}
                            var middle=await origin.ProbeAsync(list.Parts[points[1]],token);
                            var late=await origin.ProbeAsync(list.Parts[points[2]],token);
                            var samples=new[]{video.Prefix,middle,late};
                            int tier=Togata.Streaming.VideoQuality.Tier(size.Width,size.Height);
                            bool consistent=samples.All(p=>p.Dimensions==size && p.Codec==video.Prefix.Codec);
                            string status=!consistent?"inconsistent_or_unknown":tier is 2160 or 1440?"review_hd":"lower_or_other_tier";
                            Result(status,i+1,new {seconds,tier,video.Info.Codec,video.Info.OpeningKbps,video.Info.Discontinuities,
                                sizes=samples.Select(p=>p.Dimensions is { } d?$"{d.Width}x{d.Height}":null),
                                subtitleHints=video.Subtitles?.Select(s=>s.Info.Language).Distinct().ToArray()??[]});
                        }
                        catch(Exception e) when(e is HttpRequestException or IOException or InvalidDataException or TimeoutException)
                        { Result(e.GetType().Name,i+1); }
                    }
                }
                catch(OperationCanceledException) when(!ct.IsCancellationRequested) {Result("timeout");}
                catch(Exception e) when(e is HttpRequestException or IOException or InvalidDataException or TimeoutException)
                { Result(e.GetType().Name); }
            }
        });
    }
}
