using MonoTorrent;
using MonoTorrent.Connections.Dht;
using MonoTorrent.Dht;

namespace Togata.Media;

internal sealed class DhtReuse : IDisposable
{
    private readonly object gate = new();
    private byte[] compact = [];
    private long expires;
    private Timer? expiration;

    public Factories Attach(Factories factories, Action<IDhtEngine> created) => factories.WithDhtCreator(() =>
    {
        var engine = new Engine(factories.CreateDht(), this);
        created(engine);
        return engine;
    });

    public async Task Remember(IDhtEngine engine)
    {
        if (engine.NodeCount == 0) return;
        byte[] bytes = (await engine.SaveNodesAsync()).ToArray();
        if (bytes.Length is <= 2 or > (64 << 10) || bytes[0] != 'l' || bytes[^1] != 'e') return;
        using var clean = new MemoryStream();
        int pos = 1;
        while (pos < bytes.Length - 1)
        {
            if (pos + 29 >= bytes.Length || !bytes.AsSpan(pos, 3).SequenceEqual("26:"u8)) return;
            if (PublicAddress(bytes.AsSpan(pos + 23, 4)) && (bytes[pos + 27] != 0 || bytes[pos + 28] != 0))
                clean.Write(bytes, pos + 3, 26);
            pos += 29;
        }
        if (pos != bytes.Length - 1 || clean.Length == 0) return;
        lock (gate)
        {
            compact = clean.ToArray();
            expires = Environment.TickCount64 + 600_000;
            expiration ??= new Timer(_ => Expire());
            expiration.Change(600_000, Timeout.Infinite);
        }
    }

    private void Expire()
    {
        lock (gate)
        {
            long remaining = expires - Environment.TickCount64;
            if (remaining <= 0) compact = [];
            else expiration?.Change(remaining, Timeout.Infinite);
        }
    }

    public void Dispose()
    {
        lock (gate)
        {
            expiration?.Dispose();
            expiration = null;
            compact = [];
        }
    }

    private ReadOnlyMemory<byte> Known()
    {
        lock (gate)
        {
            if (expires < Environment.TickCount64) compact = [];
            return compact;
        }
    }

    private static bool PublicAddress(ReadOnlySpan<byte> address) => address[0] switch
    {
        0 or 10 or 127 or >= 224 => false,
        100 => address[1] is < 64 or > 127,
        169 => address[1] != 254,
        172 => address[1] is < 16 or > 31,
        192 => address[1] is not (0 or 168),
        198 => address[1] is not (18 or 19),
        _ => true
    };

    private sealed class Engine(IDhtEngine inner, DhtReuse cache) : IDhtEngine
    {
        public event EventHandler<PeersFoundEventArgs>? PeersFound { add => inner.PeersFound += value; remove => inner.PeersFound -= value; }
        public event EventHandler? StateChanged { add => inner.StateChanged += value; remove => inner.StateChanged -= value; }
        public TimeSpan AnnounceInterval => inner.AnnounceInterval;
        public TimeSpan MinimumAnnounceInterval => inner.MinimumAnnounceInterval;
        public bool Disposed => inner.Disposed;
        public ITransferMonitor Monitor => inner.Monitor;
        public int NodeCount => inner.NodeCount;
        public DhtState State => inner.State;
        public void Add(IEnumerable<ReadOnlyMemory<byte>> nodes) => inner.Add(nodes);
        public void Announce(InfoHash infoHash, int port) => inner.Announce(infoHash, port);
        public void GetPeers(InfoHash infoHash) => inner.GetPeers(infoHash);
        public Task<ReadOnlyMemory<byte>> SaveNodesAsync() => inner.SaveNodesAsync();
        public Task SetListenerAsync(IDhtListener listener) => inner.SetListenerAsync(listener);
        public Task StartAsync() => StartAsync(ReadOnlyMemory<byte>.Empty);
        public Task StartAsync(ReadOnlyMemory<byte> nodes) => inner.StartAsync(nodes.IsEmpty ? cache.Known() : nodes);
        public Task StopAsync() => inner.StopAsync();
        public void Dispose() => inner.Dispose();
    }
}
