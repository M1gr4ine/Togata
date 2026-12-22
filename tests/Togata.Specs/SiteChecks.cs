using System.Net;
using System.Text;
using Togata.Core;

internal static class SiteChecks
{
    private const string Body = """
        [{"url":"https://film.example.org/vod","films":[
          {"title":"春风","year":2001,"ids":[41,42,43,44,45]},
          {"title":"春风","year":1998,"ids":[52]},
          {"title":"春风沉醉","year":1991,"ids":[12]}]},
         {"url":"https://other.example.org/vod","films":[
          {"title":"春风","year":2001,"ids":[774]}]}]
        """;
    private sealed class Endpoint : HttpMessageHandler
    {
        public readonly List<Uri> Requests=[];
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage req,CancellationToken token)
        {
            token.ThrowIfCancellationRequested();
            Requests.Add(req.RequestUri!);
            const string page="""
                {"code":1,"list":[
                 {"vod_id":41,"vod_name":"春风国语4K","vod_year":"2001","vod_play_url":"正片$https://video.example.org/a.m3u8"},
                 {"vod_id":42,"vod_name":"春风4K","vod_year":"1998","vod_play_url":"正片$https://video.example.org/wrongyear.m3u8"},
                 {"vod_id":43,"vod_name":"春风再来","vod_year":"2001","vod_play_url":"正片$https://video.example.org/wrongtitle.m3u8"},
                 {"vod_id":44,"vod_name":"春风","vod_year":"2001","vod_points_play":6,"vod_play_url":"正片$https://video.example.org/paid.m3u8"},
                 {"vod_id":45,"vod_name":"春风原声版4K","vod_year":"2001","vod_play_url":"正片$https://video.example.org/b.m3u8"},
                 {"vod_id":52,"vod_name":"春风","vod_year":"1998","vod_play_url":"正片$https://video.example.org/old.m3u8"},
                 {"vod_id":12,"vod_name":"春风沉醉","vod_year":"1991","vod_play_url":"正片$https://video.example.org/part.m3u8"},
                 {"vod_id":774,"vod_name":"春风","vod_year":"2001","vod_play_url":"正片$https://video.example.org/other.m3u8"}]}
                """;
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {Content=new StringContent(page,Encoding.UTF8,"application/json")});
        }
    }
    private sealed class AliasEndpoint : HttpMessageHandler
    {
        public readonly List<string> Queries=[];
        public bool Fail;
        public bool Stall;
        public readonly TaskCompletionSource Started=new(TaskCreationOptions.RunContinuationsAsynchronously);
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage req,CancellationToken token)
        {
            var query=Uri.UnescapeDataString(req.RequestUri!.Query);
            Queries.Add(query);
            if(Fail)return new HttpResponseMessage(HttpStatusCode.TooManyRequests);
            bool found=query.EndsWith("wd=Spring Wind") || query.EndsWith("ids=100");
            if(found && Stall){Started.TrySetResult();await Task.Delay(Timeout.Infinite,token);}
            return new HttpResponseMessage(HttpStatusCode.OK) {Content=new StringContent(found ? """
                {"code":1,"list":[
                {"vod_id":100,"vod_name":"Spring Wind","vod_year":"2001","vod_play_url":"https://video.example.org/correct.m3u8"},
                {"vod_id":101,"vod_name":"Spring Wind","vod_year":"1999","vod_play_url":"https://video.example.org/remake.m3u8"},
                {"vod_id":102,"vod_name":"Spring Wind Again","vod_year":"2001","vod_play_url":"https://video.example.org/sequel.m3u8"},
                {"vod_id":103,"vod_name":"Spring Wind","vod_year":"2001","vod_pay":1,"vod_play_url":"https://video.example.org/paid.m3u8"}]}
                """ : """{"code":1,"list":[]}""",Encoding.UTF8,"application/json")};
        }
    }
    private static async Task OriginalTitle(Action<bool,string> check)
    {
        var provider=new AliasEndpoint();
        using var client=new HttpClient(provider);
        var live=new SourceRule("实时","https://live.example.org/vod");
        var directory=new SourceRule("编目","https://film.example.org/vod"){DirectoryOnly=true};
        var card=new Film {Id="feature:123",Title="春风",OriginalTitle="Spring Wind",Year=2001,DurationSeconds=7200,Indexed=true};
        int probes=0,runtime=7200;
        var search=new FilmSearch(client,(url,_,ct)=>{
            if(!url.EndsWith("/correct.m3u8"))throw new Exception("unexpected route "+url);
            probes++;
            return Task.FromResult(new CheckResult(1920,1080,runtime,20));
        }) {Sites=SiteIndex.Parse("""
            [{"url":"https://film.example.org/vod","films":[
            {"title":"Spring Wind","year":2001,"ids":[100]},
            {"title":"Spring Wind Again","year":2001,"ids":[102]}]}]
            """,[directory])};
        async Task<List<Film>> Resolve(Film seed,SourceRule rule,CancellationToken token=default)
        {
            var hits=new List<Film>();
            await foreach(var hit in search.ResolveAsync(seed,[rule],token))hits.Add(hit);
            return hits;
        }
        var result=(await Resolve(card,live)).Single();
        check(result.Identity==card.Identity && result.Id==card.Id && result.Sources.Single().Verified && probes==1 &&
            provider.Queries.SequenceEqual(["?ac=detail&pg=1&wd=春风","?ac=detail&pg=1&wd=Spring Wind"]),
            "an exact card can retry its original title once and keep its identity");
        await Resolve(card,live);
        check(provider.Queries.Count==2 && probes==1,"reuse both the miss and the verified original-title route");
        check((await Resolve(card,directory)).Count==1 && provider.Queries.Last()=="?ac=detail&ids=100" &&
            provider.Queries.Count==3,"directory alias uses only the exact ID and year");
        provider.Queries.Clear();search.Reset();
        await Resolve(card with {Title="Spring Wind",OriginalTitle="春风"},live);
        check(provider.Queries.Count==1,"a primary hit never triggers an alias request");
        provider.Queries.Clear();search.Reset();
        foreach(var invalid in new[]{card with {OriginalTitle="https://example.org/private"},card with {OriginalTitle="春 风"},
            card with {OriginalTitle="mail@example.org"},card with {Id="online:99"}})
            await Resolve(invalid,live);
        check(provider.Queries.Count==1,"no forwarding of external, unsafe or redundant aliases");
        provider.Queries.Clear();search.Reset();provider.Fail=true;
        await Resolve(card,live);
        check(provider.Queries.Count==1,"rate limiting is not a title miss");
        provider.Fail=false;runtime=4000;search.Reset();
        check((await Resolve(card,live)).Count==0,"reject a different runtime from a matching original title");
        search.Reset();provider.Stall=true;
        using var stop=new CancellationTokenSource();
        var pending=Resolve(card,live,stop.Token);
        await provider.Started.Task.WaitAsync(TimeSpan.FromSeconds(2));
        stop.Cancel();
        try {check((await pending.WaitAsync(TimeSpan.FromSeconds(2))).Count==0,"cancelled original-title search returns no film");}
        catch(OperationCanceledException){check(true,"cancel in-flight original-title search");}
    }
    public static async Task Run(Action<bool,string> check)
    {
        await OriginalTitle(check);
        var first=new SourceRule("甲","https://film.example.org/vod"){DirectoryOnly=true};
        var sony=new SourceRule("索尼资源","https://suoniapi.com/api.php/provide/vod"){DirectoryOnly=true};
        const string poster="https://snzypic.vip/upload/vod/20250102-1/0123456789abcdef0123456789abcdef.jpg";
        check(SiteIndex.CoverAllowed(poster,[sony]) && !SiteIndex.CoverAllowed(poster,[first]) &&
              !SiteIndex.CoverAllowed(poster,[]) && !SiteIndex.CoverAllowed(poster+"?key=ignored",[sony]) &&
              !SiteIndex.CoverAllowed(poster.Replace("https:","http:"),[sony]),"only request station posters for active sites");
        var invalidCover=SiteIndex.Parse("""
          [{"url":"https://suoniapi.com/api.php/provide/vod","films":[
            {"title":"甲片","year":2001,"ids":[1],"poster":"https://snzypic.vip.example.org/upload/vod/20250102-1/0123456789abcdef0123456789abcdef.jpg"},
            {"title":"乙片","year":2001,"ids":[2],"poster":"https://snzypic.vip/upload/vod/20250102-1/0123456789abcdef0123456789abcdef.jpg?token=ignored"}
          ]}]
          """,[sony]).Browse([sony],[]);
        check(invalidCover.Count==2 && invalidCover.All(c=>c.Poster==""),"discard foreign and signed art without losing titles");
        var other=new SourceRule("乙","https://other.example.org/vod"){DirectoryOnly=true};
        SourceRule[] rules=[first,other];
        var online=new SourceRule("丙","https://live.example.org/vod");
        var profile=new Profile();
        check(!profile.SearchArchive && profile.EnabledRules(rules).Length==0,"no remote site before selection");
        profile.ChooseSites(rules,[first.Id,first.Id,"not-installed"],false);
        check(profile.EnabledRules([other,online,first,first]).SequenceEqual([first]) &&
              !profile.SearchArchive && profile.SelectedSites!.Count==1,"allowlist survives reordering and new defaults");
        var handler=new Endpoint();
        using var client=new HttpClient(handler);
        var calls=new List<string>();
        var index=SiteIndex.Parse(Body,rules);
        var covers=new[]{new Film {Title="春风",Year=1998,Indexed=true,Origin=Origin.Community,Id="feature:1",
            Poster="poster.jpg",Sources=[new MovieSource{Url="https://invalid.example/never-used.mp4",Width=3840,Height=2160}]}};
        var directory=index.Browse(rules,covers);
        var hints=FilmSearch.LocalCards("春风",covers,directory).ToList();
        check(hints.Count==3 && hints.Take(2).All(f=>f.Title=="春风") &&
              hints.Single(f=>f.Year==1998).Poster=="poster.jpg" &&
              FilmSearch.LocalCards("春风 2001",[],directory).Single().Sources.Length==0 &&
              !FilmSearch.LocalCards("春风 1998",[],index.Browse([other],covers)).Any() &&
              handler.Requests.Count==0,"local matches include active directory before HTTP, prefer feature art and preserve remakes");
        var broad=Enumerable.Range(1,40).Select(i=>new Film{Id="card"+i,Title="春风"+i,Year=2012,Indexed=true});
        var bounded=FilmSearch.LocalCards("春风",broad,directory).ToArray();
        check(bounded.Length==30 && bounded.Take(2).All(f=>f.Title=="春风"),
            "exact directory results survive the suggestion cap");
        check(directory.Count==3 && directory[0].Year==1998 && directory[0].Poster=="poster.jpg" &&
            directory.All(f=>f.Indexed && f.Badge=="" && f.Sources.Length==0) &&
            directory.Single(f=>f.Year==2001).Poster=="","catalogue deduplicates IDs, keeps remakes and never invents a grade");
        check(index.Browse([other],covers).Single().Year==2001 && index.Browse([online],covers).Count==0 &&
            index.Browse([],covers).Count==0,"switching sources immediately restricts directory to selected stations");
        var search=new FilmSearch(client,(link,target,token)=>{
            lock(calls) calls.Add(link);
            return Task.FromResult(link.EndsWith("b.m3u8") ? new CheckResult(3840,1608,7200,150) :
                new CheckResult(1920,800,7200,25));
        }) {Sites=index};
        var result=new List<Film>();
        await foreach(var update in search.SearchAsync("春风 2001",profile.EnabledRules(rules),profile.SearchArchive))
            if(update.Movie is {} movie) result.Add(movie);
        check(handler.Requests.Count==1 && handler.Requests[0].Host=="film.example.org" &&
              handler.Requests[0].Query=="?ac=detail&ids=41,42,43,44,45","one batched ID request, no title or foreign IDs sent");
        check(calls.Count==2 && calls.All(u=>u.EndsWith("/a.m3u8") || u.EndsWith("/b.m3u8")),
            "reject wrong ID, recycled title, wrong year and paid entries before probing");
        var combined=Catalog.Merge(result).Single();
        check(combined.Sources.Length==2 && combined.Badge=="4K" &&
            MovieSource.RankFor(combined.Sources,QualityMode.Hd).First().Rank==1080 &&
            MovieSource.RankFor(combined.Sources,QualityMode.Uhd).First().Rank==2160,
            "merge voice variants and rank decoded dimensions above catalogue labels");
        foreach(var term in new[]{"春风 2020","春","无结果"})
            await foreach(var u in search.SearchAsync(term,rules,false))check(u.Movie==null,"no false movie for "+term);
        check(handler.Requests.Count==1,"an index miss never sends wd or falls back to another site");
        var partial=await index.SearchAsync(client,first,"沉醉",1991,default);
        check(partial.Count==1 && partial.Single().Title=="春风沉醉" &&
            handler.Requests.Last().Query=="?ac=detail&ids=12","partial titles resolve using the full expected title");
        profile.ChooseSites(rules,[other.Id],false);
        search.Reset();
        await foreach(var r in search.SearchAsync("春风 2001",profile.EnabledRules(rules),false))
            if(r.Movie!=null) check(r.Movie.Sources.All(s=>s.Provider==other.Id),"change site without retaining old routes");
        check(handler.Requests.Count==3 && handler.Requests.Last().Host=="other.example.org" &&
            handler.Requests.Last().Query=="?ac=detail&ids=774","ID lookup bound to exact endpoint");
        profile.ChooseSites(rules,[],false);
        check(!profile.Online && profile.SelectedSites is {Count:0} && !profile.SearchArchive,
            "explicit empty choice remains offline");
        var missing=new SiteIndex();
        check((await missing.SearchAsync(client,first,"春风",2001,default)).Count==0 && handler.Requests.Count==3,
            "missing directory is never replaced by a remote title query");
        await index.SearchAsync(client,online,"春风",0,default);
        check(handler.Requests.Last().Query.Contains("&wd="),"other providers keep live title search");
        using var stop=new CancellationTokenSource();
        stop.Cancel();
        try {await index.SearchAsync(client,first,"春风",2001,stop.Token);check(false,"cancelled site search");}
        catch(OperationCanceledException){check(handler.Requests.Count==4,"cancelled choice does not probe");}
    }
}
