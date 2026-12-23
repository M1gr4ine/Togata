using System.Diagnostics;
using System.Net;
using System.Net.Sockets;

namespace Togata.Core;

// One instance per opted-in HTTPS host. Race TCP connects only: the HTTP
// handler still negotiates TLS for the original host and sends one request.
internal sealed class DirectAddresses
{
    private sealed record Winner(IPAddress Address,long When,int Count,double Elapsed);
    private volatile Winner? last;
    private readonly SemaphoreSlim extra=new(2);
    private const int StaggerMs=180;

    internal string Status()
    {
        var sample=last;
        if(sample==null)return "";
        string family=sample.Address.AddressFamily==AddressFamily.InterNetwork?"IPv4":"IPv6";
        return $"上次直连  ·  {sample.Count} 个地址  ·  {family}  ·  TCP {sample.Elapsed:0} ms";
    }

    // The remembered address is only a preference within a fresh DNS answer.
    internal IPAddress[] Order(IEnumerable<IPAddress> addresses,long now)
    {
        var list=addresses.Where(Network.IsPublicAddress).Distinct().ToList();
        if(list.Count==0)throw new HttpRequestException("没有可连接的公网地址。");
        var previous=last;
        if(previous!=null && now-previous.When<300_000 && list.Remove(previous.Address))
            list.Insert(0,previous.Address);
        // A broken IPv6 route should not block the first IPv4 attempt or vice versa.
        int alternate=list.FindIndex(ip=>ip.AddressFamily!=list[0].AddressFamily);
        if(alternate>1)
        {
            var ip=list[alternate];
            list.RemoveAt(alternate);
            list.Insert(1,ip);
        }
        return list.ToArray();
    }

    private static async Task<Stream> Open(IPAddress address,CancellationToken token)
    {
        var socket=new Socket(address.AddressFamily,SocketType.Stream,ProtocolType.Tcp){NoDelay=true};
        try
        {
            await socket.ConnectAsync(address,443,token).ConfigureAwait(false);
            return new NetworkStream(socket,ownsSocket:true);
        }
        catch
        {
            socket.Dispose();
            throw;
        }
    }

    private async Task<bool> Reserve(Task primary,CancellationToken token)
    {
        using var wait=CancellationTokenSource.CreateLinkedTokenSource(token);
        var slot=extra.WaitAsync(wait.Token);
        if(await Task.WhenAny(primary,slot).ConfigureAwait(false)==primary)wait.Cancel();
        // Always consume the waiter. A grant racing cancellation belongs to the
        // caller, which will release it even if the primary has already won.
        try{await slot.ConfigureAwait(false);return true;}
        catch(OperationCanceledException) when(!token.IsCancellationRequested){return false;}
    }

    internal async ValueTask<Stream> Connect(IPAddress[] addresses,CancellationToken token,
        Func<IPAddress,CancellationToken,Task<Stream>>? open=null)
    {
        token.ThrowIfCancellationRequested();
        var candidates=Order(addresses,Environment.TickCount64);
        open??=Open;
        var start=Stopwatch.GetTimestamp();
        using var stop=CancellationTokenSource.CreateLinkedTokenSource(token);
        var pending=new List<Task<(IPAddress Address,Stream? Stream,Exception? Error)>>(2);
        bool reserved=false;
        int next=0;
        Exception? error=null;
        async Task<(IPAddress,Stream?,Exception?)> Attempt()
        {
            var address=candidates[next++];
            using var limit=CancellationTokenSource.CreateLinkedTokenSource(stop.Token);
            // Leave room within the handler's six-second deadline for later addresses.
            if(next<candidates.Length)limit.CancelAfter(1800);
            try{return (address,await open(address,limit.Token).ConfigureAwait(false),null);}
            catch(Exception ex) when(ex is SocketException or IOException or OperationCanceledException)
            {
                return (address,null,ex);
            }
        }

        try
        {
            while(next<candidates.Length || pending.Count>0)
            {
                token.ThrowIfCancellationRequested();
                if(pending.Count==0)
                    pending.Add(Attempt());
                if(pending.Count==1 && next<candidates.Length && !pending[0].IsCompleted)
                {
                    // Give the primary a head start. Limit speculative sockets even
                    // when a whole wall of posters is opening connections together.
                    if(!reserved)
                    {
                        await Task.WhenAny(pending[0],Task.Delay(StaggerMs,stop.Token)).ConfigureAwait(false);
                        token.ThrowIfCancellationRequested();
                        if(!pending[0].IsCompleted)reserved=await Reserve(pending[0],stop.Token).ConfigureAwait(false);
                        token.ThrowIfCancellationRequested();
                    }
                    if(reserved && !pending[0].IsCompleted)
                        pending.Add(Attempt());
                }
                var done=await Task.WhenAny(pending).ConfigureAwait(false);
                token.ThrowIfCancellationRequested();
                var (address,stream,failure)=await done.ConfigureAwait(false);
                pending.Remove(done);
                if(stream==null){error=failure;continue;}
                last=new Winner(address,Environment.TickCount64,candidates.Length,
                    Stopwatch.GetElapsedTime(start).TotalMilliseconds);
                return stream;
            }
            throw new HttpRequestException(HttpRequestError.ConnectionError,"无法连接该站点。",error);
        }
        finally
        {
            stop.Cancel();
            try
            {
                foreach(var task in pending)
                {
                    var result=await task.ConfigureAwait(false);
                    result.Stream?.Dispose();
                }
            }
            finally{if(reserved)extra.Release();}
        }
    }
}
