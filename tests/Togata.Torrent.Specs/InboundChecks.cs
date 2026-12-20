using System.Net;
using System.Net.Sockets;
using MonoTorrent;
using MonoTorrent.Connections.Peer;
using Togata.Torrent;

internal static class InboundChecks
{
    private static async Task<(BudgetListener Listener,IPeerConnection Peer,TcpClient Sender)> Connect(ProbeBudget budget)
    {
        var inner=Factories.Default.CreatePeerConnectionListener(new IPEndPoint(IPAddress.Loopback,0));
        var listener=new BudgetListener(inner,budget);
        var arrived=new TaskCompletionSource<IPeerConnection>(TaskCreationOptions.RunContinuationsAsynchronously);
        listener.ConnectionReceived+=(_,e)=>arrived.TrySetResult(e.Connection);
        listener.Start();
        var deadline=DateTime.UtcNow+TimeSpan.FromSeconds(5);
        IPEndPoint? endpoint=null;
        while(DateTime.UtcNow<deadline)
        {
            endpoint=listener.LocalEndPoint;
            if(endpoint is {Port:>0})break;
            await Task.Delay(20);
        }
        if(endpoint is not {Port:>0} || !IPAddress.IsLoopback(endpoint.Address))
        {listener.Stop();throw new InvalidOperationException("Loopback listener unavailable");}
        var sender=new TcpClient();
        try
        {
            await sender.ConnectAsync(IPAddress.Loopback,endpoint.Port).WaitAsync(TimeSpan.FromSeconds(5));
            var peer=await arrived.Task.WaitAsync(TimeSpan.FromSeconds(5));
            return(listener,peer,sender);
        }
        catch{sender.Dispose();listener.Stop();throw;}
    }

    internal static async Task Run(Action<bool,string> check)
    {
        using(var cancel=new CancellationTokenSource(TimeSpan.FromSeconds(10)))
        using(var budget=new ProbeBudget(5,cancel.Token))
        {
            var (listener,peer,sender)=await Connect(budget);
            try
            {
                check(peer.IsIncoming,"inbound connection wrapped at loopback listener");
                await sender.GetStream().WriteAsync(new byte[]{1,2,3,4,5,6,7},cancel.Token);
                var first=new byte[1];
                int read=await peer.ReceiveAsync(first);
                check(read==1 && first[0]==1 && budget.Received==1,"count the first inbound byte");
                var rest=new byte[64];
                int n=0;
                while(n<4)
                {
                    int part=await peer.ReceiveAsync(rest.AsMemory(n));
                    if(part==0)break;
                    n+=part;
                }
                check(n==4 && rest.AsSpan(0,n).SequenceEqual(new byte[]{2,3,4,5}) &&
                    budget.Received==5 && budget.Exhausted && budget.Token.IsCancellationRequested,
                    "inbound read is capped and connection stopped at budget");
            }
            finally{peer.Dispose();sender.Dispose();listener.Stop();}
        }
        using(var cancel=new CancellationTokenSource(TimeSpan.FromSeconds(10)))
        using(var budget=new ProbeBudget(64,cancel.Token))
        {
            var (listener,peer,sender)=await Connect(budget);
            try
            {
                Task<int> waiting=peer.ReceiveAsync(new byte[32]).AsTask();
                await Task.Delay(50);
                cancel.Cancel();
                try{await waiting.WaitAsync(TimeSpan.FromSeconds(5));}
                catch(Exception e) when(e is OperationCanceledException or IOException or ObjectDisposedException or SocketException){}
                check(waiting.IsCompleted && budget.Token.IsCancellationRequested,"cancel closes an idle inbound receive");
            }
            finally{peer.Dispose();sender.Dispose();listener.Stop();}
        }
    }
}
