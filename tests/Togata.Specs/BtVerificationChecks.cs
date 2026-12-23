using Togata.Core;

internal static class BtVerificationChecks
{
    private static readonly DateTimeOffset Now=new(2026,1,31,12,0,0,TimeSpan.Zero);
    private static BtListing Listing(string title="测试长片",string original="Sample Film",int year=2024,
        string quality="2160p",int seconds=7200,int mask=12,int upgrade=0,string url="https://rutor.info/torrent/123/film") =>
        new(title,original,year,"tt1234567",url,quality,"Rutor",10,8,null,seconds,mask,upgrade);
    private static BtOption Option(string quality="2160p",char hash='a',string provider="Rutor") =>
        new("synthetic",provider,quality,"magnet:?xt=urn:btih:"+new string(hash,40),5);
    private static Film Film(string title="测试长片",string original="Sample Film",int year=2024,
        int seconds=7200,Origin origin=Origin.Classics,string id="test:movie") =>
        new(){Id=id,Title=title,OriginalTitle=original,Year=year,DurationSeconds=seconds,Origin=origin};
    private static BtTitle Title(BtListing listing)=>new(listing.Title,listing.OriginalTitle,listing.Year,[listing]);

    public static void Run(string content,Action<bool,string> check)
    {
        var listing=Listing();
        var option=Option();
        var a=BtMeasurement.Observe(listing,option,3840,1608,7200,Now);
        var b=BtMeasurement.Observe(listing,Option("1440p",'b'),2560,1440,7200,Now);
        check(a!=null && b!=null && a.Valid(listing,Now) && b.Valid(listing,Now) &&
            a.Matches(option) && !a.Matches(Option("2160p",'c')) &&
            !a.Matches(option with {Quality="1440p"}) && !a.Matches(option with {Provider="NNM-Club"}),
            "BT actual 4K and 2K observations bind provider, grade and release fingerprint");
        var uhd=a!;
        var qhd=b!;
        check(uhd.Fingerprint.Length==64 && uhd.Fingerprint.All(char.IsAsciiHexDigitLower) &&
            !uhd.Fingerprint.Contains(new string('a',40)) &&
            BtMeasurement.FingerprintOf(option.Magnet+"&tr=https://tracker.example") == uhd.Fingerprint &&
            BtMeasurement.FingerprintOf("magnet:?xt=urn:btih:not-a-hash")==null &&
            BtMeasurement.FingerprintOf("https://example.org/video")==null &&
            BtMeasurement.Observe(listing,Option(provider:"NNM-Club"),3840,2160,7200,Now)==null,
            "BT fingerprint is stable for the same release and rejects invalid input");

        check(BtMeasurement.Observe(listing,option,1920,1080,7200,Now)==null &&
            BtMeasurement.Observe(listing,option,3840,2160,3599,Now)==null &&
            BtMeasurement.Observe(listing with {DurationSeconds=0},option,3840,2160,3599,Now)==null &&
            BtMeasurement.Observe(listing with {DurationSeconds=0},option,3840,2160,3600,Now)!=null &&
            BtMeasurement.Observe(listing,option,3840,2160,36001,Now)==null &&
            BtMeasurement.Observe(listing,option,0,2160,7200,Now)==null &&
            BtMeasurement.Observe(listing,Option("720p"),1280,720,7200,Now)==null &&
            !uhd.Valid(listing with {Url="https://rutor.info.evil.example/torrent/123"},Now),
            "BT measurements reject wrong grades, invalid dimensions, runtimes and hosts");
        check(!uhd.Valid(listing with {Title="other"},Now) &&
            !uhd.Valid(listing with {OriginalTitle="Other Film"},Now) &&
            !uhd.Valid(listing with {Year=2023},Now) &&
            !uhd.Valid(listing with {Imdb="tt9876543"},Now) &&
            !uhd.Valid(listing with {DurationSeconds=5000},Now) &&
            !(uhd with {Fingerprint=new string('G',64)}).Valid(listing,Now) &&
            !(uhd with {Fingerprint=new string('A',64)}).Valid(listing,Now),
            "BT measurement identity and fingerprint are checked, including cut mismatch");
        check(uhd.Fresh(Now.AddDays(29)) && !uhd.Fresh(Now.AddDays(30)) &&
            !uhd.Fresh(Now.AddTicks(-1)) &&
            !(uhd with {CheckedAt=Now.AddDays(-30)}).Valid(listing,Now) &&
            !(uhd with {CheckedAt=Now.AddSeconds(1)}).Valid(listing,Now),
            "BT observations reject future and 30-day-old records");

        string temp=Path.Combine(Path.GetFullPath("artifacts/bt-index-spec"),"files-"+Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(temp);
        string path=Path.Combine(temp,"measurements.json");
        try
        {
            var ordinary=Film(title:"原片中文名",origin:Origin.Community) with {Indexed=true};
            Film Session(string input)=>new(){Id="bt:"+Guid.NewGuid().ToString("N"),Title="测试电影",
                Origin=Origin.Personal,Sources=[new(){Url="bt:temporary",TorrentInput=input}]};
            var first=Session(option.Magnet+"&tr=private&dn=hidden");
            var second=Session(Option("1080p",'b').Magnet);
            var card=BtWatchlist.Card(first,null,Title(listing),[ordinary]);
            var another=BtWatchlist.Card(second,null,Title(listing),[ordinary]);
            var profile=new Profile {SelectedSites=[]};
            check(profile.Toggle(card) && BtWatchlist.IsBookmark(card) && card.Identity==ordinary.Identity &&
                profile.IsSaved(another) && profile.IsSaved(ordinary) && profile.Watchlist.Count==1 &&
                ReferenceEquals(BtWatchlist.Card(second,ordinary,Title(listing),[]),ordinary) &&
                ReferenceEquals(BtWatchlist.Card(ordinary,null,null,[]),ordinary),
                "ordinary and BT variants use one watchlist identity");
            var profileFile=new ProfileFile(temp);
            profileFile.Save(profile);
            var serialized=File.ReadAllText(Path.Combine(temp,"library.json"));
            var loaded=profileFile.Load();
            check(profileFile.LoadedExisting && loaded.Watchlist.Count==1 && loaded.IsSaved(ordinary) &&
                loaded.History.Count==0 && !serialized.Contains("magnet:") && !serialized.Contains("bt:") &&
                !serialized.Contains(new string('a',40)) && !serialized.Contains("hidden") &&
                !loaded.Toggle(ordinary) && loaded.Watchlist.Count==0 && loaded.Toggle(ordinary) && !loaded.Toggle(another),
                "BT watchlist survives restart without session URLs or history, removable from either source");
            loaded.Record(card,769.25,7200,false);
            profileFile.Save(loaded);
            var continued=profileFile.Load();
            var progress=continued.Find(another);
            check(progress?.Position==769.25 && continued.Find(ordinary)==progress &&
                QualityPolicy.OpenPosition(progress,7200,7200)==764.25 &&
                QualityPolicy.OpenPosition(progress,7200,0)==764.25 &&
                QualityPolicy.OpenPosition(progress,7200,7200,fromStart:true)==0 &&
                QualityPolicy.OpenPosition(progress,7200,7200,startAt:120.5,markDuration:7200)==120.5 &&
                QualityPolicy.OpenPosition(progress,7200,7220)==0,
                "BT and ordinary cards share the actual timestamp and rewind only on automatic reopen");
            continued.Record(another,4,7200,false);
            check(continued.History.Count==1 && QualityPolicy.OpenPosition(continued.Find(ordinary),7200,7200)==0,
                "opening before five seconds clamps to zero");
            continued.Record(another,7200,7200,true);
            continued.Remember=false;
            continued.Record(another,30,7200,false);
            check(continued.Find(ordinary)?.Finished==true && QualityPolicy.OpenPosition(continued.Find(ordinary),7200,7200)==0,
                "finished films restart and disabled history does not record BT playback");
            var standalone=BtWatchlist.Card(first,null,null,[]);
            var local=BtWatchlist.Card(Session(@"C:\personal-folder\test.torrent"),null,null,[]);
            loaded.Toggle(standalone);
            loaded.Toggle(local);
            profileFile.Save(loaded);
            serialized=File.ReadAllText(Path.Combine(temp,"library.json"));
            var reopened=profileFile.Load();
            check(reopened.Watchlist.Count==2 && BtWatchlist.IsLocalFile(reopened.Watchlist[0]) &&
                BtWatchlist.Magnet(reopened.Watchlist[1])==BtDirectory.HashMagnet(option.Magnet) &&
                !serialized.Contains("personal-folder") && !serialized.Contains("private") &&
                !serialized.Contains("hidden") && !serialized.Contains("bt:temporary"),
                "manual BT bookmarks retain no tracker parameters, temporary keys or local paths");

            check(BtMeasurement.Read(path).Length==0,"missing BT measurements load as empty");
            BtMeasurement.Save(path,[uhd,qhd]);
            var data=File.ReadAllText(path);
            var read=BtMeasurement.Read(path);
            check(read.SequenceEqual([uhd,qhd]) && !data.Contains("magnet:",StringComparison.OrdinalIgnoreCase) &&
                !data.Contains(new string('a',40)) && !Directory.GetFiles(temp,"*.tmp").Any(),
                "BT measurements round trip without magnet or leftover temporary files");
            BtMeasurement.Save(path,[qhd]);
            check(BtMeasurement.Read(path).SequenceEqual([qhd]),"BT measurements replace the previous file");
            File.WriteAllText(path,"{malformed");
            check(BtMeasurement.Read(path).Length==0,"malformed BT measurements load as empty");
            using(var file=new FileStream(path,FileMode.Create,FileAccess.Write))file.SetLength(16*1024*1024+1);
            check(BtMeasurement.Read(path).Length==0,"oversized BT measurements load as empty");
        }
        finally
        {
            File.Delete(Path.Combine(temp,"library.json"));
            if(File.Exists(path))File.Delete(path);
            Directory.Delete(temp);
        }

        var movie=Film();
        var existingHd=new MovieSource{Url="https://example.org/film.mp4",Provider="Classics",Width=1920,Height=1080,
            DurationSeconds=7200,Measured=true,Verified=true};
        movie=movie with {Sources=[existingHd]};
        var overlay=new BtVerifiedIndex([Title(listing)],[uhd,qhd],[movie],Now);
        var routes=overlay.For(movie,Now).ToArray();
        check(overlay.Films.Count==1 && overlay.Films[0].Id==movie.Id && overlay.Records.Count==2 &&
            routes.Length==2 && routes.All(s=>s.BtEdition!=null && s.Verified && s.Measured && s.Provider=="BT"),
            "BT verification augments an existing film and retains its identity");
        var all=movie.Sources.Concat(routes).ToArray();
        check(QualityPolicy.VerifiedGrades(movie,all).SequenceEqual([2160,1440,1080]) &&
            QualityPolicy.HasGrade(movie,QualityMode.Uhd,all) &&
            QualityPolicy.HasGrade(movie,QualityMode.Qhd,all) &&
            !QualityPolicy.HasGrade(movie,QualityMode.Economy,all) &&
            QualityPolicy.CheckedRoute(movie,QualityMode.Uhd,all)?.BtEdition!=null &&
            QualityPolicy.ShelfRoute(movie,QualityMode.Qhd,all)?.BtEdition!=null,
            "verified BT upgrades populate 4K and 2K badges and shelf routes");
        var indexed=movie with {Indexed=true,Origin=Origin.Community,Sources=[]};
        var direct=movie with {Sources=[existingHd]};
        check(ReferenceEquals(BtRouteMatch.LibraryCard(Title(listing),[indexed,direct]),direct) &&
            ReferenceEquals(BtRouteMatch.LibraryCard(Title(listing),[indexed]),indexed),
            "BT library matching accepts indexed cards and prefers a resolved direct card for the same identity");
        check(BtRouteMatch.LibraryCard(Title(listing),[movie with {Origin=Origin.Personal}])==null &&
            BtRouteMatch.LibraryCard(Title(listing),[movie with {Year=2023}])==null &&
            BtRouteMatch.LibraryCard(Title(listing),[movie with {DurationSeconds=0}])==null &&
            BtRouteMatch.LibraryCard(Title(listing),[movie with {DurationSeconds=7291}])==null &&
            BtRouteMatch.LibraryCard(Title(listing with {DurationSeconds=0}),[movie])==null,
            "BT library matching requires non-personal exact year and known close feature lengths");
        check(BtRouteMatch.LibraryCard(Title(listing),[movie,movie with {Id="other",Title="另一片名"}])==null &&
            BtRouteMatch.LibraryCard(Title(listing),[movie,movie with {Id="other",DurationSeconds=7270}])==null &&
            BtRouteMatch.LibraryCard(Title(listing),[movie with {Title="毫不相关",OriginalTitle="Unrelated"}])==null,
            "ambiguous identities, conflicting cuts and unrelated names never attach BT to a library card");
        var candidate=Title(listing);
        var index = new BtTitleIndex([candidate]);
        check(ReferenceEquals(index.DirectoryTitle(movie),candidate) &&
            ReferenceEquals(index.DirectoryTitle(movie with {Title="别名",DurationSeconds=7290}),candidate) &&
            index.DirectoryTitle(movie with {DurationSeconds=7291})==null &&
            index.DirectoryTitle(movie with {Year=2023})==null &&
            index.DirectoryTitle(movie with {Origin=Origin.Personal})==null &&
            index.DirectoryTitle(movie with {DurationSeconds=600})==null,
            "directory candidate matches name, year and minute-rounded length, rejecting different cuts and personal media");
        var unknownLength=Title(listing with {DurationSeconds=0});
        var unknownIndex = new BtTitleIndex([unknownLength]);
        check(ReferenceEquals(unknownIndex.DirectoryTitle(movie),unknownLength) &&
            ReferenceEquals(index.DirectoryTitle(movie with {DurationSeconds=0}),candidate) &&
            unknownIndex.DirectoryTitle(movie with {OriginalTitle="Other"})==null &&
            index.DirectoryTitle(movie with {OriginalTitle="",DurationSeconds=0})==null,
            "unknown length requires agreement on the original title");
        var conflictingTitle=new BtTitle(listing.Title,listing.OriginalTitle,listing.Year,
            [listing,listing with {DurationSeconds=8000,Url="https://rutor.info/torrent/124/other"}]);
        var aliasTitle=new BtTitle("译名","Another",2024,
            [listing with {Title="译名",OriginalTitle="Another"},listing with {Title="测试长片",OriginalTitle="Sample Film"}]);
        var ambiguousIndex = new BtTitleIndex([candidate, aliasTitle]);
        check(index.UpgradeFor(movie) == candidate && ambiguousIndex.UpgradeFor(movie) == null &&
            index.UpgradeFor(movie with { Year = 2023 }) == null &&
            index.UpgradeFor(movie with { DurationSeconds = 7291 }) == candidate &&
            index.UpgradeFor(movie with { DurationSeconds = 8000 }) == null &&
            new BtTitleIndex([Title(listing with { GradeMask = 2 })]).UpgradeFor(movie) == null,
            "manual upgrades require a unique higher tier in the same year and allow catalogue runtime rounding");
        check(new BtTitleIndex([conflictingTitle]).DirectoryTitle(movie)==null &&
            ambiguousIndex.DirectoryTitle(movie)==null &&
            ReferenceEquals(new BtTitleIndex([aliasTitle]).DirectoryTitle(movie),aliasTitle) &&
            new BtTitleIndex([Title(listing with {DurationSeconds=500})]).DirectoryTitle(movie)==null &&
            index.DirectoryTitle(movie with {Title="无关",OriginalTitle="Other"})==null,
            "directory candidate rejects ambiguous identities, conflicting cuts and unrelated names, while recognizing listing aliases");
        var current=new MovieSource {TorrentOption=option,TorrentInput=option.Magnet,Width=3840,Height=2160};
        var same=Option("2160p",'b') with {Seeds=3};
        var sameFast=Option("2160p",'c') with {Seeds=30};
        var lower=Option("1080p",'d') with {Seeds=200};
        var choices=BtRouteMatch.Alternatives(current,[(option,listing),(same,listing),(sameFast,listing),
            (same with {Provider="another",Magnet=same.Magnet+"&tr=https://example.org",Seeds=1},listing),
            (lower,listing),(Option("2160p",'e') with {Magnet="bad"},listing)]);
        check(choices.Select(x=>x.Option.Magnet).SequenceEqual([sameFast.Magnet,same.Magnet,lower.Magnet]),
            "BT alternatives exclude current and invalid hashes, deduplicate and prefer same grade then reported seeders");
        var base32=Option() with {Magnet="magnet:?xt=urn:btih:"+new string('A',32)};
        var zero=Option(hash:'0');
        check(BtRouteMatch.Alternatives(new MovieSource {TorrentInput=zero.Magnet},[(base32,listing)]).Count==0 &&
            BtRouteMatch.Alternatives(new MovieSource {BtEdition=new BtEdition(listing,uhd)},[(option,listing)]).Count==0,
            "BT alternatives filter current base32 or measured release by canonical fingerprint");
        var session=routes[0].BtEdition!.PlaybackSession(indexed);
        var stream=session.Sources.Single();
        check(session.Origin==Origin.Personal && !session.Indexed && session.Id.StartsWith("bt:") &&
            stream.Provider=="" && stream.Url==session.Id && stream.TorrentInput==session.Id &&
            stream.BtEdition==routes[0].BtEdition && !stream.Local && !stream.IsHls &&
            !Catalog.AllowsCache(stream) && !overlay.For(session,Now).Any(),
            "approved BT playback opens a transient route independent of selected HTTP providers");
        check(QualityPolicy.HasGrade(indexed,QualityMode.Uhd,routes) &&
            QualityPolicy.ShelfRoute(indexed,QualityMode.Uhd,routes)!=null &&
            !QualityPolicy.HasGrade(indexed,QualityMode.Uhd,
                [routes[0] with {BtEdition=null}]),
            "indexed metadata may expose only actual BT editions, not arbitrary labels");
        check(!overlay.For(movie,Now.AddDays(30)).Any() &&
            overlay.ActiveFilms(Now).Count==1 && overlay.ActiveFilms(Now.AddDays(30)).Count==0 &&
            !overlay.For(movie with {Year=2023},Now).Any() &&
            !overlay.For(movie with {DurationSeconds=4000},Now).Any() &&
            !overlay.For(movie with {DurationSeconds=100},Now).Any() &&
            !overlay.For(movie with {Origin=Origin.Personal},Now).Any(),
            "expired records, remakes, different cuts, shorts and personal files cannot inherit BT grades");
        check(overlay.For(movie with {DurationSeconds=7260},Now).Count()==2 &&
            overlay.For(movie with {DurationSeconds=7290},Now).Count()==2 &&
            !overlay.For(movie with {DurationSeconds=7291},Now).Any(),
            "minute-rounded runtime permits 90 seconds but does not merge a wider difference");
        var ambiguous=movie with {Id="test:ambiguous",Title="另一片名"};
        var rejected=new BtVerifiedIndex([Title(listing)],[uhd],[movie,ambiguous],Now);
        check(rejected.Records.Count==0 && rejected.Films.Count==0,
            "ambiguous same-year aliases do not choose an existing film");
        var separate=new BtVerifiedIndex([Title(listing)],[uhd],[movie with {DurationSeconds=4000}],Now);
        check(separate.Films.Count==1 && separate.Films[0].Id.StartsWith("bt-film:",StringComparison.Ordinal) &&
            separate.Films[0].Identity!=movie.Identity && separate.For(separate.Films[0],Now).Any() &&
            !separate.For(movie with {DurationSeconds=4000},Now).Any(),
            "different cuts get a separate film, never an inherited route");
        var conflicting=new BtVerifiedIndex([Title(listing)],[uhd],
            [movie,movie with {Id="test:other-cut",DurationSeconds=7290}],Now);
        check(conflicting.Films.Count==1 && conflicting.Films[0].Id.StartsWith("bt-film:",StringComparison.Ordinal) &&
            conflicting.Films[0].Identity!=movie.Identity && conflicting.For(conflicting.Films[0],Now).Any() &&
            !conflicting.For(movie,Now).Any() && !conflicting.For(movie with {DurationSeconds=7290},Now).Any(),
            "same title and year with conflicting runtimes keeps a separately accessible BT edition");
        var noKnown=new BtVerifiedIndex([Title(listing)],[uhd],[],Now);
        check(noKnown.Films.Count==1 && noKnown.Films[0].Indexed && noKnown.Films[0].DurationSeconds==7200 &&
            noKnown.For(noKnown.Films[0],Now).Single().BtEdition!=null,
            "new verified feature produces one usable indexed film");
        var enabled=Film("站点中文名","Sample Film",2024,7200,Origin.Classics,"test:station");
        var rebound=new BtVerifiedIndex([Title(listing)],noKnown.Records,[enabled],Now);
        var disabled=new BtVerifiedIndex([Title(listing)],rebound.Records,[],Now);
        check(!noKnown.For(enabled,Now).Any() && rebound.Films.Single().Id==enabled.Id &&
            rebound.For(enabled,Now).Count()==1 && disabled.Films.Single().Id.StartsWith("bt-film:",StringComparison.Ordinal) &&
            disabled.For(disabled.Films.Single(),Now).Count()==1,
            "source enable and disable rebinds shared original-title aliases without losing the verified edition");
        var staleIndex=new BtVerifiedIndex([Title(listing)],[uhd with {CheckedAt=Now.AddDays(-30)}],[movie],Now);
        check(staleIndex.Films.Count==0 && staleIndex.Records.Count==0,"expired BT observations do not enter the index");

        var hd=Title(listing);
        var economy=Title(Listing("次级片","Economy Film",2022,seconds:7200,url:"https://rutor.info/torrent/124/economy"));
        var unknown=Title(Listing("未实测","Unknown Film",2023,seconds:7200,url:"https://rutor.info/torrent/125/unknown"));
        var tiny=Title(Listing("短片","Tiny Film",2023,seconds:600,url:"https://rutor.info/torrent/126/tiny"));
        var wrong=Film("错误片","Unknown Film",2020,7200,id:"test:wrong");
        var personal=Film("未实测","Unknown Film",2023,7200,Origin.Personal,"test:local");
        var queue=BtVerifiedIndex.Plan([hd,economy,unknown,tiny],[(movie,1080),(Film("次级片","Economy Film",2022),720),
            (wrong,720),(personal,720)],[]).ToArray();
        check(queue.Count(x=>x.Upgrade && x.Quality=="2160p")==2 &&
            queue.Count(x=>x.Upgrade && x.Quality=="1440p")==2 &&
            queue.Where(x=>x.Film==unknown).All(x=>!x.Upgrade) &&
            queue.All(x=>x.Film!=tiny) &&
            queue.Take(4).All(x=>x.Upgrade) && queue.Skip(4).All(x=>!x.Upgrade),
            "planned 4K and 2K upgrades prioritize 720p and 1080p features, not unknown/short/personal");
        var measuredQueue=BtVerifiedIndex.Plan([hd],[(movie,1080)],[uhd]).ToArray();
        check(!measuredQueue.Any(x=>x.Quality=="2160p") &&
            measuredQueue.Any(x=>x.Quality=="1440p" && !x.Upgrade),
            "already measured 4K is not queued again and 2K is not a priority upgrade");

        var samples=StationGrades.Read(content);
        var features=CinemaIndex.ReadFeatures(content);
        var sampleGrades=(from f in features
            join s in samples on (f.Title,f.Year) equals (s.Title,s.Year)
            where Catalog.SameCut(f.DurationSeconds,s.Seconds)
            select (Film:f,Tier:VideoQuality.Tier(s.Width,s.Height))).ToArray();
        var real=BtDirectory.Read(content);
        CheckPlaybackMenu(real.Single(t=>t.Listings.Any(l=>l.Imdb=="tt15398776")),check);
        var ballerina=real.Single(t=>t.Listings.Any(l=>l.Imdb=="tt7181546"));
        var rules=Imports.Rules(File.ReadAllText(Path.Combine(content,"sources.json"))).ToArray();
        var directory=SiteIndex.Load(content,rules).Browse(rules,features);
        var realCard=BtRouteMatch.LibraryCard(ballerina,Catalog.Load(content).Concat(features).Concat(directory));
        check(ballerina.Year==2025 && ballerina.Listings.Any(l=>l.Provider=="YTS") &&
            ballerina.Listings.Any(l=>l.Provider=="Rutor") && realCard is {Year:2025} &&
            realCard.Title=="疾速追杀：芭蕾杀姬",
            "real Ballerina YTS and Rutor directory matches its original library card");
        check(realCard!=null && ReferenceEquals(new BtTitleIndex(real).DirectoryTitle(realCard),ballerina),
            "real library Ballerina matches its local BT directory title");
        var plans=BtVerifiedIndex.Plan(real,sampleGrades,[]).ToArray();
        int up4=plans.Count(x=>x.Upgrade && x.Quality=="2160p");
        int up2=plans.Count(x=>x.Upgrade && x.Quality=="1440p");
        check(plans.All(p=>p.Film.Includes(p.Quality)) &&
            plans.All(p=>!p.Upgrade || p.Quality is "2160p" or "1440p") &&
            plans.Select(p=>p.Key).Distinct().Count()==plans.Length &&
            !plans.SkipWhile(p=>p.Upgrade).Any(p=>p.Upgrade),
            $"real offline queue honors advertised tiers, uniqueness and upgrade order, priority 4K={up4} 2K={up2}");
        var known=sampleGrades.SelectMany(x=>new[]{Display.Key(x.Film.Title),Display.Key(x.Film.OriginalTitle)}
            .Where(n=>n.Length>0).Distinct().Select(n=>(Name:n,x.Film,x.Tier))).ToLookup(x=>(x.Name,x.Film.Year));
        int Previous(BtProbeTarget item)=>item.Film.Listings.SelectMany(l=>new[]{Display.Key(l.Title),Display.Key(l.OriginalTitle)})
            .Distinct().SelectMany(n=>known[(n,item.Film.Year)])
            .Where(x=>Catalog.SameCut(x.Film.DurationSeconds,item.Film.Minutes*60))
            .Select(x=>x.Tier).Append(item.Film.UpgradeFrom).DefaultIfEmpty().Max();
        int[] previous=plans.Where(p=>p.Upgrade).Select(Previous).ToArray();
        check(previous.All(p=>p is 720 or 1080),"real priority queue comes from 720p/1080p baselines");
        int Priority(string quality,int tier)=>plans.Count(p=>p.Upgrade && p.Quality==quality && Previous(p)==tier);
        Console.WriteLine($"BT offline queue plans={plans.Length} priority_4k={up4} priority_2k={up2} " +
            $"4k_from_720p={Priority("2160p",720)} 4k_from_1080p={Priority("2160p",1080)} " +
            $"2k_from_720p={Priority("1440p",720)} 2k_from_1080p={Priority("1440p",1080)} " +
            $"other_4k={plans.Count(p=>!p.Upgrade && p.Quality=="2160p")} other_2k={plans.Count(p=>!p.Upgrade && p.Quality=="1440p")}");
    }

    // Reuse the shipped listings and simulated release identities. A disappearing
    // web result must not remove the previous selection from this playback.
    private static void CheckPlaybackMenu(BtTitle title,Action<bool,string> check)
    {
        var yts=title.Listings.Single(l=>l.Provider=="YTS");
        var rutor=title.Listings.First(l=>l.Provider=="Rutor");
        var card=Film("奥本海默","Oppenheimer",2023,10860);
        var four=Option(provider:"YTS");
        var hd=Option("1080p",'b',"YTS");
        var hd2=Option("1080p",'c',"YTS");
        var sd=Option("720p",'d',"YTS");
        var other=Option("2160p",'e');
        var direct=new MovieSource {Url="https://example.org/movie.mp4",Width=1920,Height=1080};
        var measured=BtMeasurement.Observe(yts,four,3840,2160,10822,Now)!;
        var edition=new BtEdition(yts,measured);
        var versions=new[]{edition.Route};
        var current=new MovieSource {TorrentInput=hd.Magnet,TorrentOption=hd};
        var session=new Togata.App.BtRouteContext(title,card);
        session.Retain(four,yts);
        check(!session.HasResults(yts) && session.Choices(current,versions).Single().Edition==edition,
            "Oppenheimer 1080p can return to verified YTS 4K before a directory response");
        session.Remember([hd,hd2,sd,four,four with {Seeds=5}],yts);
        session.Remember([other],rutor);
        session.Retain(hd,yts);
        var choices=session.Choices(current,versions).ToArray();
        check(choices.Length==4 && choices[0].Edition==edition &&
            choices.Any(c=>c.Option==hd2) && choices.Any(c=>c.Option==other) && choices.Any(c=>c.Option==sd),
            "BT 1080p lists the other 1080p, 720p, YTS 4K and Rutor 4K, with no duplicate for the current release");
        var ordinary=session.Choices(direct,versions).ToArray();
        check(ordinary.Length==5 && ordinary[0].Edition==edition && ordinary[1].Option==other &&
            ordinary.Count(c=>c.Option?.Quality=="1080p")==2,
            "direct 1080p retains both YTS 1080p variants and a single verified YTS 4K return");
        var back=edition.PlaybackSession(card).Sources[0];
        check(session.Choices(back,versions).All(c=>c.Fingerprint!=measured.Fingerprint) &&
            session.Choices(back,versions).First().Option==other && session.Choices(back,versions).Any(c=>c.Option==hd),
            "previous 1080p stays available without outranking another 4K release or duplicating the active release");
        check(session.KnownListing(four with {Seeds=72})==yts &&
            session.KnownListing(four with {Provider="Rutor"})==null && session.KnownListing(Option(hash:'f'))==null,
            "search more can only reconnect a matching release and provider to the original film");
        session.BeginRefresh();
        check(!session.HasResults(yts) && !session.HasResults(rutor) && session.Choices(current,[]).Single().Option==four,
            "refresh keeps an explicit return even while a new directory response is pending");
        session.Remember([hd],yts);
        check(session.Choices(current,[]).Single().Option==four,
            "partial refresh cannot erase previously selected 4K even without an active measurement");
        session.Remember([other,four with {Provider="Rutor"}],rutor);
        check(session.Choices(current,versions).Count(c=>c.Fingerprint==measured.Fingerprint)==2,
            "a mirrored release retains both provider labels when switching back");
        check(!new Togata.App.BtRouteContext(title,card).Choices(direct,[]).Any(),
            "new playback never inherits temporary routes");
    }
}
