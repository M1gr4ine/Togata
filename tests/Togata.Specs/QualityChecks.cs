using System.Net;
using System.Text;
using Togata.Core;

internal static class QualityChecks
{
    private const string Master = "https://film.example.org/main.m3u8";
    private const string Other = "https://film.example.org/other.m3u8";
    private static readonly SourceRule Rule = new("mock", "https://api.example.org/vod");
    private static readonly MovieSource Direct = new() { Url = Master, Provider = Rule.Id };
    private static readonly Film Seed = new()
    {
        Id = "feature:quality", Title = "远山", Year = 2000, DurationSeconds = 7200,
        Origin = Origin.Community, Indexed = true, Sources = [Direct]
    };

    public static async Task Run(Action<bool, string> check)
    {
        Preferences(check);
        Ranking(check);
        Playback(check);
        await Cache(check);
        await FeatureDuration(check);
        await Resolve(check);
        await Cancellation(check);
    }

    private static void Preferences(Action<bool, string> check)
    {
        var profile = new Profile();
        check(profile is { Quality: QualityMode.Hd, QualityPicked: false, QualityLocked: false },
            "fresh profile prefers 1080p without locking a tier");
        var folder = Directory.CreateTempSubdirectory("Togata-Specs-");
        var store = new ProfileFile(folder.FullName);
        var path = Path.Combine(store.Folder, "library.json");
        try
        {
            // Literal numeric values were persisted before QualityPicked existed.
            File.WriteAllText(path, """{"quality":0,"queries":["远山"]}""");
            var legacy = store.Load();
            check(legacy is { Quality: QualityMode.Hd, QualityPicked: false, QualityLocked: false }
                && legacy.Queries.SequenceEqual(["远山"]), "migrate old automatic default without dropping history");
            File.WriteAllText(path, """{"quality":2}""");
            var economy = store.Load();
            check(economy is { Quality: QualityMode.Economy, QualityPicked: true, QualityLocked: true },
                "legacy explicit economy preference cannot silently stream 4K");
            store.Save(economy);
            check(store.Load() is { Quality: QualityMode.Economy, QualityLocked: true }, "economy lock survives restart");
            foreach (var mode in QualityPolicy.Choices)
            {
                store.Save(new Profile { Quality = mode, QualityPicked = true });
                var saved = store.Load();
                check(saved.Quality == mode && saved.QualityPicked && saved.QualityLocked == (mode != QualityMode.Highest),
                    $"explicit {mode} survives restart");
            }
        }
        finally
        {
            File.Delete(path);
            folder.Delete();
        }
    }

    private static MovieSource Line(int width, int height, int target) => Direct with
    {
        Width = width, Height = height, TargetHeight = target, DurationSeconds = 7200, Measured = true,
        Verified = true, AvailableTiers = [2160, 1440, 1080, 720]
    };

