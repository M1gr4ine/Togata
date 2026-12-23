using System.Diagnostics;
using MonoTorrent;
using MonoTorrent.Connections.Dht;
using MonoTorrent.Dht;

namespace Togata.Torrent;

// Only compact DHT routing nodes are retained, in memory, after explicit playback.
// No torrent identifiers, trackers, media, or files are retained here.
internal static class BtDhtBootstrap
{
    private static readonly SnapshotCache Cache=new(TimeProvider.System);
    internal static Factories Attach(Factories factories)
    {
        ArgumentNullException.ThrowIfNull(factories);
        return factories.WithDhtCreator(()=>new Engine(factories.CreateDht(),Cache));
    }

    internal sealed class SnapshotCache(TimeProvider clock) : IDisposable
    {
        private const int MaxEncoded=64*1024, NodeSize=26;
        private static readonly TimeSpan Lifetime=TimeSpan.FromMinutes(10);
        private readonly object gate=new();
        private byte[]? nodes;
        private long captured;
        private ITimer? expiry;
        private bool disposed;

        internal bool Offer(ReadOnlyMemory<byte> encoded)
        {
            var compact=Decode(encoded);
            return compact!=null && Store(compact);
        }

        internal static byte[]? Decode(ReadOnlyMemory<byte> encoded)
        {
            if(encoded.Length is <=2 or >MaxEncoded)return null;
            // SaveNodesAsync returns a canonical bencoded list of 26-byte
            // IPv4 compact nodes. StartAsync consumes the raw concatenation.
            // Parse this narrow format directly, without recursive input.
            var input=encoded.Span;
            if(input[0]!=(byte)'l' || input[^1]!=(byte)'e')return null;
            using var data=new MemoryStream();
            int at=1,count=0;
            while(at<input.Length-1)
            {
                if(++count>MaxEncoded/NodeSize || input.Length-at<3+NodeSize+1 ||
                    input[at]!=(byte)'2' || input[at+1]!=(byte)'6' || input[at+2]!=(byte)':')return null;
                at+=3;
                var node=input.Slice(at,NodeSize);
                if(PublicIPv4(node.Slice(20,4)) && (node[24]!=0 || node[25]!=0))data.Write(node);
                at+=NodeSize;
            }
            if(at!=input.Length-1)return null;
            var compact=data.ToArray();
            return compact.Length==0 || compact.Length>MaxEncoded?null:compact;
        }

        internal bool Store(byte[] compact)
        {
            lock(gate)
            {
                if(disposed)return false;
                nodes=compact;
                captured=clock.GetTimestamp();
                expiry??=clock.CreateTimer(_=>Expire(),null,Timeout.InfiniteTimeSpan,Timeout.InfiniteTimeSpan);
                expiry.Change(Lifetime,Timeout.InfiniteTimeSpan);
                return true;
            }
        }

        private static bool PublicIPv4(ReadOnlySpan<byte> b)=>
            b[0] is >0 and <224 and not 10 and not 127 &&
            !(b[0]==169 && b[1]==254 || b[0]==172 && b[1] is >=16 and <=31 ||
              b[0]==192 && b[1] is 0 or 168 || b[0]==100 && b[1] is >=64 and <=127 ||
              b[0]==198 && b[1] is 18 or 19);

        internal byte[]? Get()
        {
            lock(gate)
            {
                if(nodes==null || disposed)return null;
                var age=clock.GetElapsedTime(captured,clock.GetTimestamp());
                if(age<TimeSpan.Zero || age>=Lifetime){nodes=null;return null;}
                return (byte[])nodes.Clone();
            }
        }

        internal void Forget(byte[] attempted)
        {
            lock(gate)if(nodes!=null && nodes.AsSpan().SequenceEqual(attempted))nodes=null;
        }

        private void Expire()
        {
            lock(gate)
            {
                if(disposed || nodes==null)return;
                var age=clock.GetElapsedTime(captured,clock.GetTimestamp());
                if(age<TimeSpan.Zero || age>=Lifetime)nodes=null;
                else expiry?.Change(Lifetime-age,Timeout.InfiniteTimeSpan);
            }
        }

        public void Dispose()
        {
            lock(gate){disposed=true;nodes=null;expiry?.Dispose();expiry=null;}
        }
    }

