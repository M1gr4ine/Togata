using Togata.Torrent;

namespace Togata.App;

public partial class PlayerPane
{
    private const string BtStorageFailure="读写 BT 临时文件失败，请检查磁盘空间和临时目录权限。";
    private TorrentPlayback? _torrent;
    private BtProbeStatus? _openingBt;

    private long _nextPeerSnapshot;
    private void RememberBtStart(MovieSource source)
    {
        if(_torrent is not {} stream || stream.SafetyRejected || Now<_nextPeerSnapshot)return;
        _nextPeerSnapshot=Now+60_000;
        string? key=source.BtEdition?.Measurement.Fingerprint ??
            (source.TorrentOption is {} option?BtMeasurement.FingerprintOf(option.Magnet):null);
        if(key!=null)_=RememberPeersAsync(stream,key);
    }

    private async Task RememberPeersAsync(TorrentPlayback stream,string key)
    {
        try
        {
            var start=await stream.CaptureStartupAsync();
            if(start!=null && _torrent==stream && !stream.SafetyRejected)
                _owner.KeepStartup(key,start);
        }
        catch(Exception e){App.Log("BT startup snapshot "+e.GetType().Name);}
    }

    private string BtStartupTimeout()
    {
        if(_torrent!=null)return "已读取正片片头，等待首帧超时。可能仍在等后续分片或处理视频。";
        if(_openingBt is not {} status)return "获取 BT 版本信息超时。";
        App.Log($"BT timeout phase={status.Stage} peers={status.Found} connected={status.Connected} active={status.ActivePeers} failed={status.Failed} pieces={status.VerifiedPieces} bytes={status.LiveBytes}");
        return status.Stage=="video"
            ? "等待片头超时。"+status.TimeoutMessage+"\n"+BtPeerHint(status)
            : status.TimeoutMessage;
    }

    private static string BtPeerHint(BtProbeStatus status)
    {
        var received=status.LiveBytes;
        string detail=received>0
            ? $"已收 {received/1048576d:0.##} MiB  ·  已校验 {status.VerifiedPieces} 片"
            : $"握手成功 {status.Connected} 次  ·  连接失败 {status.Failed} 次";
        return $"发现 {status.Found} 个节点  ·  当前连接 {status.ActivePeers} 个  ·  {detail}";
    }

    private void ShowBtProgress()
    {
        var elapsed=(int)((Now-_attemptStart)/1000);
        if(_torrent is {} stream)
        {
            InterTitle.Text=stream.ConnectedPeers==0 && stream.PieceWaitSeconds>=1
                ? "正在重新连接 BT 节点" : "正在缓冲 BT 正片";
            InterText.Text=$"当前连接 {stream.ConnectedPeers} 个  ·  已收 {stream.PayloadBytesReceived/1048576d:0.##} MiB  ·  {elapsed} 秒";
            return;
        }
        if(_openingBt is not {} status)return;
        var phase=status.Stage;
        InterTitle.Text=phase switch
        {
            "metadata"=>"正在向节点获取 BT 清单",
            "manifest"=>"正在检查 BT 清单",
            "video" when status.ActivePeers>0 && status.LiveBytes>0=>"正在接收正片片头",
            "video" when status.ActivePeers>0=>"已连接，正在等待分片",
            "video" when status.Connected>0=>"正在重新连接 BT 节点",
            "video" when status.Found==0 && status.Failed==0=>"正在寻找 BT 节点",
            "video"=>"正在连接 BT 节点",
            "decode"=>"正在解码正片",
            _=>"正在获取 BT 清单"
        };
        var hint=phase=="video"?BtPeerHint(status):"只读取正片，点左上角返回可停止";
        InterText.Text=hint+$"  ·  {elapsed} 秒";
    }
    private readonly List<Task> _btTasks=[];

    // Ownership transfers only on the UI thread. A late result from an old
    // route must release its own engine, never close the current session.
    private Task<TorrentPlayback?> BeginTorrent(string input,BtOption? option,CancellationToken token)
    {
        async Task<TorrentPlayback?> Open()
        {
            var status=_openingBt=new BtProbeStatus();
            var folder=Path.Combine(Path.GetTempPath(),"Togata","bt");
            var recent=option==null?null:_owner.RecentBt(option);
            var metadata=option==null || recent!=null?Array.Empty<byte>():await _owner.ReadBtManifest(option,token);
            var stream=await Task.Run(()=>TorrentPlayback.OpenAsync(input,folder,token,metadata,recent,status),token);
            if(token.IsCancellationRequested)
            {
                await ReleaseTorrent(stream);
                return null;
            }
            _openingBt=null;
            _torrent=stream;
            _nextPeerSnapshot=0;
            ResetBtStats();
            SampleBtStats();
            return stream;
        }

        _btTasks.RemoveAll(t=>t.IsCompleted);
        var opening=Open();
        _btTasks.Add(opening);
        return opening;
    }

    private static Task ReleaseTorrent(TorrentPlayback stream)=>Task.Run(async ()=>
    {
        try {await stream.DisposeAsync();}
        catch(Exception e){App.Log("BT cleanup "+e.GetType().Name);}
    });

    private void CloseTorrent()
    {
        _openingBt=null;
        ResetBtStats();
        if(_torrent==null)return;
        _btTasks.Add(ReleaseTorrent(_torrent));
        _torrent=null;
    }

    private async Task DrainTorrents()
    {
        try {await Task.WhenAll(_btTasks).WaitAsync(TimeSpan.FromSeconds(10));}
        catch(Exception e){App.Log("BT shutdown "+e.GetType().Name);}
        _btTasks.Clear();
    }
}
