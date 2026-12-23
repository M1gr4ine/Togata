using System.Net;
using System.Text.Json;
using Togata.Core;

internal static class NetworkRouteChecks
{
    private sealed class Fake : HttpMessageHandler
    {
        internal int Count;
        internal HttpStatusCode Status=HttpStatusCode.OK;
        internal HttpRequestError? Error;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken ct)
        {
            Count++;
            if(Error is {} error)throw new HttpRequestException(error);
            return Task.FromResult(new HttpResponseMessage(Status){RequestMessage=request});
        }
    }

    internal static async Task Run(Action<bool,string> check)
    {
        var sources=Imports.Rules(File.ReadAllText("content/sources.json"));
        var profile=JsonSerializer.Deserialize<Profile>("""{"networkRules":null,"volume":23}""",Catalog.Json)!;
        check(profile.Volume==23 && profile.NetworkRules.Count==0,"missing or null rules preserve profile and default to system");
        var routes=new NetworkRoutes(sources,profile.NetworkRules);
        var system=new Fake();
        var direct=new Fake();
        using var client=new HttpClient(new NetworkRoutes.Handler(routes,system,direct));
        const string api="api.ffzyapi.com";
        const string bt="rutor.info";
        const string poster="image.tmdb.org";
        async Task Get(string host,string scheme="https")
        {
            using var response=await client.GetAsync(scheme+"://"+host+"/test");
        }
        await Get(api);await Get(bt);await Get(poster);
        check(system.Count==3 && direct.Count==0,"default sources, BT and posters keep system proxy");
        foreach(string host in new[]{api,bt,poster,"unlisted.example"})profile.NetworkRules[host]=NetworkMode.Direct;
        profile.NetworkRules["nnmclub.to"]=(NetworkMode)99;
        await Get(api);
        check(system.Count==4 && direct.Count==0,"editing preferences has no effect until applied");
        var snapshot=profile.Snapshot();
        profile.NetworkRules.Clear();
        var restored=JsonSerializer.Deserialize<Profile>(JsonSerializer.Serialize(snapshot,Catalog.Json),Catalog.Json)!;
        routes.Apply(restored.NetworkRules);
        await Get(api);await Get(bt);await Get(poster);
        check(direct.Count==3,"persisted opt-in selects direct transport for all three categories");
        await Get("unlisted.example");await Get("nnmclub.to");await Get("sub."+bt);await Get(bt,"http");
        check(system.Count==8 && direct.Count==3,"unknown modes, unlisted sites, subdomains and plain HTTP stay on system");
        routes.Apply(profile.NetworkRules);
        await Get(api);
        check(system.Count==9 && direct.Count==3,"reset stops direct routing on next request");

        routes.Apply(new Dictionary<string,NetworkMode>{{bt,NetworkMode.Auto}});
        system.Status=HttpStatusCode.TooManyRequests;
        await Get(bt);
        check(system.Count==10 && direct.Count==3,"rate limit is returned once without replay");
        system.Status=HttpStatusCode.OK;
        system.Error=HttpRequestError.SecureConnectionError;
        try{await Get(bt);check(false,"expected TLS exception");}catch(HttpRequestException){}
        system.Error=HttpRequestError.ConnectionError;
        try{await Get(bt);check(false,"expected failed connection");}catch(HttpRequestException){}
        check(system.Count==12 && direct.Count==3,"TLS error does not switch routes and connection failure is never replayed");
        await Get(bt);
        check(direct.Count==4,"next auto request after connection failure uses alternate route");
        system.Error=null;
        routes.Apply(new Dictionary<string,NetworkMode>{{api,NetworkMode.Auto}});
        await Get(api);await Get(api);
        check(system.Count==13 && direct.Count==5,"auto compares two real requests without extra probes");

        var route=new NetworkRoutes.Route(NetworkMode.Auto);
        check(route.Begin(0)==(false,true) && route.Begin(1)==(false,false),"concurrent requests share sampling decision");
        route.End(false,10,300,false);
        check(route.Begin(11)==(true,true),"direct sample follows system sample");
        route.End(true,12,30,false);
        check(route.Begin(13).Direct,"lower latency direct connection preferred");
        route.End(true,14,null,true);
        check(!route.Begin(15).Direct,"unavailable direct route falls back to system");
        route.End(false,16,100,false);
        check(route.Begin(60_015).Direct,"failed route becomes eligible after cooldown");
        var trial=new NetworkRoutes.Route(NetworkMode.Auto);
        trial.Begin(0);
        trial.End(false,1,90,false);
        trial.Begin(2);
        trial.End(true,3,null,false);
        check(!trial.Begin(4).Direct,"rejected exploratory request defers further trials");
        trial.End(false,5,90,false);
        check(trial.Begin(60_004).Direct,"automatic comparison resumes after cooldown");
        trial.End(true,60_005,null,false,cancelled:true);
        check(trial.Begin(60_006).Direct,"user cancellation does not penalize a route");
        var blocked=new Fake();
        using var guarded=new HttpClient(new Network.Guard(new NetworkRoutes.Handler(routes,blocked,blocked)));
        foreach(string bad in new[]{"https://127.0.0.1/","https://rutor.info:444/","https://user@rutor.info/"})
            try{using var response=await guarded.GetAsync(bad);check(false,"rejected unsafe endpoint");}
            catch(HttpRequestException e) when(e.Message.StartsWith("在线片源")){}
        check(blocked.Count==0,"routed client retains public-host guard before transport");
        await DirectAddressChecks.Run(check);
    }
}
