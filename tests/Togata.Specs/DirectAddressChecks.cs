using System.Net;
using System.Net.Sockets;
using Togata.Core;

internal static class DirectAddressChecks
{
    internal static async Task Run(Action<bool,string> check)
    {
        var timed=new NetworkRoutes.Route(NetworkMode.Auto);
        timed.Begin(0);
        timed.End(false,500,null,false,true,500);
        check(!timed.Begin(501).Direct,"short cancellation leaves first auto sample on system");
        timed.End(false,4501,null,false,true,4000);
        check(timed.Begin(4502).Direct && !timed.Status().Contains("失败"),
            "long header wait permits one alternate trial without recording failure");
        timed.End(true,4522,null,true);
        timed.Begin(4530);
        timed.End(false,9000,null,false,true,4470);
        check(!timed.Begin(9001).Direct,"long wait respects failed alternate cooldown");

        var recovery=new NetworkRoutes.Route(NetworkMode.Auto);
        recovery.Begin(0);
        recovery.End(false,4000,null,false,true,4000);
        check(recovery.Begin(4001).Direct,"after four seconds waiting for system try direct");
        recovery.End(true,4101,100,false);
        check(recovery.Begin(4102).Direct,"successful alternate stays preferred after slow cancellation");
        recovery.End(true,4202,100,false);
        check(recovery.Begin(64_100).Direct,"further successes do not interrupt the alternate's quiet period");
        recovery.End(true,64_110,10,false);
        check(!recovery.Begin(64_111).Direct,"retry stalled system route after one minute");

        const string host="snzypic.vip";
        var routes=new NetworkRoutes([],new Dictionary<string,NetworkMode>{{host,NetworkMode.Direct}});
        check(new[]{host,"shandianpic.vip","pic.yayazy.info"}.All(name=>routes.Sites.Any(s=>s.Group=="海报" && s.Host==name)),
            "all indexed poster origins have separate routing rules");
        var uri=new Uri($"https://{host}/poster.jpg");
        var endpoint=new DnsEndPoint(host,443);
        int lookups=0,opened=0;
        var a=IPAddress.Parse("1.1.1.1");
        var b=IPAddress.Parse("8.8.8.8");
        var v6=IPAddress.Parse("2606:4700:4700::1111");
        var dns=new TaskCompletionSource<IPAddress[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        Task<IPAddress[]> Lookup(string name,CancellationToken token)
        {
            Interlocked.Increment(ref lookups);
            return dns.Task.WaitAsync(token);
        }
        Task<Stream> Open(IPAddress ip,CancellationToken token)
        {
            if(!ip.Equals(b))throw new Exception("unexpected destination");
            Interlocked.Increment(ref opened);
            return Task.FromResult<Stream>(new MemoryStream());
        }
        foreach(var wrong in new[]{new DnsEndPoint(host,80),new DnsEndPoint("other.example",443)})
            try{using var s=await routes.OpenDirect(uri,wrong,default,Lookup,Open);check(false,"mismatched endpoint");}
            catch(HttpRequestException){}
        var other=new Uri("https://image.tmdb.org/");
        try{using var s=await routes.OpenDirect(other,new DnsEndPoint(other.Host,443),default,Lookup,Open);check(false,"system only");}
        catch(HttpRequestException){}
        check(lookups==0 && opened==0,"unapproved host, proxy target or port rejected before direct DNS");
        using var timeout=new CancellationTokenSource(TimeSpan.FromSeconds(6));
        var token=timeout.Token;
        var first=routes.OpenDirect(uri,endpoint,token,Lookup,Open);
        var second=routes.OpenDirect(uri,endpoint,token,Lookup,Open);
        dns.SetResult([IPAddress.Loopback,IPAddress.Parse("10.1.1.1"),b,b]);
        using var one=await first;
        using var two=await second;
        check(lookups==1 && opened==2 && routes.Status(host).Contains("IPv4"),"concurrent direct sockets share DNS only and report TCP family");
        using var three=await routes.OpenDirect(uri,endpoint,token,Lookup,Open);
        check(lookups==2 && opened==3,"completed DNS answers are not pinned");
        dns=new(TaskCreationOptions.RunContinuationsAsynchronously);
        var pending=routes.OpenDirect(uri,endpoint,token,Lookup,Open);
        routes.Apply(new Dictionary<string,NetworkMode>());
        dns.SetResult([b]);
        try{using var s=await pending;check(false,"revoked direct rule");}catch(HttpRequestException){}
        check(opened==3,"switch to system while DNS resolves prevents direct connection");

        var dial=new DirectAddresses();
        check(dial.Order([a,b,a,v6,IPAddress.IPv6Loopback],0).SequenceEqual([a,v6,b]),
            "deduplicate public addresses and alternate IP families");
        try{using var s=await dial.Connect([IPAddress.Loopback,IPAddress.Parse("::ffff:192.168.1.1")],token,Open);
            check(false,"no public address");}catch(HttpRequestException){}
        check(opened==3,"private-only DNS answer never opens a socket");
        int count=0;
        using var fast=await dial.Connect([a,b],token,(ip,ct)=>{
            count++;
            return Task.FromResult<Stream>(new MemoryStream());
        });
        check(count==1,"fast primary does not trigger second connection");
        var started=Environment.TickCount64;
        var loser=new MemoryStream();
        var winner=new MemoryStream();
        using var chosen=await dial.Connect([a,b],token,async (ip,ct)=>{
            if(ip.Equals(b))return winner;
            try{await Task.Delay(Timeout.Infinite,ct);}
            catch(OperationCanceledException) when(ct.IsCancellationRequested){}
            return loser;
        });
        long wait=Environment.TickCount64-started;
        check(wait>=140 && !loser.CanRead && winner.CanRead && ReferenceEquals(chosen,winner),
            $"backup wins stalled primary; late socket disposed ({wait} ms simulated)");
        check(dial.Order([a,b],Environment.TickCount64)[0].Equals(b) &&
            dial.Order([a],Environment.TickCount64).SequenceEqual([a]) &&
            dial.Order([a,b],Environment.TickCount64+301_000)[0].Equals(a),
            "recent winner reused only within fresh DNS set and five-minute window");
        var failed=new DirectAddresses();
        using var recovered=await failed.Connect([a,b],token,(ip,ct)=>ip.Equals(a)
            ?throw new SocketException((int)SocketError.ConnectionRefused):Open(ip,ct));
        check(opened==4,"immediate socket failure falls through to another address");
        using var cancel=CancellationTokenSource.CreateLinkedTokenSource(token);
        int active=0,starts=0;
        var both=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var attempts=Enumerable.Range(0,4).Select(_=>dial.Connect([a,b],cancel.Token,async (ip,ct)=>{
            Interlocked.Increment(ref active);
            if(Interlocked.Increment(ref starts)==6)both.TrySetResult();
            try{await Task.Delay(Timeout.Infinite,ct);return new MemoryStream();}
            finally{Interlocked.Decrement(ref active);}
        }).AsTask()).ToArray();
        await both.Task.WaitAsync(token);
        await Task.Delay(40,token);
        cancel.Cancel();
        try{await Task.WhenAll(attempts);check(false,"cancelled race");}catch(OperationCanceledException){}
        check(starts==6 && active==0 && attempts.All(t=>t.IsCanceled),
            "four concurrent connects use at most two extra sockets per host and cancel cleanly");

        var queue=new DirectAddresses();
        int backups=0;
        long began=Environment.TickCount64;
        async Task Race()
        {
            using var stream=await queue.Connect([a,b],token,async (ip,ct)=>{
                if(ip.Equals(a))await Task.Delay(Timeout.Infinite,ct);
                else
                {
                    Interlocked.Increment(ref backups);
                    await Task.Delay(30,ct);
                }
                return new MemoryStream();
            });
        }
        await Task.WhenAll(Enumerable.Range(0,8).Select(_=>Race()));
        check(backups==8,$"queued backups serve 8/8 blocked primaries ({Environment.TickCount64-began} ms simulated)");
    }
}
