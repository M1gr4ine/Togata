using MonoTorrent;
using MonoTorrent.BEncoding;
using MonoTorrent.Connections.Dht;
using MonoTorrent.Dht;
using Togata.Torrent;

internal static class DhtBootstrapChecks
{
    private static byte[] Node(byte marker=1,byte a=8,byte b=8,byte c=8,byte d=8)
    {
        byte[] node=new byte[26];Array.Fill(node,marker,0,20);
        node[20]=a;node[21]=b;node[22]=c;node[23]=d;node[24]=0x1a;node[25]=0xe1;
        return node;
    }
    private static byte[] Saved(params byte[][] nodes)
    {
        var list=new BEncodedList();
        foreach(var node in nodes)list.Add(new BEncodedString(node));
        return list.Encode();
    }
    internal static async Task Run(Action<bool,string> check)
    {
        var clock=new Clock();
        using var cache=new BtDhtBootstrap.SnapshotCache(clock);
        byte[] first=Node(),second=Node(2,1,1,1,1);
        check(!cache.Offer("le"u8.ToArray()) && !cache.Offer(new byte[65537]) &&
            !cache.Offer("not-bencode"u8.ToArray()) && !cache.Offer("lllleeee"u8.ToArray()) &&
            !cache.Offer(Saved(new byte[38])) && !cache.Offer(Saved(first).Concat(new byte[]{0}).ToArray()),
            "empty, malformed, nested, oversized and trailing DHT snapshots are rejected");
        check(!cache.Offer(Saved(Node(1,127,0,0,1))) && cache.Get()==null,
            "DHT snapshots contain no loopback or private destinations");
        check(cache.Offer(Saved(first,Node(3,192,168,1,1),second)),
            "nonempty valid DHT node snapshot is accepted");
        byte[] actual=cache.Get()!;
        check(actual.SequenceEqual(first.Concat(second)) && actual.Length==52,
            "saved bencoded node list converts to the raw compact format required by StartAsync");
        actual[0]^=255;
        check(cache.Get()!.SequenceEqual(first.Concat(second)),"cached DHT bytes cannot be mutated by callers");
        clock.Advance(TimeSpan.FromMinutes(9));
        check(cache.Get()!=null,"DHT snapshot remains available before ten minutes");
        clock.Advance(TimeSpan.FromMinutes(1));
        check(cache.Get()==null,"DHT snapshot expires at ten minutes");

        using var live=new BtDhtBootstrap.SnapshotCache(TimeProvider.System);
        var fake=new Fake{Nodes=0,Snapshot=Saved(first)};
        using var engine=new BtDhtBootstrap.Engine(fake,live);
        check(fake.SaveCalls==0 && fake.Starts.Count==0,"attaching DHT wrapper causes no startup or snapshot");
        await engine.StartAsync();
        check(fake.Starts.Count==1 && fake.Starts[0].Length==0 && fake.SaveCalls==0,"empty cache keeps original startup");
        fake.Nodes=1;fake.RaiseState();
        check(fake.SaveCalls==1 && live.Get()!.SequenceEqual(first),"active engine snapshots usable nodes without new network requests");
        await engine.StopAsync();
        fake.Snapshot=Saved(second);
        await engine.StartAsync();
        check(fake.Starts.Count==2 && fake.Starts[1].SequenceEqual(first) &&
            live.Get()!.SequenceEqual(second),"same engine can restart and collect a fresh snapshot");
        await engine.StopAsync();
        int before=fake.SaveCalls;fake.RaiseState();
        check(fake.SaveCalls==before,"stopped engine starts no new snapshot work");

        using var fallbackCache=new BtDhtBootstrap.SnapshotCache(TimeProvider.System);
        fallbackCache.Offer(Saved(first));
        var broken=new Fake{FailSeed=true};
        using var fallback=new BtDhtBootstrap.Engine(broken,fallbackCache);
        await fallback.StartAsync();
        check(broken.Starts.Count==2 && broken.Starts[0].SequenceEqual(first) &&
            broken.Starts[1].Length==0 && fallbackCache.Get()==null,
            "rejected cached seed falls back once to the normal startup");
        await fallback.StopAsync();

        using var explicitCache=new BtDhtBootstrap.SnapshotCache(TimeProvider.System);
        explicitCache.Offer(Saved(first));
        var explicitFake=new Fake();
        using var explicitEngine=new BtDhtBootstrap.Engine(explicitFake,explicitCache);
        await explicitEngine.StartAsync(second);
        check(explicitFake.Starts.Single().SequenceEqual(second),"explicit engine bootstrap is never replaced by cached nodes");
        await explicitEngine.StopAsync();

        using var slowCache=new BtDhtBootstrap.SnapshotCache(TimeProvider.System);
        var pending=new TaskCompletionSource<ReadOnlyMemory<byte>>(TaskCreationOptions.RunContinuationsAsynchronously);
        var slow=new Fake{Nodes=1,SaveTask=pending.Task};
        using var slowEngine=new BtDhtBootstrap.Engine(slow,slowCache);
        await slowEngine.StartAsync();
        await slowEngine.StopAsync().WaitAsync(TimeSpan.FromMilliseconds(500));
        slow.SaveTask=Task.FromResult<ReadOnlyMemory<byte>>(Saved(second));
        await slowEngine.StartAsync();
        pending.SetResult(Saved(first));
        await Task.Yield();
        check(slowCache.Get()!.SequenceEqual(second),"late snapshot from a stopped session cannot overwrite a restarted session");
        await slowEngine.StopAsync();

        int created=0;
        var factories=Factories.Default.WithDhtCreator(()=>{created++;return new Fake();});
        using var decorated=BtDhtBootstrap.Attach(factories).CreateDht();
        check(created==1 && decorated is BtDhtBootstrap.Engine,
            "factory decoration keeps the existing DHT creator");
    }
    private sealed class Clock:TimeProvider
    {
        private long ticks;
        public override long TimestampFrequency=>TimeSpan.TicksPerSecond;
        public override long GetTimestamp()=>ticks;
        internal void Advance(TimeSpan amount)=>ticks+=amount.Ticks;
    }
    private sealed class Fake:IDhtEngine
    {
        public readonly List<byte[]> Starts=[];
        public byte[] Snapshot=Saved(Node());
        public Task<ReadOnlyMemory<byte>>? SaveTask;
        public int SaveCalls,Nodes;
        public bool FailSeed;
        public TimeSpan AnnounceInterval=>TimeSpan.Zero;
        public TimeSpan MinimumAnnounceInterval=>TimeSpan.Zero;
        public bool Disposed {get;private set;}
        public ITransferMonitor Monitor=>null!;
        public int NodeCount=>Nodes;
        public DhtState State=>DhtState.Ready;
        public event EventHandler<PeersFoundEventArgs>? PeersFound {add{} remove{}}
        public event EventHandler? StateChanged;
        public void Add(IEnumerable<ReadOnlyMemory<byte>> nodes){}
        public void Announce(InfoHash infoHash,int port){}
        public void GetPeers(InfoHash infoHash){}
        public Task<ReadOnlyMemory<byte>> SaveNodesAsync(){SaveCalls++;return SaveTask??Task.FromResult<ReadOnlyMemory<byte>>(Snapshot);}
        public Task SetListenerAsync(IDhtListener listener)=>Task.CompletedTask;
        public Task StartAsync()=>StartAsync(ReadOnlyMemory<byte>.Empty);
        public Task StartAsync(ReadOnlyMemory<byte> data)
        {
            Starts.Add(data.ToArray());
            if(FailSeed && !data.IsEmpty){FailSeed=false;return Task.FromException(new InvalidDataException("seed"));}
            return Task.CompletedTask;
        }
        public Task StopAsync()=>Task.CompletedTask;
        public void RaiseState()=>StateChanged?.Invoke(this,EventArgs.Empty);
        public void Dispose(){Disposed=true;StateChanged=null;}
    }
}
