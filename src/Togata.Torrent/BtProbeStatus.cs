using MonoTorrent.Client;

namespace Togata.Torrent;

// Safe diagnostics for an incomplete probe. Never retain the magnet, filename or peer addresses.
public sealed class BtProbeStatus
{
    internal ProbeBudget? Budget {get;set;}
    public long Received=>Budget?.Received??0;
    public long Sent=>Budget?.Sent??0;
    private volatile string stage="start";
    public string Stage {get=>stage;internal set=>stage=value;}
    private int found,connected,failed,unreachable,announces,pieces;
    public int Found=>Volatile.Read(ref found);
    public int Connected=>Volatile.Read(ref connected);
    public int Failed=>Volatile.Read(ref failed);
    public int Unreachable=>Volatile.Read(ref unreachable);
    public int Announced=>Volatile.Read(ref announces);
    public int VerifiedPieces=>Volatile.Read(ref pieces);
    public int IgnoredFiles {get;internal set;}
    public int PieceLength {get;internal set;}
    public int DhtNodes {get;internal set;}
    public long PayloadBytes {get;internal set;}
    public long PayloadSent {get;internal set;}
    public long HeaderMilliseconds {get;internal set;}

    internal void Observe(TorrentManager manager)
    {
        IgnoredFiles=manager.Files.Count-1;
        PieceLength=manager.Torrent!.PieceLength;
        manager.PeersFound+=(_,e)=>Interlocked.Add(ref found,e.NewPeers);
        manager.PeerConnected+=(_,_)=>Interlocked.Increment(ref connected);
        manager.ConnectionAttemptFailed+=(_,e)=>
        {
            Interlocked.Increment(ref failed);
            if(e.Reason==ConnectionFailureReason.Unreachable)Interlocked.Increment(ref unreachable);
        };
        manager.TrackerManager.AnnounceComplete+=(_,e)=>{if(e.Successful)Interlocked.Increment(ref announces);};
        manager.PieceHashed+=(_,e)=>{if(e.HashPassed)Interlocked.Increment(ref pieces);};
    }

    internal void Snapshot(ClientEngine engine,TorrentManager? manager)
    {
        DhtNodes=engine.Dht.NodeCount;
        PayloadBytes=manager?.Monitor.DataBytesReceived??0;
        PayloadSent=manager?.Monitor.DataBytesSent??0;
    }
}