    private static void Ranking(Action<bool, string> check)
    {
        var uhd = Line(3840, 1608, 2160);
        var qhd = Line(2560, 1440, 1440) with { Url = Other };
        var hd = Line(1440, 1072, 1080) with { Url = "https://film.example.org/cinema.mp4" };
        var small = Line(1280, 536, 720) with { Url = "https://film.example.org/small.mp4" };
        MovieSource[] sources = [small, hd, uhd, qhd];
        foreach (var (mode, match) in new[] { (QualityMode.Uhd, uhd), (QualityMode.Qhd, qhd),
            (QualityMode.Hd, hd), (QualityMode.Economy, small) })
        {
            check(sources.Single(s => mode.Matches(s)) == match && MovieSource.RankFor(sources, mode).First() == match,
                $"exact {mode} wins across sources");
        }
        var unknown = uhd with { Measured = false };
        check(!QualityMode.Uhd.Matches(unknown) && !QualityMode.Uhd.CanTry(unknown)
            && !QualityMode.Uhd.Matches(Direct) && (Seed with { Sources = [unknown] }).Badge.Length == 0,
            "playlist dimensions do not prove a fixed tier or supply a badge");
        check(QualityMode.Qhd.CanTry(uhd) && !QualityMode.Qhd.Matches(uhd)
            && !QualityMode.Qhd.CanTry(hd), "only alternate HLS renditions are probe candidates");
        check(QualityPolicy.Available([unknown, hd, qhd, hd, Direct, small]) == "2K / 1080p / 720p",
            "available tiers are measured, distinct and descending");
        check(MovieSource.RankFor([unknown, hd], QualityMode.Highest).First() == hd,
            "known size outranks an unverified 4K claim in automatic mode");

        check(MovieSource.RankFor([unknown, hd], QualityMode.Uhd).First() == hd,
            "a matching declaration cannot outrank a measured alternative");

        var lower = hd with { Codec = "H.264", BitDepth = 8, Bytes = 900_000_000, StartupMs = 10 };
        var higher = lower with { Url = Other, Bytes = 1_800_000_000, StartupMs = 100 };
        check(lower.Megabits == 1 && higher.Megabits == 2 &&
            MovieSource.RankFor([lower, higher], QualityMode.Hd).First() == higher,
            "prefer higher bitrate for equivalent encodings");
        check(MovieSource.RankFor([lower, higher with { Codec = "AV1" }], QualityMode.Hd).First() == lower
            && MovieSource.RankFor([lower, higher with { BitDepth = 10 }], QualityMode.Hd).First() == lower,
            "do not compare bitrates across codecs or bit depths");
        var choppy=higher with { Discontinuities=160, StartupMs=1, Width=1920, Height=1080 };
        var clean=lower with { Discontinuities=4, StartupMs=900, Width=1920, Height=800 };
        check(choppy.FrequentResets && !clean.FrequentResets &&
            MovieSource.RankFor([choppy,clean],QualityMode.Hd).First()==clean &&
            MovieSource.RankFor([choppy,clean with { Height=1080 }],QualityMode.Hd).First().Url==clean.Url &&
            MovieSource.RankFor([choppy,small],QualityMode.Hd).First()==choppy,
            "prefer a continuous timeline within a grade without hiding alternatives or downgrading");
    }

