using Togata.Torrent;

namespace Togata.App;

public partial class PlayerPane
{
    private TorrentPlayback? _torrent;
    private BtProbeStatus? _openingBt;

    private string BtStartupTimeout()
    {
        if(_torrent!=null)return "已读取正片片头，等待首帧超时。可能仍在等后续分片或处理视频。";
        if(_openingBt is not {} status)return "获取 BT 版本信息超时。";
        App.Log($"BT timeout phase={status.Stage} peers={status.Found} connected={status.Connected} pieces={status.VerifiedPieces}");
        return status.Stage=="video"
            ? "等待片头超时。"+status.TimeoutMessage+$"\n发现 {status.Found} 个节点  ·  已握手 {status.Connected} 次  ·  已校验 {status.VerifiedPieces} 个分片"
            : status.TimeoutMessage;
    }

    private void ShowBtProgress()
    {
        if(_openingBt is not {} status || _torrent!=null)return;
        var phase=status.Stage;
        InterTitle.Text=phase switch
        {
            "manifest"=>"正在检查 BT 清单",
            "video" when status.Connected>0=>"正在接收正片片头",
            "video"=>"正在连接 BT 节点",
            "decode"=>"正在解码正片",
            _=>"正在获取 BT 清单"
        };
        var hint=phase=="video"
            ?$"发现 {status.Found} 个节点  ·  已握手 {status.Connected} 次  ·  已校验 {status.VerifiedPieces} 个分片"
            :"只读取正片，按 Esc 可退出";
        InterText.Text=hint+$"  ·  {(int)((Now-_attemptStart)/1000)} 秒";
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
