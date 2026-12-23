using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Runtime.CompilerServices;

[assembly: InternalsVisibleTo("Togata.Specs")]

namespace Togata.Core;

public enum NetworkMode { System, Auto, Direct }

public sealed record NetworkSite(string Group,string Name,string Host);

// Only named, bundled HTTPS origins can opt out of the system proxy.
// Never retain URLs, query terms, headers, response bodies or proxy addresses.
public sealed class NetworkRoutes
{
    public IReadOnlyList<NetworkSite> Sites { get; }
    private volatile Dictionary<string,Route> routes=new();

    public NetworkRoutes(IEnumerable<SourceRule> sources,IReadOnlyDictionary<string,NetworkMode> preferences)
    {
        Sites=sources.Where(s=>Imports.IsEndpoint(s.Url))
            .Select(s=>new NetworkSite("普通片源",s.Name,new Uri(s.Url).IdnHost))
            .Concat([
                new("普通片源","Internet Archive","archive.org"),
                new("BT 目录","YTS","movies-api.accel.li"),
                new("BT 目录","Rutor","rutor.info"),
                new("BT 目录","NNM-Club","nnmclub.to"),
                new("BT 目录","YTS 种子清单","yts.pw"),
                new("海报","TMDB","image.tmdb.org"),
                new("海报","MetaHub","images.metahub.space"),
                new("海报","索尼资源","snzypic.vip"),
                new("海报","闪电资源","shandianpic.vip"),
                new("海报","鸭鸭资源","pic.yayazy.info")
            ]).DistinctBy(site=>site.Host).ToArray();
        Apply(preferences);
    }

    public void Apply(IReadOnlyDictionary<string,NetworkMode> preferences)
    {
        var previous=routes;
        var next=new Dictionary<string,Route>();
        foreach(var site in Sites)
        {
            var mode=preferences.GetValueOrDefault(site.Host);
            if(mode is NetworkMode.Auto or NetworkMode.Direct)
                next[site.Host]=previous.TryGetValue(site.Host,out var old) && old.Mode==mode?old:new Route(mode);
        }
        routes=next;
    }

    public string Status(string host)=>routes.TryGetValue(host,out var route)?route.Status():"跟随系统";

    private readonly SharedRequests<string,IPAddress[]> resolving=new(TimeSpan.Zero,_=>false);

    internal ValueTask<Stream> ConnectDirect(SocketsHttpConnectionContext context,CancellationToken token)=>
        OpenDirect(context.InitialRequestMessage.RequestUri!,context.DnsEndPoint,token,
            static (host,ct)=>Dns.GetHostAddressesAsync(host,ct));

    internal async ValueTask<Stream> OpenDirect(Uri uri,DnsEndPoint end,CancellationToken token,
        Func<string,CancellationToken,Task<IPAddress[]>> lookup,Func<IPAddress,CancellationToken,Task<Stream>>? open=null)
    {
        if(uri.Scheme!="https" || !Network.IsPublicHost(uri) || end.Port!=443 ||
            !string.Equals(end.Host,uri.IdnHost,StringComparison.OrdinalIgnoreCase) ||
            !routes.TryGetValue(uri.IdnHost,out var route))
            throw new HttpRequestException("当前域名未开启直连。");
        string host=uri.IdnHost;
        var addresses=await resolving.Get(host,ct=>lookup(host,ct),token).ConfigureAwait(false);
        if(!routes.ContainsKey(host))throw new HttpRequestException("此站已切换到系统线路。");
        return await route.Addresses.Connect(addresses,token,open).ConfigureAwait(false);
    }

    internal sealed class Route(NetworkMode mode)
    {
        internal NetworkMode Mode=>mode;
        internal readonly DirectAddresses Addresses=new();
        private sealed class Sample
        {
            internal double? Milliseconds;
            internal long? Last;
            internal long? RetryAt;
            internal bool Failed;
            internal string Label=>Failed?"连接失败":Milliseconds is {} ms?$"{ms:0} ms":"待测";
        }
        private readonly Sample system=new(),direct=new();
        private readonly object gate=new();
        private bool preferDirect;
        private bool sampling;
        private long retryAfter;
        private bool? tryNext;

