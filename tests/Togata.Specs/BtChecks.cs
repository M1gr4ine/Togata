using System.Text;
using Togata.Core;

internal static class BtChecks
{
    // Public directory metadata only. Never print or cache the resulting link.
    internal static async Task Scan(string folder)
    {
        var titles=BtDirectory.Read(folder,false);
        var sources=titles.SelectMany(t=>t.Listings).ToArray();
        using var client=Network.CreateClient();
        using var limit=new CancellationTokenSource(TimeSpan.FromMinutes(5));
        var reader=new BtDirectory(client);
        var available=new System.Collections.Concurrent.ConcurrentBag<BtListing>();
        async Task Station(IEnumerable<BtListing> group)
        {
            foreach(var item in group)
            {
                if(limit.IsCancellationRequested)return;
                try
                {
                    var options=await reader.ResolveAsync(item.Url,item,limit.Token);
                    int count=options.Count(o=>o.Quality==item.Quality && BtDirectory.HashMagnet(o.Magnet)!=null);
                    if(count>0)available.Add(item);
                    Console.WriteLine($"{item.Provider} {item.Year} {item.Title} options={count}");
                }
                catch(InvalidDataException e) when(e.Message.Contains("限流"))
                {Console.WriteLine(item.Provider+" rate limited, stopped");return;}
                catch(Exception ex){Console.WriteLine($"{item.Provider} {item.Title} {ex.GetType().Name}");}
                await Task.Delay(item.Provider=="YTS"?1350:620);
            }
        }
        await Task.WhenAll(sources.GroupBy(s=>s.Provider).Select(g=>Station(g)));
        Console.WriteLine($"unique {titles.Count(t=>t.Listings.Any(available.Contains))}/{titles.Length}, links {available.Count}/{sources.Length}");
        foreach(var group in available.GroupBy(x=>x.Provider))Console.WriteLine($"resolved {group.Key} {group.Count()}");
    }

