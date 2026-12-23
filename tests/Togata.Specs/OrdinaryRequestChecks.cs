using System.Diagnostics;
using System.Net;
using System.Text;
using Togata.Core;

internal static class OrdinaryRequestChecks
{
    private static readonly TimeSpan Limit=TimeSpan.FromSeconds(4);
    private static TaskCompletionSource NewSignal()=>new(TaskCreationOptions.RunContinuationsAsynchronously);
    private static readonly MovieSource Line=new(){Url="https://video.example.org/a.m3u8",Label="A"};
    private static readonly Film Film=new(){Id="feature:1",Title="远山",Year=2000,DurationSeconds=7200,
        Origin=Origin.Community,Indexed=true,Sources=[Line]};
    public static async Task Run(Action<bool,string> check)
    {
        await Lookup(check);
        await Probes(check);
        await ResetAndFailure(check);
        await LookupReset(check);
        await Limits(check);
        await LookupLimits(check);
    }
    private sealed class DelayedProvider:HttpMessageHandler
    {
        public int Calls;
        public bool Empty;
        public TaskCompletionSource Started=NewSignal(),Release=NewSignal();
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken token)
        {
            Interlocked.Increment(ref Calls);Started.TrySetResult();
            await Release.Task.WaitAsync(token);
            const string body="""{"code":1,"list":[{"vod_id":1,"vod_name":"远山","vod_year":"2000","vod_play_url":"正片$https://video.example.org/a.m3u8"}]}""";
            return new(HttpStatusCode.OK){Content=new StringContent(Empty?"""{"code":1,"list":[]}""":body,Encoding.UTF8,"application/json")};
        }
    }
    private static async Task Lookup(Action<bool,string> check)
    {
        var provider=new DelayedProvider();using var client=new HttpClient(provider);
        int probes=0;
        var finder=new FilmSearch(client,(_,_,_)=>{Interlocked.Increment(ref probes);return Task.FromResult(new CheckResult(1920,1080,7200,20));});
        var rule=new SourceRule("站","https://api.example.org/vod");
        async Task<int> Search(CancellationToken ct=default)
        {
            int count=0;await foreach(var item in finder.SearchAsync("远山",[rule],false,ct))if(item.Movie!=null)count++;return count;
        }
        var watch=Stopwatch.StartNew();
        Task<int> first=Search();await provider.Started.Task.WaitAsync(Limit);
        Task<int> second=Search();
        await Task.Delay(100);provider.Release.TrySetResult();
        var results=await Task.WhenAll(first,second).WaitAsync(Limit);
        Console.WriteLine($"ordinary shared search network={provider.Calls}, probes={probes}, elapsed={watch.ElapsedMilliseconds}ms");
        check(provider.Calls==1 && probes==1 && results.All(n=>n==1),"ordinary searches share one provider request and probe");

        var independentProvider=new DelayedProvider();using var independentClient=new HttpClient(independentProvider);
        int independentProbes=0;
        FilmSearch NewFinder()=>new(independentClient,(_,_,_)=>{
            Interlocked.Increment(ref independentProbes);return Task.FromResult(new CheckResult(1920,1080,7200,20));});
        async Task<int> Independent(FilmSearch other)
        {
            int count=0;await foreach(var item in other.SearchAsync("远山",[rule],false))if(item.Movie!=null)count++;return count;
        }
        var baselineWatch=Stopwatch.StartNew();
        var independentFirst=Independent(NewFinder());await independentProvider.Started.Task.WaitAsync(Limit);
        var independentSecond=Independent(NewFinder());await Task.Delay(100);independentProvider.Release.TrySetResult();
        var independentResults=await Task.WhenAll(independentFirst,independentSecond).WaitAsync(Limit);
        Console.WriteLine($"ordinary independent search network={independentProvider.Calls}, probes={independentProbes}, elapsed={baselineWatch.ElapsedMilliseconds}ms");
        check(independentProvider.Calls==2 && independentProbes==2 && independentResults.All(n=>n==1),
            "independent search instances provide a request-count comparison");

        finder.Reset();
        provider.Started=NewSignal();provider.Release=NewSignal();
        using var stop=new CancellationTokenSource();
        var canceled=Search(stop.Token);await provider.Started.Task.WaitAsync(Limit);
        var survivor=Search();stop.Cancel();
        try{await canceled.WaitAsync(Limit);}catch(OperationCanceledException){}
        provider.Release.TrySetResult();
        check(await survivor.WaitAsync(Limit)==1 && provider.Calls==2,
            "cancel one ordinary lookup without cancelling another waiter");
        finder.Reset();
        provider.Empty=true;
        int none=await Search().WaitAsync(Limit);
        provider.Empty=false;
        check(none==0 && await Search().WaitAsync(Limit)==1 && provider.Calls==4,
            "a temporary empty provider result does not suppress an immediate retry");
    }
    private static async Task Probes(Action<bool,string> check)
    {
        using var client=new HttpClient(new DelayedProvider());
        var entered=NewSignal();var release=NewSignal();int calls=0;
        var finder=new FilmSearch(client,async (_,target,token)=>{
            Interlocked.Increment(ref calls);entered.TrySetResult();await release.Task.WaitAsync(token);
            return new CheckResult(target==2160?3840:1920,1080,7200,20,AvailableTiers:[1080]);
        });
        using var stop=new CancellationTokenSource();
        var canceled=finder.CheckCandidateAsync(Film,Line,stop.Token,1080);
        await entered.Task.WaitAsync(Limit);
        var otherLine=Line with {Label="B",Provider="other"};
        var survivor=finder.CheckCandidateAsync(Film with {Sources=[otherLine]},otherLine,default,1080);
        stop.Cancel();
        try{await canceled.WaitAsync(Limit);}catch(OperationCanceledException){}
        release.TrySetResult();
        var result=await survivor.WaitAsync(Limit);
        check(calls==1 && result?.Sources.Single().Label=="B" && result.Sources.Single().Provider=="other",
            "shared probe isolates caller cancellation and source metadata");
        result!.Sources[0].AvailableTiers[0]=999;
        var again=await finder.CheckCandidateAsync(Film,Line,default,1080);
        check(again!.Sources[0].AvailableTiers[0]==1080 && calls==1,"cached probe data cannot be mutated through another result");

        finder.Reset();entered=NewSignal();release=NewSignal();calls=0;
        var a=finder.CheckCandidateAsync(Film,Line,default,1080);
        await entered.Task.WaitAsync(Limit);
        var b=finder.CheckCandidateAsync(Film,Line,default,2160);
        await Task.Yield();release.TrySetResult();
        var pair=await Task.WhenAll(a,b).WaitAsync(Limit);
        check(calls==2 && pair[0]!.Sources[0].Width==1920 && pair[1]!.Sources[0].Width==3840,
            "different requested HLS tiers have independent probes");
    }
    private static async Task ResetAndFailure(Action<bool,string> check)
    {
        using var client=new HttpClient(new DelayedProvider());
        var firstEntered=NewSignal();var oldGate=NewSignal();int calls=0;
        var finder=new FilmSearch(client,async (_,_,token)=>{
            int number=Interlocked.Increment(ref calls);
            if(number==1){firstEntered.TrySetResult();await oldGate.Task.WaitAsync(token);}
            return new CheckResult(number==1?3840:1920,1080,7200,20);
        });
        var old=finder.CheckCandidateAsync(Film,Line,default,1080);await firstEntered.Task.WaitAsync(Limit);
        finder.Reset();
        var current=await finder.CheckCandidateAsync(Film,Line,default,1080).WaitAsync(Limit);
        oldGate.TrySetResult();await old.WaitAsync(Limit);
        var cached=await finder.CheckCandidateAsync(Film,Line,default,1080);
        check(calls==2 && current!.Sources[0].Width==1920 && cached!.Sources[0].Width==1920,
            "reset isolates stale in-flight probe from current cache");

        finder.Reset();calls=0;
        var failing=new FilmSearch(client,(_,_,_)=>Interlocked.Increment(ref calls)==1
            ?Task.FromException<CheckResult>(new HttpRequestException("simulated"))
            :Task.FromResult(new CheckResult(1920,1080,7200,20)));
        var invalid=await failing.CheckCandidateAsync(Film,Line,default,1080);
        var retry=await failing.CheckCandidateAsync(Film,Line,default,1080);
        check(invalid==null && retry!=null && calls==2,"failed probe is not cached and can retry");

        var entered=NewSignal();var canceled=NewSignal();calls=0;
        var abandoned=new FilmSearch(client,async (_,_,ct)=>{
            if(Interlocked.Increment(ref calls)==1){entered.TrySetResult();try{await Task.Delay(Timeout.Infinite,ct);}catch(OperationCanceledException){canceled.TrySetResult();throw;}}
            return new CheckResult(1920,1080,7200,20);
        });
        using var stop=new CancellationTokenSource();
        var pending=abandoned.CheckCandidateAsync(Film,Line,stop.Token,1080);
        await entered.Task.WaitAsync(Limit);stop.Cancel();
        try{await pending.WaitAsync(Limit);}catch(OperationCanceledException){}
        await canceled.Task.WaitAsync(Limit);
        check(await abandoned.CheckCandidateAsync(Film,Line,default,1080)!=null && calls==2,
            "last canceled waiter cancels underlying probe and later request retries");
    }
    private sealed class RevisionProvider:HttpMessageHandler
    {
        public int Calls;public readonly TaskCompletionSource Started=NewSignal(),Release=NewSignal();
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken token)
        {
            int n=Interlocked.Increment(ref Calls);
            if(n==1){Started.TrySetResult();await Release.Task.WaitAsync(token);}
            string route=n==1?"old":"new";
            string json="{\"code\":1,\"list\":[{\"vod_id\":1,\"vod_name\":\"远山\",\"vod_year\":\"2000\",\"vod_play_url\":\"正片$https://video.example.org/"+route+".m3u8\"}]}";
            return new(HttpStatusCode.OK){Content=new StringContent(json,Encoding.UTF8,"application/json")};
        }
    }
    private static async Task LookupReset(Action<bool,string> check)
    {
        var handler=new RevisionProvider();using var client=new HttpClient(handler);
        var finder=new FilmSearch(client,(_,_,_)=>Task.FromResult(new CheckResult(1920,1080,7200,20)));
        var rule=new SourceRule("站","https://api.example.org/vod");
        async Task<string> Search()
        {
            string found="";
            await foreach(var item in finder.SearchAsync("远山",[rule],false))
                if(item.Movie!=null)found=item.Movie.Sources.Single().Url;
            return found;
        }
        var stale=Search();await handler.Started.Task.WaitAsync(Limit);
        finder.Reset();
        string fresh=await Search().WaitAsync(Limit);
        handler.Release.TrySetResult();await stale.WaitAsync(Limit);
        string cached=await Search().WaitAsync(Limit);
        check(handler.Calls==2 && fresh.EndsWith("/new.m3u8") && cached==fresh,
            "reset blocks an older provider response from repopulating the cache");
    }
    private static async Task Limits(Action<bool,string> check)
    {
        using var client=new HttpClient(new DelayedProvider());
        var reached=NewSignal();var release=NewSignal();int active=0,peak=0,calls=0;
        var finder=new FilmSearch(client,async (_,_,token)=>{
            int now=Interlocked.Increment(ref active);Interlocked.Increment(ref calls);
            int seen;do{seen=peak;if(now<=seen)break;}while(Interlocked.CompareExchange(ref peak,now,seen)!=seen);
            if(now==7)reached.TrySetResult();
            try{await release.Task.WaitAsync(token);return new CheckResult(1920,1080,7200,20);}
            finally{Interlocked.Decrement(ref active);}
        });
        var tasks=Enumerable.Range(0,9).Select(i=>{
            var line=Line with{Url=$"https://video.example.org/{i}.m3u8"};
            return finder.CheckCandidateAsync(Film with{Sources=[line]},line,default,1080);
        }).ToArray();
        await reached.Task.WaitAsync(Limit);
        check(calls==7 && peak==7,"ordinary probe queue preserves seven concurrent slots");
        release.TrySetResult();
        await Task.WhenAll(tasks).WaitAsync(Limit);
        check(calls==9 && peak==7,"queued distinct probes resume without exceeding slots");
    }

    private sealed class LimitedProvider:HttpMessageHandler
    {
        public int Calls,Active,Peak;
        public readonly TaskCompletionSource Full=NewSignal(),Release=NewSignal();
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken token)
        {
            Interlocked.Increment(ref Calls);
            int now=Interlocked.Increment(ref Active),seen;
            do{seen=Peak;if(now<=seen)break;}while(Interlocked.CompareExchange(ref Peak,now,seen)!=seen);
            if(now==5)Full.TrySetResult();
            try{await Release.Task.WaitAsync(token);return new(HttpStatusCode.OK){Content=new StringContent("""{"code":1,"list":[]}""",Encoding.UTF8,"application/json")};}
            finally{Interlocked.Decrement(ref Active);}
        }
    }
    private static async Task LookupLimits(Action<bool,string> check)
    {
        var handler=new LimitedProvider();using var client=new HttpClient(handler);
        var finder=new FilmSearch(client,(_,_,_)=>throw new Exception("unexpected probe"));
        var rules=Enumerable.Range(0,7).Select(i=>new SourceRule("站"+i,$"https://site{i}.example.org/vod")).ToArray();
        async Task Search(){await foreach(var _ in finder.SearchAsync("远山",rules,false)){}}
        var task=Search();await handler.Full.Task.WaitAsync(Limit);
        check(handler.Calls==5 && handler.Peak==5,"ordinary provider queue preserves five concurrent slots");
        handler.Release.TrySetResult();await task.WaitAsync(Limit);
        check(handler.Calls==7 && handler.Peak==5,"queued distinct providers resume without exceeding slots");
    }

}