    private static void Playback(Action<bool, string> check)
    {
        var low = Line(1280, 536, 720);
        var stale = Line(3840, 1608, 2160);
        var extra = Line(2560, 1440, 1440) with { Url = Other };
        var current = Seed with { Indexed = false, Sources = [low] };
        var locked = new Profile {Quality=QualityMode.Uhd, QualityPicked=true};
        check(QualityPolicy.ManualAlternative(locked,current,[low])==low && locked.Quality==QualityMode.Uhd
            && locked.QualityLocked, "offer one explicitly named alternate without changing the fixed grade");
        check(QualityPolicy.ManualAlternative(locked,current,[low,stale])==null
            && QualityPolicy.ManualAlternative(locked,current,[low with {Measured=false}])==null
            && QualityPolicy.ManualAlternative(locked,current,[low with {DurationSeconds=600}])==null
            && QualityPolicy.ManualAlternative(new Profile(),current,[low])==null,
            "never propose an unverified alternate, wrong cut, or redundant switch");
        var delayed = current with { Sources = [stale, extra, extra] };
        var merged = QualityPolicy.MergeDuringPlayback(current, delayed);
        check(merged.Sources.Length == 2 && merged.Sources.Single(s => s.Url == Master) == low
            && merged.Sources.Single(s => s.Url == Other) == extra,
            "late 4K search result adds new route without overwriting manual 720p rendition");
        check(QualityPolicy.MergeDuringPlayback(merged, delayed).Sources.SequenceEqual(merged.Sources)
            && current.Sources.SequenceEqual([low]), "late route merge is repeatable and leaves prior snapshot intact");
        check(QualityPolicy.MergeDuringPlayback(current, delayed with { Year = 2001 }).Sources.SequenceEqual([low]),
            "do not merge results of a different release");

        check(QualityPolicy.MergeDuringPlayback(current, delayed with { Indexed = true }).Sources.SequenceEqual([low]),
            "a late catalogue entry cannot promote untested URLs");

        check(QualityPolicy.ResumeAt(3600, 9000, 9060) == 0 && QualityPolicy.ResumeAt(3600, 9000, 9001)==3600,
            "resume respects timeline tolerance even if a one-minute edit still matches the title");
        check(QualityPolicy.ResumeAt(3600, 9000, 9000) == 3600 && QualityPolicy.ResumeAt(3600, 9000, 7200) == 0,
            "resume the edition actually watched, skip history from another cut");
        check(QualityPolicy.ResumeAt(19.25, 0, 7200) == 19.25 && QualityPolicy.ResumeAt(19.25, 7200, 0) == 19.25,
            "unknown runtime does not erase an in-range position");
        check(QualityPolicy.ResumeAt(7200, 7200, 7200) == 0 && QualityPolicy.ResumeAt(7201, 7200, 7200) == 0
            && QualityPolicy.ResumeAt(double.NaN, 7200, 7200) == 0 && QualityPolicy.ResumeAt(-3, 7200, 7200) == 0,
            "never seek beyond the end or to an invalid position");
        check(QualityPolicy.SameRendition(7200, 7202) && QualityPolicy.SameRendition(180, 182)
            && !QualityPolicy.SameRendition(7200, 120) && !QualityPolicy.SameRendition(7200, 0),
            "a variant must retain the full movie, allowing short playlist rounding");
        check(Catalog.SameCut(7200, 7260) && !QualityPolicy.SameRendition(7200, 7260),
            "same-master switches require a closer duration match than alternate editions");
    }

    private static async Task FeatureDuration(Action<bool,string> check)
    {
        using var client=new HttpClient(new Provider());
        var lookup=new FilmSearch(client,(_,_,_)=>Task.FromResult(new CheckResult(1920,800,2987,31)));
        foreach(var only in new[]{false,true})
        {
            var rule=Rule with {FeatureOnly=only};
            var hits=new List<Film>();
            await foreach(var e in lookup.SearchAsync("远山 2000",[rule],false))
                if(e.Movie!=null) hits.Add(e.Movie);
            check(hits.Count==(only?0:1),"feature minimum enforced on measured search results, including cached variants");
            var direct=new List<Film>();
            await foreach(var f in lookup.ResolveAsync(Seed with {DurationSeconds=0},[rule])) direct.Add(f);
            check(direct.Count==(only?0:1),"feature minimum enforced on direct catalogue probes and fallback");
        }
    }

    private static async Task Cache(Action<bool, string> check)
    {
        var provider = new Provider();
        using var client = new HttpClient(provider);
        var requests = new List<int>();
        var search = new FilmSearch(client, (_, target, _) =>
        {
            requests.Add(target);
            var (width, height) = target switch
            {
                1440 => (2560, 1440), 720 => (1280, 536), _ => (3840, 1608)
            };
            return Task.FromResult(new CheckResult(width, height, 7200, 31, true, [2160, 1440, 720],
                MeasuredTiers: [target==0 ? 2160 : target,720],MasterRevision:"first",
                Codec:"H.264",Discontinuities:160,OpeningKbps:1982));
        });
        async Task<MovieSource> Probe(int target) =>
            (await search.CheckCandidateAsync(Seed, Direct, default, target))!.Sources.Single();
        foreach (var target in new[] { 2160, 1440, 720, 0, 720, 1440, 2160 })
        {
            var source = await Probe(target);
            check(source.KnownSize && source.Verified && source.TargetHeight == target &&
                source.Codec=="H.264" && source.FrequentResets && source.RateLabel.StartsWith("首段") && source.Megabits==0 &&
                source.Rank == (target == 0 ? 2160 : target) && source.AvailableTiers.SequenceEqual([2160, 1440, 720]) &&
                source.MeasuredTiers.SequenceEqual([target==0 ? 2160 : target,720]) && source.MasterRevision=="first",
                $"HLS cached rendition retains target and alternatives {target}");
        }
        check(requests.SequenceEqual([2160, 1440, 720, 0]) && provider.Calls == 0,
            "same URL caches each requested tier and automatic separately");
        search.Forget(Master);
        await Probe(720);
        await Probe(2160);
        check(requests.Count == 6, "forgetting a failed master invalidates all cached targets");
    }