    // Forward the full engine contract. Snapshot calls only serialize the current
    // routing table; they never schedule a background search or start an engine.
    internal sealed class Engine : IDhtEngine
    {
        private readonly IDhtEngine inner;
        private readonly SnapshotCache cache;
        private readonly object gate=new();
        private bool active,stopping,capturing;
        private long lastCapture,generation;
        internal Engine(IDhtEngine inner,SnapshotCache cache)
        {
            this.inner=inner;
            this.cache=cache;
            inner.StateChanged+=Changed;
            inner.PeersFound+=Found;
        }
        public TimeSpan AnnounceInterval=>inner.AnnounceInterval;
        public TimeSpan MinimumAnnounceInterval=>inner.MinimumAnnounceInterval;
        public bool Disposed=>inner.Disposed;
        public ITransferMonitor Monitor=>inner.Monitor;
        public int NodeCount {get{int count=inner.NodeCount;if(count>0)Capture();return count;}}
        public DhtState State=>inner.State;
        public event EventHandler<PeersFoundEventArgs>? PeersFound {add=>inner.PeersFound+=value;remove=>inner.PeersFound-=value;}
        public event EventHandler? StateChanged {add=>inner.StateChanged+=value;remove=>inner.StateChanged-=value;}
        public void Add(IEnumerable<ReadOnlyMemory<byte>> nodes)=>inner.Add(nodes);
        public void Announce(InfoHash infoHash,int port){inner.Announce(infoHash,port);Capture();}
        public void GetPeers(InfoHash infoHash){inner.GetPeers(infoHash);Capture();}
        public Task<ReadOnlyMemory<byte>> SaveNodesAsync()=>inner.SaveNodesAsync();
        public Task SetListenerAsync(IDhtListener listener)=>inner.SetListenerAsync(listener);
        public Task StartAsync()=>StartAsync(ReadOnlyMemory<byte>.Empty);
        public async Task StartAsync(ReadOnlyMemory<byte> nodes)
        {
            long run;
            lock(gate)
            {
                if(inner.Disposed)throw new ObjectDisposedException(nameof(Engine));
                stopping=false;active=false;capturing=false;lastCapture=0;
                run=++generation;
            }
            byte[]? saved=nodes.IsEmpty?cache.Get():null;
            if(saved==null)await inner.StartAsync(nodes).ConfigureAwait(false);
            else
            {
                try {await inner.StartAsync(saved).ConfigureAwait(false);}
                catch(Exception) when(!Stopped(run))
                {
                    cache.Forget(saved);
                    await inner.StartAsync(nodes).ConfigureAwait(false);
                }
            }
            lock(gate){if(!stopping && generation==run)active=true;}
            Capture();
        }
        private bool Stopped(long run){lock(gate)return stopping || inner.Disposed || generation!=run;}
        private void Changed(object? sender,EventArgs args)=>Capture();
        private void Found(object? sender,PeersFoundEventArgs args)=>Capture();
        private void Capture()
        {
            long run;
            lock(gate)
            {
                if(!active || stopping || capturing || inner.Disposed || inner.NodeCount<=0)return;
                long now=Stopwatch.GetTimestamp();
                if(lastCapture!=0 && Stopwatch.GetElapsedTime(lastCapture,now)<TimeSpan.FromSeconds(10))return;
                capturing=true;lastCapture=now;run=generation;
            }
            _=CaptureAsync(run);
        }
        private async Task CaptureAsync(long run)
        {
            try
            {
                var data=await inner.SaveNodesAsync().ConfigureAwait(false);
                lock(gate)if(!active || stopping || inner.Disposed || generation!=run)return;
                // Decode outside the lifecycle lock so closing never waits for parsing.
                var compact=SnapshotCache.Decode(data);
                if(compact!=null)lock(gate)if(active && !stopping && !inner.Disposed && generation==run)cache.Store(compact);
            }
            catch(Exception) { /* A snapshot must never interrupt playback. */ }
            finally {lock(gate)if(generation==run)capturing=false;}
        }
        public Task StopAsync()
        {
            lock(gate){stopping=true;active=false;capturing=false;generation++;}
            return inner.StopAsync();
        }
        public void Dispose()
        {
            lock(gate){stopping=true;active=false;capturing=false;generation++;}
            inner.StateChanged-=Changed;inner.PeersFound-=Found;
            inner.Dispose();
        }
    }
}
