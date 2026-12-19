using Togata.Core;

internal static class GradeFilterChecks
{
    public static void Run(Action<bool,string> check)
    {
        var profile=new Profile();
        check(profile.FilterGrade==null,"default 1080p preference does not filter titles");
        profile.QualityPicked=true;
        check(profile.FilterGrade==QualityMode.Hd,"explicit 1080p applies the filter");
        profile.Quality=QualityMode.Highest;
        check(profile.FilterGrade==null,"automatic releases the filter");
        profile.Quality=QualityMode.Uhd;
        check(profile.FilterGrade==QualityMode.Uhd,"explicit 4K applies the filter");
        profile.QualityPicked=false;
        check(profile.FilterGrade==null,"restoring preference releases the filter");

        var movie=new Film { Id="community:1",Title="影片",Year=2000,Origin=Origin.Community,DurationSeconds=6000 };
        var hd=new MovieSource {Url="https://cdn.example.org/film.m3u8",Provider="enabled",
            Width=1920,Height=1080,Measured=true,Verified=true,DurationSeconds=6000,
            AvailableTiers=[2160,1440,1080,720],MeasuredTiers=[1440,1080,1440]};
        var uhd=hd with { Url="https://cdn.example.org/4k.mp4",Width=3840,Height=2160,Provider="disabled" };
        var sd=hd with { Url="https://cdn.example.org/720.mp4",Width=1280,Height=720 };
        var mismatch=uhd with { Provider="enabled",DurationSeconds=3600 };
        var unknown=uhd with { Provider="enabled",Measured=false };
        var unverified=uhd with { Provider="enabled",Verified=false };
        MovieSource[] active=[hd,sd,mismatch,unknown,unverified];
        check(QualityPolicy.VerifiedGrades(movie,active).SequenceEqual([1440,1080,720]) &&
            QualityPolicy.Available([hd])=="2K / 1080p",
            "badges contain deduplicated measured same-cut grades in descending order");
        check(QualityPolicy.HasGrade(movie,QualityMode.Qhd,active) &&
            QualityPolicy.HasGrade(movie,QualityMode.Hd,active) &&
            QualityPolicy.HasGrade(movie,QualityMode.Economy,active) &&
            !QualityPolicy.HasGrade(movie,QualityMode.Uhd,active),
            "filter includes sampled HLS tiers and excludes claims and other cuts");
        check(QualityPolicy.HasGrade(movie,QualityMode.Uhd,[..active,uhd]) &&
            !QualityPolicy.HasGrade(movie,QualityMode.Uhd,active),
            "only supplied active providers contribute grades");
        check(QualityPolicy.VerifiedGrades(movie with {Indexed=true},active).Length==0 &&
            !QualityPolicy.HasGrade(movie with {Indexed=true},QualityMode.Hd,active),
            "pending index cards never claim verified grades");
        check(QualityPolicy.HasGrade(movie,null,[]) &&
            QualityPolicy.HasGrade(movie,QualityMode.Highest,[]) &&
            !QualityPolicy.HasGrade(movie,QualityMode.Hd,[]) &&
            QualityPolicy.VerifiedGrades(movie,[]).Length==0 &&
            QualityPolicy.CheckedRoute(movie,QualityMode.Hd,[])==null,
            "empty route list filters cleanly and automatic leaves results visible");
        check(QualityPolicy.CheckedRoute(movie,QualityMode.Hd,active)==hd &&
            QualityPolicy.CheckedRoute(movie,QualityMode.Qhd,active)==hd &&
            QualityPolicy.CheckedRoute(movie,QualityMode.Uhd,active)==null,
            "select exact routes or measured variants of the same HLS master only");
        check(QualityPolicy.VerifiedGrades(movie,[hd with{Url="https://cdn.example.org/film.mp4"}]).SequenceEqual([1080]) &&
            QualityPolicy.VerifiedGrades(movie,[unknown]).Length==0 &&
            QualityPolicy.VerifiedGrades(movie,[unverified]).Length==0,
            "alternate measured tiers apply only to verified HLS masters");

        var observed=movie with {Sources=[hd,sd]};
        var saved=Profile.ForLibrary(observed);
        long tick=2000;
        var index=new GradeIndex(()=>tick);
        index.Remember(observed);
        check(saved.Indexed && saved.Sources.Length==0 &&
            QualityPolicy.VerifiedGrades(index.Resolve(saved),index.Resolve(saved).Sources).SequenceEqual([1440,1080,720]),
            "a recent active check serves an indexed watchlist without writing its links");
        check(index.Resolve(saved with { Year=2025 }).Indexed &&
            index.Resolve(saved with { DurationSeconds=1250 }).Indexed,
            "no cross-year or wrong-cut grades on saved rows");
        index.Forget(hd.Url);
        check(index.Resolve(saved).Sources.SequenceEqual([sd]),
            "failed URL invalidated without losing a second checked source");
        index.Clear();
        index.Remember(movie with {Sources=[hd with {CheckedUntil=2100}]});
        tick=2099;
        var checkedRow=index.Resolve(saved);
        index.Remember(checkedRow);
        tick=2100;
        check(index.Resolve(saved).Indexed && !index.Recent().Any(),
            "reusing cached evidence cannot extend the initial probe deadline");
        check(index.Resolve(checkedRow).Indexed,"expired live results cannot keep their old badge after a redraw");
        var separate=observed with {Sources=[hd with {CheckedUntil=tick+41},sd with {CheckedUntil=tick+99}]};
        index.Clear();
        index.Remember(separate);
        tick+=50;
        check(index.Resolve(saved).Sources.Single().Rank==720 && index.Current(separate).Sources.Single().Rank==720,
            "observations expire individually without removing a second valid provider");
        index.Forget(sd.Url);
        check(index.Current(separate).Indexed,"a failed check also invalidates copies held by result rows");
        index.Remember(observed);
        index.Reset([]);
        check(index.Resolve(saved).Indexed && !index.Recent().Any(),"changing stations clears transient availability");
        var direct=movie with { Origin=Origin.Personal,Id="personal:file",Sources=[hd with {Verified=false,Measured=false}] };
        index.Remember(direct with {Sources=[hd with {Verified=false}]});
        check(index.Resolve(direct).Sources[0].KnownSize &&
            !index.Resolve(direct with {Sources=[sd with {Measured=false}]}).Sources[0].KnownSize,
            "a decoded import can only supply the matching personal address");
        var stored=System.Text.Json.JsonSerializer.Serialize(checkedRow);
        check(!stored.Contains(nameof(MovieSource.MeasuredTiers)) && !stored.Contains(nameof(MovieSource.CheckedUntil)),
            "ephemeral observations stay out of serialized profile data");
        var realQhd=hd with {Url="https://cdn.example.org/1440.mp4",Width=2560,Height=1440};
        check(QualityPolicy.CheckedRoute(movie,QualityMode.Qhd,[hd,realQhd])==realQhd &&
            QualityPolicy.ManualAlternative(new Profile{Quality=QualityMode.Qhd,QualityPicked=true},observed,[hd])==null,
            "prefer direct matching track over reopening the master and never downgrade a checked alternate");

        index.Clear();
        var a=observed with {Sources=[hd with {Width=3840,Height=1608,TargetHeight=2160,MasterRevision="r1",
            MeasuredTiers=[2160],CheckedUntil=tick+200}]};
        var b=observed with {Sources=[hd with {Width=2560,Height=1440,TargetHeight=1440,MasterRevision="r1",
            MeasuredTiers=[1440],CheckedUntil=tick+500}]};
        int[] Displayed(Film card)
        {
            var view=index.Resolve(card);
            return QualityPolicy.VerifiedGrades(view,view.Sources);
        }
        index.Remember(a);
        index.Remember(b);
        var together=index.Current(b);
        check(Displayed(b).SequenceEqual([2160,1440]) && Displayed(saved).SequenceEqual([2160,1440]) &&
            QualityPolicy.HasGrade(together,QualityMode.Uhd,together.Sources) &&
            QualityPolicy.CheckedRoute(together,QualityMode.Uhd,together.Sources)?.Url==hd.Url,
            "same-version master remembers earlier sampled grades when switching targets");
        check(Displayed(b with {Sources=[b.Sources[0] with {DurationSeconds=6050}]}).SequenceEqual([1440]) &&
            Displayed(b with {Sources=[b.Sources[0] with {Provider="other"}]}).SequenceEqual([1440]) &&
            Displayed(b with {Sources=[b.Sources[0] with {MasterRevision=""}]}).SequenceEqual([1440]) &&
            Displayed(b with {Year=2001}).SequenceEqual([1440]),
            "unrelated timelines, stations, incomplete or unrelated revisions cannot lend tiers");
        index.Remember(together);
        tick+=201;
        check(Displayed(together).SequenceEqual([1440]),"revisiting one target does not extend another target's lifetime");
        var replacement=a with {Sources=[a.Sources[0] with {MasterRevision="r2",CheckedUntil=tick+700}]};
        index.Remember(replacement);
        check(Displayed(replacement).SequenceEqual([2160]),"a replaced master cannot inherit old grades");
        index.Forget(hd.Url);
        check(Displayed(together).Length==0 && Displayed(replacement).Length==0,
            "failed master removes all sampled variants from existing rows");

        var films=Catalog.Load(Path.GetFullPath("content"));
        foreach(var (mode,expected) in new[]{
            (QualityMode.Uhd,78),(QualityMode.Qhd,27),(QualityMode.Hd,224),(QualityMode.Economy,16)})
            check(films.Count(f=>QualityPolicy.HasGrade(f,mode,f.Sources))==expected,
                $"filter counts actual bundled {mode} titles");
        var nanook=films.Single(f=>f.Title=="北方的纳努克");
        check(QualityPolicy.VerifiedGrades(nanook,nanook.Sources).SequenceEqual([2160,1440,1080]),
            "real Nanook card advertises three verified editions");
        index.Reset(films);
        var searchCard=new Film { Title=nanook.Title, Year=nanook.Year, DurationSeconds=nanook.DurationSeconds,
            Id="indexed:nanook",Origin=Origin.Community,Indexed=true };
        check(index.Resolve(searchCard).Id==nanook.Id &&
            index.Resolve(searchCard with {Year=2023}).Indexed &&
            index.Resolve(searchCard with {DurationSeconds=0}).Indexed,"catalogue matches indexed rows by title, release year and cut");
        var nasa=Catalog.ReadNasa(Path.GetFullPath("content"));
        var all=films.Concat(nasa).ToList();
        check(all.Count(f=>QualityPolicy.HasGrade(f,QualityMode.Uhd,f.Sources))==106 &&
            all.Count(f=>QualityPolicy.HasGrade(f,QualityMode.Hd,f.Sources))==247,"NASA adds exactly 28 UHD and 23 HD films");
        var pendatang=films.Single(f=>f.Title=="外来者");
        check(QualityPolicy.HasGrade(pendatang,QualityMode.Uhd,pendatang.Sources) &&
            !QualityPolicy.HasGrade(pendatang,QualityMode.Qhd,pendatang.Sources),
            "real 4K-only film is absent from the 2K filter");
    }
}
