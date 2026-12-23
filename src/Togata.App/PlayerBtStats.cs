using Togata.Playback;

namespace Togata.App;

public partial class PlayerPane
{
    // UI-thread samples of peer payload, independent of whether the info panel is open.
    private readonly Queue<(long At,long Bytes)> _btSamples=new();
    private double? _btReceiveRate;
    private long _btWaitStarted,_btWaitTotal;
    private int _btInterruptions;

    private void ResetBtStats()
    {
        _btSamples.Clear();
        _btReceiveRate=null;
        _btWaitStarted=_btWaitTotal=_btInterruptions=0;
    }

    private void ObserveBtWait(PlayerState state)
    {
        if(_torrent==null)return;
        long now=Now;
        bool waiting=state.IsBuffering && !state.IsPaused && !_pauseRequested && !_scrub.HoldsPosition;
        if(waiting && _btWaitStarted==0)
        {
            _btWaitStarted=now;
            _btInterruptions++;
        }
        else if(!waiting && _btWaitStarted!=0)
        {
            _btWaitTotal+=now-_btWaitStarted;
            _btWaitStarted=0;
        }
    }

    private void SampleBtStats()
    {
        if(_torrent==null)return;
        long now=Now,bytes=_torrent.PayloadBytesReceived;
        if(_btSamples.Count>0)
        {
            var last=_btSamples.Last();
            if(now<last.At || bytes<last.Bytes)ResetBtStats();
            else if(now-last.At<500)return;
        }
        _btSamples.Enqueue((now,bytes));
        // Keep a boundary sample, but discard stale samples after a long UI pause.
        while(_btSamples.Count>1 && (_btSamples.Skip(1).First().At<=now-10000 ||
                                     _btSamples.Peek().At<now-11000))
            _btSamples.Dequeue();
        var first=_btSamples.Peek();
        long elapsed=now-first.At;
        _btReceiveRate=elapsed>=9000 ? (bytes-first.Bytes)*1000d/elapsed/1000000d : null;
    }

    private double? BtRequiredRate(PlayerState state)
    {
        if(_torrent==null || _torrent.Length<=0 || !double.IsFinite(state.Duration) ||
           state.Duration<=0 || !double.IsFinite(state.Speed) || state.Speed<=0)return null;
        return _torrent.Length/state.Duration*state.Speed/1000000d;
    }

    private string? BtSeekStatus() => _scrub.Pending==null ? null :
        _scrub.BtWait(SeekNow,_torrent?.ConnectedPeers,_torrent?.PieceWaitSeconds??0);

    private void ShowBtStats(PlayerState state)
    {
        if(_torrent==null)return;
        double? needed=BtRequiredRate(state);
        Stat("BT 接收",_btReceiveRate is double received ? $"近 10 秒 {received:0.00} MB/s" : "采样中（约 10 秒）");
        Stat("估算需求",needed is double rate ? $"{rate:0.00} MB/s（全片平均 · 当前倍速）" : "等待影片时长");
        Stat("BT 节点",$"{Math.Max(0,_torrent.ConnectedPeers)} 个已连接");
        long total=_btWaitTotal+(_btWaitStarted==0?0:Now-_btWaitStarted);
        Stat("中途缓冲",$"{_btInterruptions} 次 · 共 {total/1000d:0.0} 秒");
        bool waiting=state.IsBuffering && !state.IsPaused && !_pauseRequested && !_scrub.HoldsPosition;
        double pieceWait=_torrent.PieceWaitSeconds;
        if(_scrub.Pending is { } request && !_scrub.Dragging)
        {
            // The decoder's last reserve can belong to the previous position.
            Stat("缓冲","目标位置尚未确认");
            Stat("缓冲说明",$"{BtSeekStatus()??"定位中"} · 目标 {Display.Time(request.Target)}");
            return;
        }
        string note=_scrub.Dragging ? "正在选择播放位置" :
            state.IsPaused || _pauseRequested ? "已暂停" :
            !waiting ? "当前未在缓冲" :
            _torrent.ConnectedPeers==0 ? "等待节点连接，可在「画质」换源" :
            pieceWait>=1 ? $"等待 {_torrent.PieceBytes/1048576d:0.##} MiB 分片，已等 {pieceWait:0} 秒" :
            _btReceiveRate is double current && needed is double target && current<target*.8
                ? "近 10 秒接收低于全片平均需求" : $"正在补足 {state.BtResumeSeconds:0.#} 秒缓存";
        Stat("缓冲说明",note);
    }
}
