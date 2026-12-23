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
    /// <summary>Describe the last observed startup phase without assuming the underlying cause.</summary>
    public string TimeoutMessage=>DescribeTimeout(Stage,Connected,VerifiedPieces);
    internal static string DescribeTimeout(string phase,int connected,int pieces)=>phase switch
    {
        "metadata"=>"获取 BT 清单超时，暂未完成种子信息读取。",
        "manifest"=>"BT 清单检查尚未完成。",
        "video" when pieces>0=>"已有分片通过校验，正片片头仍在准备或检查中。",
        "video" when connected>0=>"曾连接到节点，尚未收到通过校验的正片分片。",
        "video"=>"尚未收到通过校验的正片分片，可能仍在连接或等待供片。",
        "decode"=>"片头已读取，播放器尚未出画，可能仍在等待分片或处理视频。",
        _=>"BT 启动准备尚未完成。"
    };
    // The status may outlive a cancelled session. Do not keep a manager alive
    // through its diagnostics, especially after a failed probe.
    private volatile WeakReference<TorrentManager>? current;
    private TorrentManager? Live=>current?.TryGetTarget(out var manager)==true?manager:null;
    public int ActivePeers=>Live?.OpenConnections??0;
    public long LiveBytes=>Live?.Monitor.DataBytesReceived??PayloadBytes;
    private volatile bool storageFailed;
    public bool StorageFailed=>Live?.Error!=null || storageFailed;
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
        current=new(manager);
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
        storageFailed=manager?.Error!=null;
        current=null;
    }
}