    private static async Task Resolve(Action<bool, string> check)
    {
        foreach (var (target, seconds, width, measured, retry) in new[]
        {
            (2160, 5000, 3840, true, true), (0, 5000, 3840, true, true),
            (2160, 7200, 1920, true, true), (2160, 7200, 3840, false, true),
            (2160, 7200, 3840, true, false), (0, 7200, 1920, true, false)
        })
        {
            var provider = new Provider();
            using var client = new HttpClient(provider);
            var search = new FilmSearch(client, (url, wanted, _) =>
            {
                if (wanted != target) throw new InvalidOperationException("lost HLS target");
                return Task.FromResult(url == Master
                    ? new CheckResult(width, width == 3840 ? 1608 : 800, seconds, 23, measured)
                    : new CheckResult(3840, 1608, 7200, 27));
            });
            var results = new List<Film>();
            await foreach (var film in search.ResolveAsync(Seed, [Rule], targetHeight: target)) results.Add(film);
            var accepted = results.Last().Sources.Single(s => Catalog.SameCut(Seed.DurationSeconds, s.DurationSeconds)
                && (target == 0 || s.KnownSize && s.Rank == target));
            check(provider.Calls == (retry ? 1 : 0) && accepted.Url == (retry ? Other : Master)
                && accepted.TargetHeight == target && results.All(f => f.Identity == Seed.Identity && !f.Indexed),
                $"provider fallback target={target} runtime={seconds} width={width} measured={measured}");
        }
    }

    private static async Task Cancellation(Action<bool, string> check)
    {
        var provider = new Provider();
        using var client = new HttpClient(provider);
        using var stop = new CancellationTokenSource();
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int probes = 0;
        var search = new FilmSearch(client, async (_, _, ct) =>
        {
            if (Interlocked.Increment(ref probes) == 1)
            {
                started.TrySetResult();
                await Task.Delay(Timeout.Infinite, ct);
            }
            return new CheckResult(2560, 1440, 7200, 30);
        });
        var deadline = TimeSpan.FromSeconds(4);
        var pending = search.CheckCandidateAsync(Seed, Direct, stop.Token, 1440);
        await started.Task.WaitAsync(deadline);
        stop.Cancel();
        try { await pending.WaitAsync(deadline); check(false, "in-flight probe should cancel"); }
        catch (OperationCanceledException) { check(true, "in-flight HLS probe receives cancellation"); }
        var fresh = await search.CheckCandidateAsync(Seed, Direct, default, 1440);
        check(fresh?.Sources.Single().Rank == 1440 && probes == 2,
            "cancelled probe cannot poison the next candidate");
        try { await search.CheckCandidateAsync(Seed, Direct, stop.Token, 1440); check(false, "cached probe should cancel"); }
        catch (OperationCanceledException)
        {
            check(probes == 2 && provider.Calls == 0, "a cancelled request cannot use a cached rendition or start more work");
        }
    }

    private sealed class Provider : HttpMessageHandler
    {
        public int Calls;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            Interlocked.Increment(ref Calls);
            token.ThrowIfCancellationRequested();
            const string json = """
                {"code":1,"list":[{"vod_id":1,"vod_name":"远山","vod_year":"2000",
                "vod_play_url":"正片$https://film.example.org/other.m3u8"}]}
                """;
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent(json, Encoding.UTF8, "application/json")
            });
        }
    }
}
