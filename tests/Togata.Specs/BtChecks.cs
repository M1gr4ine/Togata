using System.Text;
using System.Net;
using System.Text.Json;
using Togata.Core;

internal static class BtChecks
{
    private sealed class ManifestEndpoint : HttpMessageHandler
    {
        public List<Uri> Requests {get;}=[];
        public List<HttpMethod> Methods {get;}=[];
        public Func<CancellationToken,Task<HttpResponseMessage>> Reply {get;set;}=
            _=>Task.FromResult(new HttpResponseMessage(HttpStatusCode.ServiceUnavailable));
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken token)
        {
            token.ThrowIfCancellationRequested();
            Requests.Add(request.RequestUri!);
            Methods.Add(request.Method);
            return Reply(token);
        }
    }

    // StreamContent must enforce its limit even when the server omits Content-Length.
    private sealed class NonSeekableBytes(byte[] bytes) : Stream
    {
        private readonly MemoryStream stream=new(bytes,false);
        public override bool CanRead=>true;
        public override bool CanSeek=>false;
        public override bool CanWrite=>false;
        public override long Length=>throw new NotSupportedException();
        public override long Position {get=>throw new NotSupportedException();set=>throw new NotSupportedException();}
        public override void Flush() {}
        public override int Read(byte[] buffer,int offset,int count)=>stream.Read(buffer,offset,count);
        public override Task<int> ReadAsync(byte[] buffer,int offset,int count,CancellationToken token)=>
            stream.ReadAsync(buffer,offset,count,token);
        public override ValueTask<int> ReadAsync(Memory<byte> buffer,CancellationToken token=default)=>
            stream.ReadAsync(buffer,token);
        public override long Seek(long offset,SeekOrigin origin)=>throw new NotSupportedException();
        public override void SetLength(long value)=>throw new NotSupportedException();
        public override void Write(byte[] buffer,int offset,int count)=>throw new NotSupportedException();
        protected override void Dispose(bool disposing){if(disposing)stream.Dispose();base.Dispose(disposing);}
    }

    private sealed class CountingEndpoint(Func<int,CancellationToken,Task<HttpResponseMessage>> reply):HttpMessageHandler
    {
        private int count;
        internal int Count=>Volatile.Read(ref count);
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken token)=>
            reply(Interlocked.Increment(ref count),token);
    }

    private static async Task SharedChecks(Action<bool,string> check)
    {
        static HttpResponseMessage Reply(string body,HttpStatusCode status=HttpStatusCode.OK)=>
            new(status){Content=new StringContent(body,Encoding.UTF8,"application/json")};
        string hash=new('a',40);
        string Json(string h)=>JsonSerializer.Serialize(new {data=new {movies=new[]{
            new {title="Fixture",year=2025,imdb_code="tt1234567",runtime=120,
                torrents=new[]{new {quality="2160p",hash=h,seeds=7}}}
        }}});
        var started=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var endpoint=new CountingEndpoint(async (_,ct)=>{
            started.TrySetResult();await release.Task.WaitAsync(ct);return Reply(Json(hash));
        });
        using(var client=new HttpClient(endpoint))
        using(var cancelled=new CancellationTokenSource())
        {
            var first=new BtDirectory(client).SearchAsync("Fixture",2025,false,cancelled.Token);
            await started.Task;
            var second=new BtDirectory(client).SearchAsync("Fixture",2025,false,CancellationToken.None);
            cancelled.Cancel();
            try{await first;check(false,"one BT search waiter cancels independently");}
            catch(OperationCanceledException){check(true,"one BT search waiter cancels independently");}
            release.TrySetResult();
            var result=await second;
            var cached=await new BtDirectory(client).SearchAsync("Fixture",2025,false,CancellationToken.None);
            check(result.Length==1 && cached.Length==1 && endpoint.Count==1,
                "two concurrent BT searches plus one repeat make 1 HTTP request");
            result[0]=result[0] with {Name="mutated"};
            check((await new BtDirectory(client).SearchAsync("Fixture",2025,false,CancellationToken.None))[0].Name!="mutated",
                "cached BT result arrays cannot be mutated by another caller");
        }

        var allStarted=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var stopped=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var abandoned=new CountingEndpoint(async (n,ct)=>{
            if(n>1)return Reply(Json(hash));
            allStarted.TrySetResult();
            try{await Task.Delay(Timeout.InfiniteTimeSpan,ct);}
            catch(OperationCanceledException){stopped.TrySetResult();throw;}
            throw new InvalidOperationException();
        });
        using(var client=new HttpClient(abandoned))
        using(var one=new CancellationTokenSource())
        using(var two=new CancellationTokenSource())
        {
            var first=new BtDirectory(client).SearchAsync("Fixture",2025,false,one.Token);
            await allStarted.Task;
            var second=new BtDirectory(client).SearchAsync("Fixture",2025,false,two.Token);
            one.Cancel();two.Cancel();
            try{await first;}catch(OperationCanceledException){}
            try{await second;}catch(OperationCanceledException){}
            await stopped.Task.WaitAsync(TimeSpan.FromSeconds(3));
            var again=await new BtDirectory(client).SearchAsync("Fixture",2025,false,CancellationToken.None);
            check(again.Length==1 && abandoned.Count==2,
                "last cancelled BT waiter stops the shared request; the next query starts fresh");
        }

        var isolated1=new CountingEndpoint((_,_)=>Task.FromResult(Reply(Json(hash))));
        var isolated2=new CountingEndpoint((_,_)=>Task.FromResult(Reply(Json(hash))));
        using(var firstClient=new HttpClient(isolated1))
        using(var secondClient=new HttpClient(isolated2))
        {
            await new BtDirectory(firstClient).SearchAsync("Fixture",2025,false,CancellationToken.None);
            await new BtDirectory(secondClient).SearchAsync("Fixture",2025,false,CancellationToken.None);
            check(isolated1.Count==1 && isolated2.Count==1,"BT search cache never crosses HttpClient instances");
        }

        var empty=new CountingEndpoint((_,_)=>Task.FromResult(Reply("{\"data\":{\"movies\":[]}}")));
        using(var client=new HttpClient(empty))
        {
            await new BtDirectory(client).SearchAsync("Fixture",2025,false,CancellationToken.None);
            await new BtDirectory(client).SearchAsync("Fixture",2025,false,CancellationToken.None);
            check(empty.Count==2,"empty BT results are not cached (2 calls, 2 requests)");
        }
        var limited=new CountingEndpoint((_,_)=>Task.FromResult(Reply("{}",HttpStatusCode.TooManyRequests)));
        using(var client=new HttpClient(limited))
        {
            for(int i=0;i<2;i++)
                try{await new BtDirectory(client).SearchAsync("Fixture",2025,false,CancellationToken.None);check(false,"limited BT query");}
                catch(InvalidDataException){}
            check(limited.Count==2,"rate-limited BT searches are not cached");
        }

        var versions=new CountingEndpoint((n,_)=>Task.FromResult(Reply(Json(n==1?hash:new string('b',40)))));
        using(var client=new HttpClient(versions))
        {
            const string url="https://movies-api.accel.li/api/v2/list_movies.json?query_term=tt1234567&limit=5";
            var listing=new BtListing("Fixture","Fixture",2025,"tt1234567",url,"2160p","YTS",DurationSeconds:7200);
            var first=await new BtDirectory(client).ResolveAsync(url,listing,CancellationToken.None);
            var second=await new BtDirectory(client).ResolveAsync(url,listing,CancellationToken.None);
            check(versions.Count==2 && first.Single().Magnet!=second.Single().Magnet,
                "verified BT listing re-resolution always observes a changed version");
        }

        var pageReady=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var pages=new CountingEndpoint(async (n,ct)=>{
            if(n==1)await pageReady.Task.WaitAsync(ct);
            return Reply(Json(n==1?hash:new string('b',40)));
        });
        using(var client=new HttpClient(pages))
        using(var cancel=new CancellationTokenSource())
        using(var timeout=new CancellationTokenSource(TimeSpan.FromSeconds(5)))
        {
            const string url="https://movies-api.accel.li/api/v2/list_movies.json?query_term=tt1234567&limit=5";
            var listing=new BtListing("Fixture","Fixture",2025,"tt1234567",url,"2160p","YTS",DurationSeconds:7200);
            var reader=new BtDirectory(client);
            var cancelledPage=reader.BrowseVersionsAsync(listing,cancel.Token);
            var pending=new BtDirectory(client).BrowseVersionsAsync(listing,timeout.Token);
            var mismatch=reader.BrowseVersionsAsync(listing with {Year=2024},timeout.Token);
            cancel.Cancel();
            try{await cancelledPage;check(false,"cancelled directory browse");}
            catch(OperationCanceledException) when(cancel.IsCancellationRequested){}
            check(pages.Count==1,"concurrent directory browses share one page across readers");
            var verified=await reader.ResolveAsync(url,listing,timeout.Token);
            var pasted=await reader.ResolveAsync(url,null,timeout.Token);
            check(pages.Count==3 && verified.Single()==pasted.Single(),"verification and pasted pages bypass pending browse");
            pageReady.SetResult();
            check((await pending).Single().Magnet!=verified.Single().Magnet && (await mismatch).Length==0,
                "directory readers validate independently after one cancels");
            check((await reader.BrowseVersionsAsync(listing,timeout.Token)).Single()==verified.Single() && pages.Count==4,
                "completed directory page is never reused");
        }

        var retries=new CountingEndpoint((n,_)=>Task.FromResult(n switch {
            1=>Reply("{}",HttpStatusCode.TooManyRequests),
            2=>Reply("{}",HttpStatusCode.ServiceUnavailable),
            3=>Reply("{}"),
            _=>Reply(Json(hash))
        }));
        using(var client=new HttpClient(retries))
        {
            var reader=new BtDirectory(client);
            var listing=new BtListing("Fixture","Fixture",2025,"tt1234567",
                "https://movies-api.accel.li/api/v2/list_movies.json?query_term=tt1234567","2160p","YTS");
            Task<BtOption[]> Browse()=>reader.BrowseVersionsAsync(listing,CancellationToken.None);
            try{await Browse();check(false,"expected directory rate limit");}catch(InvalidDataException){}
            try{await Browse();check(false,"expected directory HTTP failure");}catch(HttpRequestException){}
            check((await Browse()).Length==0 && (await Browse()).Length==1 && retries.Count==4,
                "rate limit, failure and empty directory response all permit immediate retry");
        }

        var manifestStarted=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var manifestRelease=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var manifestEndpoint=new CountingEndpoint(async (_,ct)=>{
            manifestStarted.TrySetResult();await manifestRelease.Task.WaitAsync(ct);
            return new HttpResponseMessage(HttpStatusCode.OK){Content=new ByteArrayContent(Encoding.ASCII.GetBytes("d4:infod4:name4:testee"))};
        });
        using(var client=new HttpClient(manifestEndpoint))
        {
            var option=new BtOption("fixture","YTS","2160p","magnet:?xt=urn:btih:"+hash.ToUpperInvariant()){HasManifest=true};
            var first=new BtDirectory(client).ReadManifestAsync(option,CancellationToken.None);
            await manifestStarted.Task;
            var second=new BtDirectory(client).ReadManifestAsync(option,CancellationToken.None);
            manifestRelease.TrySetResult();
            var both=await Task.WhenAll(first,second);
            check(manifestEndpoint.Count==1 && both[0].SequenceEqual(both[1]) && !ReferenceEquals(both[0],both[1]),
                "two concurrent manifest reads make 1 request and return separate buffers");
            await new BtDirectory(client).ReadManifestAsync(option,CancellationToken.None);
            check(manifestEndpoint.Count==2,"manifest bytes are not cached after completion");
        }

        var bounded=new CountingEndpoint((_,_)=>Task.FromResult(Reply(Json(hash))));
        using(var client=new HttpClient(bounded))
        {
            for(int i=0;i<65;i++)await new BtDirectory(client).SearchAsync("Fixture "+i,2025,false,CancellationToken.None);
            await new BtDirectory(client).SearchAsync("Fixture 64",2025,false,CancellationToken.None);
            check(bounded.Count==66,"BT search cache is bounded to 64 entries");
        }
    }

    private static async Task ManifestChecks(Action<bool,string> check)
    {
        const string id="tt1234567";
        string hash=new('a',40);
        string url="https://yts.pw/torrent/download/"+hash;
        BtOption Parse(string? suppliedUrl,string suppliedHash)
        {
            var torrent=new Dictionary<string,object?> {["quality"]="2160p",["hash"]=suppliedHash,["seeds"]=5};
            if(suppliedUrl!=null)torrent["url"]=suppliedUrl;
            var body=JsonSerializer.SerializeToUtf8Bytes(new {data=new {movies=new[]{
                new {title="Fixture",year=2025,imdb_code=id,runtime=120,torrents=new[]{torrent}}
            }}});
            return BtDirectory.ParseYts(body,id,2025,7200).Single();
        }

        var valid=Parse(url,hash);
        check(valid.Provider=="YTS" && valid.HasManifest &&
            Parse("https://yts.pw/torrent/download/"+hash.ToUpperInvariant(),hash).HasManifest,
            "YTS manifest is enabled only for the same 40-hex content ID");
        string[] rejected=[
            "https://yts.pw/torrent/download/"+new string('b',40),
            "http://yts.pw/torrent/download/"+hash,
            "https://yts.pw.evil.example/torrent/download/"+hash,
            "https://evil.example/torrent/download/"+hash,
            "https://user@yts.pw/torrent/download/"+hash,
            "https://yts.pw:444/torrent/download/"+hash,
            "https://yts.pw/torrent/download/"+hash+"?download=1",
            "https://yts.pw/torrent/download/"+hash+"#fragment",
            "https://yts.pw/torrent/download/"+hash+"/",
            "https://yts.pw/torrent/download/"+hash[..39],
            "https://yts.pw/torrent/download/%61"+hash[1..]
        ];
        check(rejected.All(bad=>!Parse(bad,hash).HasManifest) && !Parse(null,hash).HasManifest &&
            !Parse(url,new string('B',32)).HasManifest,
            "mismatched hash, missing address, base32, unsafe URL forms and other hosts never authorize a manifest");

        var fake=new ManifestEndpoint();
        using var client=new HttpClient(fake);
        var directory=new BtDirectory(client);
        var body=Encoding.ASCII.GetBytes("d4:infod4:name4:testee");
        fake.Reply=_=>Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) {Content=new ByteArrayContent(body)});
        var actual=await directory.ReadManifestAsync(valid,CancellationToken.None);
        check(actual.SequenceEqual(body) && fake.Requests.Count==1 &&
            fake.Methods.Single()==HttpMethod.Get && fake.Requests.Single().Scheme=="https" &&
            fake.Requests.Single().Host=="yts.pw" && fake.Requests.Single().Query=="" &&
            fake.Requests.Single().AbsolutePath.Equals("/torrent/download/"+hash,StringComparison.OrdinalIgnoreCase),
            "validated YTS manifest fetch uses the matching HTTPS endpoint and returns the bytes");

        fake.Requests.Clear();fake.Methods.Clear();
        var noAddress=Parse(null,hash);
        var wrongHash=Parse("https://yts.pw/torrent/download/"+new string('b',40),hash);
        var other=valid with {Provider="Rutor"};
        var badMagnet=valid with {Magnet="magnet:?xt=urn:btih:not-valid"};
        check((await directory.ReadManifestAsync(noAddress,CancellationToken.None)).Length==0 &&
            (await directory.ReadManifestAsync(wrongHash,CancellationToken.None)).Length==0 &&
            (await directory.ReadManifestAsync(other,CancellationToken.None)).Length==0 &&
            (await directory.ReadManifestAsync(badMagnet,CancellationToken.None)).Length==0 &&
            fake.Requests.Count==0,"unapproved, wrong-provider and invalid-hash options never send HTTP");

        fake.Requests.Clear();
        fake.Reply=_=>Task.FromResult(new HttpResponseMessage(HttpStatusCode.ServiceUnavailable));
        check((await directory.ReadManifestAsync(valid,CancellationToken.None)).Length==0 && fake.Requests.Count==1,
            "HTTP 503 falls back without a manifest");
        fake.Requests.Clear();
        fake.Reply=_=>
        {
            var redirect=new HttpResponseMessage(HttpStatusCode.Redirect);
            redirect.Headers.Location=new Uri("https://elsewhere.example/manifest");
            return Task.FromResult(redirect);
        };
        check((await directory.ReadManifestAsync(valid,CancellationToken.None)).Length==0 &&
            fake.Requests.Count==1 && fake.Requests[0].Host=="yts.pw","manifest redirect is not followed");

        async Task Invalid(Func<Task<byte[]>> call,string name)
        {
            try { await call();check(false,name); }
            catch(InvalidDataException){check(true,name);}
        }
        fake.Reply=_=>Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {Content=new ByteArrayContent([])});
        await Invalid(()=>directory.ReadManifestAsync(valid,CancellationToken.None),"empty successful manifest is rejected");
        var limit=new byte[2*1024*1024];
        limit[0]=(byte)'d';limit[^1]=(byte)'e';
        fake.Reply=_=>Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {Content=new ByteArrayContent(limit)});
        check((await directory.ReadManifestAsync(valid,CancellationToken.None)).Length==limit.Length,
            "manifest exactly at the two MiB limit is accepted");
        var large=new byte[limit.Length+1];
        fake.Reply=_=>Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {Content=new ByteArrayContent(large)});
        await Invalid(()=>directory.ReadManifestAsync(valid,CancellationToken.None),"declared oversized manifest is rejected");
        fake.Reply=_=>Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {Content=new StreamContent(new NonSeekableBytes(large))});
        await Invalid(()=>directory.ReadManifestAsync(valid,CancellationToken.None),
            "streamed oversized manifest is rejected without Content-Length");

        fake.Requests.Clear();
        using(var stopped=new CancellationTokenSource())
        {
            stopped.Cancel();
            bool cancelled=false;
            try {await directory.ReadManifestAsync(valid,stopped.Token);}
            catch(OperationCanceledException){cancelled=true;}
            check(cancelled && fake.Requests.Count==0,"already-cancelled manifest request stops before HTTP");
        }
        var started=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        fake.Reply=async token=>
        {
            started.TrySetResult();
            await Task.Delay(Timeout.InfiniteTimeSpan,token);
            throw new InvalidOperationException("Cancellation did not interrupt the request.");
        };
        using(var stopped=new CancellationTokenSource())
        {
            var pending=directory.ReadManifestAsync(valid,stopped.Token);
            await started.Task.WaitAsync(TimeSpan.FromSeconds(3));
            stopped.Cancel();
            bool cancelled=false;
            try {await pending.WaitAsync(TimeSpan.FromSeconds(3));}
            catch(OperationCanceledException){cancelled=true;}
            check(cancelled,"in-flight manifest cancellation is propagated");
        }
    }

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
        var taggedDirectory=BtTags.Apply(all,[],Path.Combine(folder,"stations","bt-tags.json"));
        var taggedCount=taggedDirectory.Count(t=>t.Region!="" || t.Genres.Length>0);
        check(taggedCount>25000 && new BtBrowseFilter(Genre:"科幻",Region:"美国",Period:"2020 年代",Quality:"2160p")
            .Search(taggedDirectory).Any(i=>i.Film.Listings.Any(l=>l.Imdb=="tt15239678")),
            $"BT tags bundled for {taggedCount} titles, Dune Part Two matches the combined filters");
        var tagFile=Path.Combine(Path.GetFullPath("artifacts"),"bt-tags-test-"+Guid.NewGuid().ToString("N")+".json");
        Directory.CreateDirectory(Path.GetDirectoryName(tagFile)!);
        try
        {
            File.WriteAllText(tagFile,"[[\"tt1234567\",\"美国/英国\",\"科幻/剧情\"],[\"tt1234568\",\"日本\",\"动画\"],[\"tt1234569\",\"法国\",\"剧情\"],[\"tt1234569\",\"英国\",\"犯罪\"]]");
            BtTitle TagTitle(string name,string id,int seconds,int year=2024) =>
                new(name,name,year,[new BtListing(name,name,year,id,"https://rutor.info/torrent/1/a","2160p","Rutor",DurationSeconds:seconds)]);
            var one=TagTitle("Alpha","tt1234567",7200);
            var two=TagTitle("Beta","tt1234568",6600,2016);
            var unknown=TagTitle("Gamma","tt1234569",0,1985);
            var card=new Film {Title="Alpha",OriginalTitle="Alpha",Year=2024,DurationSeconds=7200,
                Origin=Origin.Community,Region="加拿大",Genres=["动作"]};
            var tagged=BtTags.Apply([one,two,unknown],[card],tagFile);
            check(tagged[0].Region=="加拿大" && tagged[0].Genres.SequenceEqual(["动作"]) &&
                tagged[1].Region=="日本" && tagged[1].Genres.SequenceEqual(["动画"]) &&
                tagged[2].Region=="" && tagged[2].Genres.Length==0,
                "BT tags prefer a unique matching local card, fill from IMDb and reject duplicate rows");
            var selected=new BtBrowseFilter(Genre:"动画",Region:"日本",Period:"2010 年代");
            check(selected.Search(tagged).Select(i=>i.Film).SequenceEqual([tagged[1]]) &&
                new BtBrowseFilter(Region:"其他").Search(tagged).Length == 0 &&
                new BtBrowseFilter(Region:"欧美").Search(tagged).Select(i=>i.Film).SequenceEqual([tagged[0]]),
                "BT genre, region and period filters exclude unknown regions even from the other category");
            check(new BtBrowseFilter(Order:BtOrder.Shortest).Search(tagged).Select(i=>i.Film)
                    .SequenceEqual([tagged[1],tagged[0],tagged[2]]) &&
                new BtBrowseFilter(Order:BtOrder.Longest).Search(tagged).Select(i=>i.Film)
                    .SequenceEqual([tagged[0],tagged[1],tagged[2]]),
                "BT runtime sorting uses known durations first in both directions");
            var missing=BtTags.Apply([one],[card with {Region="",Genres=[]}],tagFile+"-missing");
            check(missing[0].Region=="" && missing[0].Genres.Length==0,
                "BT tags tolerate missing data files");
            var ambiguous=BtTags.Apply([one,one with {Title="Alias"}],[],tagFile);
            check(ambiguous.All(x=>x.Region=="" && x.Genres.Length==0),
                "BT tags never attach a duplicated IMDb to different titles");
        }
        finally {File.Delete(tagFile);}
        var browse=new BtBrowseFilter().Search(all);
        check(browse.Select(i => i.Film).SequenceEqual(all), "BT gallery preserves the complete directory order");
        var newer = new BtBrowseFilter(Quality:"2160p", Russian:true, Recent:true, Order:BtOrder.Newest).Search(all);
        check(newer.Length > 0 && newer.Select(i => i.Film).SequenceEqual(
                all.Where(t => t.Year >= 2021 && t.Includes("2160p", true)).OrderByDescending(t => t.Year)) &&
            newer.All(i => i.Grades == "4K" && i.Providers.Length > 0 && !i.Providers.Contains("YTS")),
            "BT browser combines recent, grade, site and newest ordering without showing hidden providers");
        var improvements = new BtBrowseFilter(Upgrades:true, Order:BtOrder.Oldest).Search(all);
        check(improvements.Length >= 20 && improvements.Select(i => i.Film)
            .SequenceEqual(all.Where(t => t.Upgrade(null, false)).OrderBy(t => t.Year)) &&
            improvements.All(i => !i.Grades.Contains("720p") &&
                (i.Film.UpgradeFrom != 1080 || !i.Grades.Contains("1080p")) &&
                i.Providers.Length != 0 && i.Subtitle.Contains("原片")),
            "BT upgrades only show higher grades with matching providers");
        var dune = new BtBrowseFilter("tt15239678").Search(all).Single().Film;
        check(dune.Includes("2160p") && dune.Includes("720p") &&
            new BtBrowseFilter("沙丘2").Search(all).Any(i => i.Film == dune) &&
            new BtBrowseFilter("Dune Part Two 2024", "2160p").Search(all).Any(i => i.Film == dune) &&
            new BtBrowseFilter("Dune Part Two 2021").Search(all).Length == 0,
            "BT browser preserves IMDb, translated title, original title and year search");
        check(new BtBrowseFilter("2024").Search([dune]).Single().Film == dune &&
            new BtBrowseFilter("02024").Search([dune]).Length == 0,
            "a standalone release year matches exactly");
        bool cancelled=false;
        try {new BtBrowseFilter().Search(all,new CancellationToken(true));}
        catch(OperationCanceledException){cancelled=true;}
        check(cancelled,"superseded BT browser searches can be cancelled");
        check(new BtBrowseFilter(Quality:"720p", Upgrades:true).Search(all).Length == 0 &&
            new BtBrowseFilter(Quality:"1080p", Upgrades:true).Search(all).All(i => i.Film.UpgradeFrom == 720),
            "upgrade filtering excludes equal or lower tiers");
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
        await ManifestChecks(check);
        await SharedChecks(check);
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