        // One real request per sample. Don't race two copies of a search,
        // replay a signed URL, or retry a site's rate limit on another route.
        internal (bool Direct,bool Measure) Begin(long now)
        {
            if(mode==NetworkMode.Direct)return (true,false);
            lock(gate)
            {
                if(sampling)return (preferDirect,false);
                sampling=true;
                if(now<retryAfter)return (preferDirect,true);
                if(tryNext is {} alternate)return (alternate,true);
                bool Due(Sample s)=>s.RetryAt is {} retry?now>=retry:
                    s.Last==null || now-s.Last>= (s.Failed?60_000:300_000);
                if(Due(system) && (!Due(direct) || (system.Last??long.MinValue)<=(direct.Last??long.MinValue)))return (false,true);
                if(Due(direct))return (true,true);
                return (preferDirect,true);
            }
        }

        internal void End(bool useDirect,long now,double? elapsed,bool failed,bool cancelled=false,double waitedMs=0)
        {
            lock(gate)
            {
                sampling=false;
                var other=useDirect?system:direct;
                if(cancelled)
                {
                    // The caller's deadline and manual cancellation share one token.
                    // Never count either as failure. A long wait before headers earns
                    // one trial on the next request, respecting any active cooldown.
                    if(waitedMs>=3000 && now>=retryAfter && (!other.Failed || now-other.Last>=60_000))
                        tryNext=!useDirect;
                    return;
                }
                bool alternate=tryNext==useDirect;
                tryNext=null;
                // A server rejection or TLS error isn't evidence of poor connectivity.
                // Preserve the preferred path and defer further exploratory requests.
                if(!failed && elapsed==null)
                {
                    retryAfter=now+60_000;
                    return;
                }
                if(failed)retryAfter=0;
                var sample=useDirect?direct:system;
                sample.Last=now;
                sample.RetryAt=null;
                sample.Failed=failed;
                sample.Milliseconds=failed?null:sample.Milliseconds is {} old?(old+elapsed)/2:elapsed;
                // A successful alternate after a long wait gets one quiet minute.
                // Keep the older reading until we actually retry the stalled path.
                if(failed)other.RetryAt=null;
                else if(alternate)other.RetryAt=now+60_000;
                if(other.RetryAt!=null){preferDirect=useDirect;return;}
                // Prefer system when close. A broken route gets a short cooldown.
                preferDirect=system.Failed?!direct.Failed:
                    direct.Milliseconds is {} d && system.Milliseconds is {} s && d+20<s;
            }
        }

        internal string Status()
        {
            string tcp=Addresses.Status();
            if(mode==NetworkMode.Direct)return tcp.Length>0?tcp:"下次建立直连时优选地址";
            lock(gate)
                return $"系统 {system.Label}  ·  直连 {direct.Label}  ·  当前优先{(preferDirect?"直连":"系统")}"+
                    (tcp.Length>0?Environment.NewLine+tcp:"");
        }
    }

    internal sealed class Handler(NetworkRoutes rules,HttpMessageHandler system,HttpMessageHandler direct)
        : DelegatingHandler(system)
    {
        private readonly HttpMessageInvoker bypass=new(direct);
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken token)
        {
            token.ThrowIfCancellationRequested();
            var uri=request.RequestUri!;
            if(uri.Scheme!="https" || !rules.routes.TryGetValue(uri.IdnHost,out var route))
                return await base.SendAsync(request,token).ConfigureAwait(false);
            var (useDirect,measure)=route.Begin(Environment.TickCount64);
            var start=Stopwatch.GetTimestamp();
            double? elapsed=null;
            bool failed=false,receivedHeaders=false;
            try
            {
                var response=await (useDirect?bypass.SendAsync(request,token):base.SendAsync(request,token)).ConfigureAwait(false);
                receivedHeaders=true;
                if(response.IsSuccessStatusCode)elapsed=Stopwatch.GetElapsedTime(start).TotalMilliseconds;
                return response;
            }
            catch(HttpRequestException e) when(!token.IsCancellationRequested &&
                e.HttpRequestError is HttpRequestError.ConnectionError or HttpRequestError.NameResolutionError)
            {
                failed=true;
                throw;
            }
            catch(OperationCanceledException) when(!token.IsCancellationRequested)
            {
                failed=true;
                throw;
            }
            finally
            {
                if(measure)route.End(useDirect,Environment.TickCount64,elapsed,failed,
                    token.IsCancellationRequested && !receivedHeaders,Stopwatch.GetElapsedTime(start).TotalMilliseconds);
            }
        }

        protected override void Dispose(bool disposing)
        {
            if(disposing)bypass.Dispose();
            base.Dispose(disposing);
        }
    }
}
