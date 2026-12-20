using System.Net;
using MonoTorrent.Connections;
using MonoTorrent.Connections.Peer;
using ReusableTasks;

namespace Togata.Torrent;

// Limits bytes delivered by peer sockets, including metadata and protocol.
// Tracker and DHT datagrams are owned separately by MonoTorrent.
internal sealed class ProbeBudget : IDisposable
{
    private readonly object gate=new();
    private readonly long limit;
    private long received,reserved,sent;
    private TaskCompletionSource changed=NewSignal();
    private readonly CancellationTokenSource lifetime;
    private readonly HashSet<BudgetConnection> connections=[];
    internal ProbeBudget(long limit,CancellationToken token)
    {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(limit);
        this.limit=limit;
        lifetime=CancellationTokenSource.CreateLinkedTokenSource(token);
        lifetime.Token.Register(CloseAll);
    }
    private static TaskCompletionSource NewSignal()=>new(TaskCreationOptions.RunContinuationsAsynchronously);
    internal CancellationToken Token=>lifetime.Token;
    internal long Received {get{lock(gate)return received;}}
    internal long Sent => Interlocked.Read(ref sent);
    internal bool Exhausted {get{lock(gate)return received>=limit;}}
    internal IPeerConnection Wrap(IPeerConnection connection)
    {
        var wrapped=new BudgetConnection(this,connection);
        lock(gate)
        {
            if(Token.IsCancellationRequested){wrapped.Dispose();throw new OperationCanceledException(Token);}
            connections.Add(wrapped);
        }
        return wrapped;
    }
    private void CloseAll()
    {
        BudgetConnection[] snapshot;
        lock(gate){snapshot=connections.ToArray();changed.TrySetResult();}
        foreach(var connection in snapshot)connection.Dispose();
    }
    internal void Remove(BudgetConnection connection){lock(gate)connections.Remove(connection);}
    private void Signal(){var previous=changed;changed=NewSignal();previous.TrySetResult();}
    internal async ValueTask<int> ReserveAsync(int length)
    {
        while(true)
        {
            Task wait;
            bool exhausted;
            lock(gate)
            {
                Token.ThrowIfCancellationRequested();
                long available=limit-received-reserved;
                if(available>0)
                {
                    int granted=(int)Math.Min(available,length);
                    reserved+=granted;
                    return granted;
                }
                exhausted=received>=limit;
                wait=changed.Task;
            }
            if(exhausted){lifetime.Cancel();throw new IOException("BT 试播流量已达上限。");}
            await wait.WaitAsync(Token).ConfigureAwait(false);
        }
    }
    internal void Complete(int reservedBytes,int count)
    {
        bool stop;
        lock(gate)
        {
            reserved-=reservedBytes;
            received+=count;
            stop=received>=limit;
            Signal();
        }
        if(stop)lifetime.Cancel();
    }
    internal void SentBytes(int count)=>Interlocked.Add(ref sent,count);
    public void Dispose(){lifetime.Cancel();lifetime.Dispose();}
}

// Preserve MonoTorrent's ephemeral listen port for tracker announces. The
// first inbound handshake and all subsequent bytes use the same quota as
// outgoing peers, including during a metadata-only session.
internal sealed class BudgetListener : IPeerConnectionListener
{
    private readonly IPeerConnectionListener inner;
    private readonly ProbeBudget budget;
    public BudgetListener(IPeerConnectionListener inner,ProbeBudget budget)
    {
        this.inner=inner;
        this.budget=budget;
        inner.ConnectionReceived+=Accept;
        inner.StatusChanged+=(_,args)=>StatusChanged?.Invoke(this,args);
    }
    public IPEndPoint? LocalEndPoint=>inner.LocalEndPoint;
    public IPEndPoint PreferredLocalEndPoint=>inner.PreferredLocalEndPoint;
    public ListenerStatus Status=>inner.Status;
    public event EventHandler<PeerConnectionEventArgs>? ConnectionReceived;
    public event EventHandler<EventArgs>? StatusChanged;
    public void Start()=>inner.Start();
    public void Stop()=>inner.Stop();
    private void Accept(object? sender,PeerConnectionEventArgs args)
    {
        var receive=ConnectionReceived;
        if(receive==null){args.Connection.Dispose();return;}
        IPeerConnection wrapped;
        try{wrapped=budget.Wrap(args.Connection);}
        catch(Exception e) when(e is OperationCanceledException or ObjectDisposedException)
        {args.Connection.Dispose();return;}
        receive(this,new PeerConnectionEventArgs(wrapped,args.InfoHash));
    }
}

internal sealed class BudgetConnection(ProbeBudget budget,IPeerConnection inner):IPeerConnection
{
    private int disposed;
    public ReadOnlyMemory<byte> AddressBytes=>inner.AddressBytes;
    public bool CanReconnect=>inner.CanReconnect;
    public bool Disposed=>inner.Disposed;
    public IPEndPoint? EndPoint=>inner.EndPoint;
    public bool IsIncoming=>inner.IsIncoming;
    public Uri Uri=>inner.Uri;
    public ReusableTask ConnectAsync()=>inner.ConnectAsync();
    public async ReusableTask<int> ReceiveAsync(Memory<byte> buffer)
    {
        if(buffer.Length==0)return 0;
        int allowed=await budget.ReserveAsync(buffer.Length).ConfigureAwait(false);
        int received=0;
        try
        {
            received=await inner.ReceiveAsync(buffer[..allowed]);
            return received;
        }
        finally{budget.Complete(allowed,received);}
    }
    public async ReusableTask<int> SendAsync(Memory<byte> buffer)
    {
        int sent=await inner.SendAsync(buffer);
        budget.SentBytes(sent);
        return sent;
    }
    public void Dispose()
    {
        if(Interlocked.Exchange(ref disposed,1)!=0)return;
        inner.Dispose();
        budget.Remove(this);
    }
}