    internal static async Task Run(string folder,Action<bool,string> check,bool online)
    {
        var titles=BtDirectory.Read(folder,false);
        var sources=titles.SelectMany(t=>t.Listings).ToArray();
        int expected=new[]{"bt-international","bt-russia","bt-qhd","bt-upgrades"}.Where(name=>File.Exists(Path.Combine(folder,"stations",name+".json"))).Sum(name=>
            System.Text.Json.JsonSerializer.Deserialize<System.Text.Json.JsonElement[]>(
                File.ReadAllBytes(Path.Combine(folder,"stations",name+".json")))!.Length);
        check(titles.Length>25 && sources.Length==expected &&
            sources.All(x=>!x.Url.Contains("magnet:") && BtDirectory.Host(x.Url)==x.Provider),
            $"BT candidates {titles.Length} titles, {sources.Length}/{expected} listings, Rutor={sources.Count(x=>x.Provider=="Rutor")}, YTS={sources.Count(x=>x.Provider=="YTS")}");
        var all=BtDirectory.Read(folder);
        var large=all.SelectMany(t=>t.Listings).Where(l=>l.GradeMask!=0).ToArray();
        check(all.Length==32647 && BtListing.Tiers.Select(grade=>all.Count(t=>t.Includes(grade)))
            .SequenceEqual(new[]{4847,9,31886,32316}),"deduplicated directory totals agree with the published inventory");
        check(large.Length==32637 && large.All(l=>l.DurationSeconds>=3600 && BtDirectory.Host(l.Url)=="YTS") &&
            large.Select(l=>l.Imdb).Distinct().Count()==large.Length &&
            all.All(t=>t.UpgradeFrom==0 || t.Includes("2160p") || t.Includes("1440p") ||
                t.UpgradeFrom==720 && t.Includes("1080p")),
            $"BT long films {all.Length} unique, expanded {large.Length}, upgrades {all.Count(t=>t.UpgradeFrom>0)}");
        foreach(string grade in BtListing.Tiers)
            Console.WriteLine($"BT {grade} {all.Count(t=>t.Includes(grade))} Russian {all.Count(t=>t.Includes(grade,true))}");
        var upgraded=all.Where(t=>t.Upgrade("",false)).ToList();
        check(upgraded.Count>=20 && upgraded.All(t=>!t.Upgrade("720p",false)) &&
            upgraded.Where(t=>t.UpgradeFrom==1080).All(t=>!t.Upgrade("1080p",false)) &&
            all.Any(t=>t.Matches("沙丘2") && t.Includes("2160p") && t.Includes("720p")),
            "only higher grades count as upgrade candidates");
        var dune=titles.Single(t=>t.Matches("沙丘2") && t.Matches("Dune Part Two 2024"));
        check(!dune.Matches("沙丘2 2021") && dune.Matches("tt15239678"),"BT title/IMDb/year");
        string hash=new string('a',40), good="magnet:?xt=urn:btih:"+hash;
        check(BtDirectory.HashMagnet(good+"&tr=http://127.0.0.1&ws=file://evil")=="magnet:?xt=urn:btih:"+hash.ToUpperInvariant() &&
            BtDirectory.HashMagnet("magnet:?xt=urn:btih:hello")==null &&
            BtDirectory.Host("https://rutor.info.evil.example/torrent/10")=="" &&
            BtDirectory.Host("https://user@rutor.info/torrent/11/")=="" &&
            BtDirectory.Host("https://rutor.info/torrent/11/?redirect=https://example.org/")=="","BT directory host checks, magnet isolation");
        string sample=$"<tr class=\"tum\"><td><a href=\"{good}&amp;tr=bad\">m</a><a href=\"/torrent/123/test\">Dune: Part Two (2024) 2160p</a></td><td>10.3&nbsp;GB</td><td><span class=\"green\">&nbsp;23</span></td></tr>";
        var option=BtDirectory.ParseRussian(sample,"Dune Part Two",2024).Single();
        check(option.Seeds==23 && option.Quality=="2160p" && option.Size=="10.3 GB" && !option.Magnet.Contains("&") &&
           BtDirectory.ParseRussian(sample.Replace("2160p","480p"),"Dune",2024).Length==0 &&
           BtDirectory.ParseRussian(sample.Replace("2160p","1080p"),"Dune",2024).Single().Quality=="1080p" &&
           BtDirectory.ParseRussian(sample.Replace("2160p","1440p"),"Dune",2024).Single().Quality=="1440p" &&
           BtDirectory.ParseRussian(sample,"Dune",2021).Length==0,"BT filter 4K/2K labels and versions");
        string header="<td class=\"pcatHead\">HD, UHD и 3D Кино<h2><a href=\"viewtopic.php?t=11\">Test (2023) 1440p</a></h2></td>";
        string entry=header.Replace("t=11","t=12")+$"<a href=\"{good}\">m</a><span class=\"seed tit-b\">4</span>";
        check(BtDirectory.ParseNnm(header+entry,"Test",2023,"12","1440p").Single().Seeds==4 &&
            BtDirectory.ParseNnm(entry.Replace("1440p","1440p [4K, HDR10]"),"Test",2023,"12","1440p").Length==1 &&
            BtDirectory.ParseNnm(header+entry,"Test",2023,"11","1440p").Length==0 &&
            BtDirectory.ParseNnm(entry,"Test",2024).Length==0 &&
            BtDirectory.ParseNnm(entry,"Test",2023,"12","2160p").Length==0 &&
            BtDirectory.ParseNnm(entry+"<a href=\""+good+"\">m</a>","Test",2023).Length==0,
            "NNM exact topic, title, year, grade and single magnet in the same listing");
        var json=Encoding.UTF8.GetBytes("{\"data\":{\"movies\":[{\"title\":\"F1\",\"year\":2025,\"imdb_code\":\"tt16311594\",\"torrents\":[{\"quality\":\"2160p\",\"hash\":\""+hash+"\",\"seeds\":57}]}]}}");
        check(BtDirectory.ParseYts(json,"tt16311594",2025).Single().Seeds==57 &&
            BtDirectory.ParseYts(json,"tt0000000",2025).Length==0,"YTS exact IMDb and year");
        string timed=Encoding.UTF8.GetString(json).Replace("\"year\":2025","\"year\":2025,\"runtime\":125");
        foreach(string grade in BtListing.Tiers)
        {
            byte[] sampleJson=Encoding.UTF8.GetBytes(timed.Replace("2160p",grade));
            check(BtDirectory.ParseYts(sampleJson,"tt16311594",2025,7500).Single().Quality==grade &&
                BtDirectory.ParseYts(sampleJson,"tt16311594",2025,3600).Length==0,"feature runtime and "+grade);
        }
        check(BtDirectory.ParseYts(Encoding.UTF8.GetBytes(timed.Replace("125","59")),"",2025).Length==0,
            "reject short films in directory search");
        if(!online)return;
        using var client=Network.CreateClient();
        using var clock=new CancellationTokenSource(TimeSpan.FromSeconds(90));
        var reader=new BtDirectory(client);
        var test=sources.Where(x=>x.Provider=="NNM-Club" && x.Quality=="1440p")
            .Concat(sources.Where(x=>x.Provider=="Rutor" && x.UpgradeFrom>0).Take(5))
            .Concat(sources.Where(x=>x.Provider=="NNM-Club" && x.Quality=="2160p").Take(3))
            .Concat(all.SelectMany(t=>t.Listings).Where(x=>new[]{"Dune: Part Two","F1","Oppenheimer","Inside Out 2","Avatar: The Way of Water"}.Contains(x.OriginalTitle)))
            .Concat(large.Where(l=>l.Quality=="1080p").Take(3)).DistinctBy(l=>l.Url);
        foreach(var hit in test)
        {
            try
            {
                await Task.Delay(900,clock.Token);
                var result=await reader.ResolveAsync(hit.Url,hit,clock.Token);
                Console.WriteLine($"lookup {hit.Provider} {hit.Title} {hit.Year} -> {result.Length} {string.Join(", ",result.Select(x=>x.Description))}");
            }
            catch(Exception e){Console.WriteLine($"unavailable {hit.Provider} {hit.Title} {e.GetType().Name} {e.Message}");}
        }
        foreach(var input in new[]{"Dune Part Two","Oppenheimer"})
        {
            var options=await reader.SearchAsync(input,0,true,clock.Token);
            Console.WriteLine($"live Rutor search {input}: {options.Length} options");
        }
        var search=await reader.SearchNnmAsync("Haunted Mansion",2023,clock.Token);
        Console.WriteLine($"NNM-Club live search: {search.Length}, 2K={search.Count(x=>x.Quality=="1440p")}");
        var nnm=await reader.ResolveAsync("https://nnmclub.to/forum/viewtopic.php?t=1680905",null,clock.Token);
        Console.WriteLine($"NNM-Club public listing: {nnm.Length} options");
    }
}
