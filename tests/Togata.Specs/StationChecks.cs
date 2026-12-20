using Togata.Core;

internal static class StationChecks
{
    public static void Run(string path,List<Film> all,Action<bool,string> check)
    {
        var local=all.Where(Catalog.Browseable).ToArray();
        check(local.Length==264 && !local.Any(f=>f.DurationSeconds<900) &&
            Catalog.Browseable(Film.FromFileOrUrl("https://example.org/test.mp4") with {DurationSeconds=60}),
            "hide brief public shorts without changing personal videos");
        var solar=local.Single(f=>f.Id=="modern:133-days-on-the-sun");
        var uhd=solar.Sources.Single(s=>s.Rank==2160);
        check(Catalog.AllowsCache(uhd) && new Uri(uhd.Url).Host=="assets.science.nasa.gov" && uhd.Bytes>uint.MaxValue,
            "large solar export uses direct ranged origin");
        var old=new Profile();
        old.Record(solar with {Sources=[uhd with {Url="https://svs.gsfc.nasa.gov/vis/old.mp4"}]},43.71,3558,false);
        old.Rebind(all);
        check(old.History.Single().Movie.Sources.Contains(uhd) && old.History.Single().Resume==43.71,
            "resume older saved movie on the new ranged URL");
        List<Film> extra=[];
        foreach(var (site,count) in new[]{(Catalog.World,16),(Catalog.Documentaries,10),(Catalog.Nasa,2)})
        {
            var films=Catalog.ReadStation(path,site);
            check(films.Count==count && films.All(f=>Catalog.Station(f)==site && f.DurationSeconds>=900 &&
                f.Sources.All(s=>s.Provider==site.Id) && f.Subtitles.Any(s=>CaptionChoice.Trusted(f,s,films))),
                site.Name+" long films and trusted captions");
            if(site!=Catalog.Nasa)
            {
                var f=films.First();
                var foreign=films.Last().Subtitles.First();
                var forged=f with {Subtitles=[foreign]};
                check(!CaptionChoice.Trusted(forged,foreign,[forged]),site.Name+" rejects captions from another item");
            }
            extra.AddRange(films);
        }
        var foreignHd=Catalog.ExternalFilms(all.Concat(extra));
        check(foreignHd.Count==279 && foreignHd.Count(f=>f.Subtitles.Any(CaptionChoice.English))==58 &&
            !foreignHd.Any(f=>f.Title=="小城之春") && foreignHd.Any(f=>f.Region=="德国") &&
            foreignHd.Any(f=>f.Region=="日本") && foreignHd.Any(f=>f.Region=="伊朗") &&
            foreignHd.All(f=>f.DurationSeconds>=900 && f.Sources.Any(s=>Catalog.ExternalHost(s)!="")) &&
            Catalog.ExternalHost(uhd with {Url="https://archive.org.example.org/movie.mp4"})=="" &&
            !Catalog.ExternalFilms([solar with {Origin=Origin.Personal}]).Any(),
            $"international hosts regardless of film origin count={foreignHd.Count} English={foreignHd.Count(f=>f.Subtitles.Any(CaptionChoice.English))}");
        var recent=Catalog.ReadStation(path,Catalog.Recent);
        int bundled=new[]{"recent-docs","recent-world","recent-archive"}.Sum(file=>
            System.Text.Json.JsonSerializer.Deserialize<System.Text.Json.JsonElement[]>(File.ReadAllBytes(Path.Combine(path,"stations",file+".json")))!.Length);
        check(recent.Count==bundled && recent.Count==16 && recent.Any(f=>f.Subtitles.Length==0) &&
            recent.All(f=>f.Year>=2018 && f.DurationSeconds>=3600 && f.Sources.Any(s=>s.Rank>=1440)
                && f.Sources.All(s=>s.KnownSize && s.Provider==Catalog.Recent.Id && Catalog.ExternalHost(s)!="")
                && f.Subtitles.All(s=>CaptionChoice.Trusted(f,s,recent))),
            $"recent films={recent.Count}/{bundled} external subtitles={recent.Sum(f=>f.Subtitles.Length)} all match item");
        var now=Catalog.ExternalFilms(all.Concat(extra).Concat(recent));
        check(now.Count==foreignHd.Count+recent.Count && now.TakeWhile(Catalog.RecentMovie).Count()==recent.Count(Catalog.RecentMovie) &&
            recent.Count(Catalog.RecentMovie)==10 && !recent.Where(Catalog.RecentMovie).Any(f=>f.Genres.Intersect(["舞台","纪录"]).Any()),
            $"recent narrative={recent.Count(Catalog.RecentMovie)} total external={now.Count}");
        var official=recent.Single(f=>f.Id=="recent:docs-umbilical-cord");
        check(official.Sources.Length==2 && official.Sources.All(s=>Catalog.ExternalHost(s)=="Vimeo" &&
            Catalog.ExternalHost(s with {Url=s.Url+"&other=1"})==""),"only approved official renditions");
        var tmp=Directory.CreateTempSubdirectory("togata-recent-");
        try
        {
            var store=new ProfileFile(tmp.FullName);
            var profile=new Profile{AutoSpeech=true};
            profile.Toggle(official);
            profile.Record(official,172,official.DurationSeconds,false);
            store.Save(profile);
            var fromDisk=store.Load();
            check(!File.ReadAllText(Path.Combine(tmp.FullName,"library.json")).Contains("signature=") &&
                fromDisk.AutoSpeech && !fromDisk.Watchlist.Single().Sources.Any() && profile.Watchlist.Single().Sources.Length==2,
                "save speech setting without persisting release-specific download parameters");
            fromDisk.Rebind(recent);
            check(fromDisk.Watchlist.Single().Sources.Length==2 && fromDisk.History.Single().Movie.Sources.Length==2 &&
                fromDisk.Find(official)?.Resume==172,"rebind current recent catalogue without losing resume position");
        }
        finally {tmp.Delete(true);}
        var data=StationGrades.Read(path);
        var sources=Imports.Rules(File.ReadAllText(Path.Combine(path,"sources.json")));
        var features=CinemaIndex.ReadFeatures(path);
        var samples=new StationGrades();
        samples.Reset(data,sources,features);
        var previous=new StationGrades();
        previous.Reset(data.Take(243),sources,features);
        var additions=data.Skip(243).ToArray();
        check(previous.Cards.Count()==111 && additions.Length==560 && samples.Cards.Count()==326 &&
            additions.All(x=>x.Seconds>=3600 && features.Any(f=>f.Title==x.Title && f.Year==x.Year &&
                f.DurationSeconds>=3600 && samples.For(f).Contains(VideoQuality.Tier(x.Width,x.Height)))) &&
            samples.Cards.All(f=>f.Indexed && f.Sources.Length==0),
            $"selected public measurements carry no playback URLs, sample cards={samples.Cards.Count()}");
        var queue=samples.UpgradeQueue().ToArray();
        check(queue.Length>0 && queue.All(f=>f.DurationSeconds>=3600 && samples.For(f).Max()<=1080) &&
            queue.Select(f=>samples.For(f).Max()).SequenceEqual(queue.Select(f=>samples.For(f).Max()).Order()),
            "long films with only lower-tier routes are rechecked first");
        foreach(var name in new[]{"西虹市首富","冰雪奇缘"})
        {
            var upgrade=features.Single(f=>f.Title==name);
            check(!previous.For(upgrade).Contains(2160) && samples.For(upgrade).Contains(2160),
                name+" has a new measured 4K source");
        }
        foreach(var tier in QualityPolicy.Choices.Where(m=>m!=QualityMode.Highest))
        {
            var baseline=samples.Shelf(tier,local,f=>f.Sources);
            var more=samples.Shelf(tier,local.Concat(extra),f=>f.Sources);
            var expanded=samples.Shelf(tier,local.Concat(extra).Concat(recent),f=>f.Sources);
            var increment=recent.Count(f=>QualityPolicy.HasGrade(f,tier,f.Sources));
            check(increment==(tier switch {QualityMode.Uhd=>14,QualityMode.Qhd=>3,QualityMode.Hd=>1,_=>0}),
                "recent measured grades match the published inventory");
            check(expanded.Count==more.Count+increment && expanded.DistinctBy(f=>f.Identity).Count()==expanded.Count,
                $"new station {tier.Title()} old={more.Count} plus={increment} now={expanded.Count}");
            var counts=tier switch
            {
                QualityMode.Uhd=>(56,59), QualityMode.Qhd=>(26,26), QualityMode.Hd=>(290,315),
                QualityMode.Economy=>(43,46), _=>throw new InvalidOperationException()
            };
            var oldLocal=previous.Shelf(tier,local,f=>f.Sources);
            var oldMore=previous.Shelf(tier,local.Concat(extra),f=>f.Sources);
            var grown=samples.Cards.Where(f=>samples.For(f).Contains(tier.Target()) &&
                !previous.For(f).Contains(tier.Target())).Select(f=>f.Identity).ToHashSet();
            check((oldLocal.Count,oldMore.Count)==counts &&
                baseline.Count==counts.Item1+grown.Except(oldLocal.Select(f=>f.Identity)).Count() &&
                more.Count==counts.Item2+grown.Except(oldMore.Select(f=>f.Identity)).Count() &&
                more.DistinctBy(f=>f.Identity).Count()==more.Count && more.All(f=>f.Indexed?
                samples.For(f).Contains(tier.Target()):QualityPolicy.HasGrade(f,tier,f.Sources)),
                $"grade {tier.Title()} base={local.Count(f=>QualityPolicy.HasGrade(f,tier,f.Sources))} with-sites={baseline.Count} with-foreign={more.Count} each counted film matches");
        }
        var title=features.First(f=>f.Title=="无名" && f.Year==2023);
        check(samples.For(title).Contains(2160) && samples.For(title with {Year=2022}).Length==0,"precise station sample, no remakes");
        samples.Reset(data,sources.Where(s=>s.Name!="魔都资源"),features);
        check(!samples.For(title).Contains(2160),"removing station clears just its matching grade");
        samples.Reset(data,[],features);
        var fresh=title with {Indexed=false,Sources=[new MovieSource {Url="https://example.org/1.m3u8",Verified=true,
            Measured=true,Provider="custom",Width=3840,Height=1608,DurationSeconds=title.DurationSeconds}]};
        samples.Add(fresh,fresh.Sources);
        samples.Add(fresh,fresh.Sources);
        check(samples.Shelf(QualityMode.Uhd,[fresh],f=>f.Sources).Count==1 && samples.For(title).Contains(2160),
            "new custom source can add a measured grade, duplicates do not inflate it");
        samples.Reset([],[],features);
        check(!samples.Cards.Any(),"clear evidence when sources change");
    }
}
