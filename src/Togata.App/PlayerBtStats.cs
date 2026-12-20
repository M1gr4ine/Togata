using Togata.Playback;

namespace Togata.App;

public partial class PlayerPane
{
    // UI-thread samples of peer payload, independent of whether the info panel is open.
    private readonly Queue<(long At,long Bytes)> _btSamples=new();
    private double? _btReceiveRate;

    private void ResetBtStats()
    {
        _btSamples.Clear();
        _btReceiveRate=null;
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

    private void ShowBtStats(PlayerState state)
    {
        if(_torrent==null)return;
        double? needed=BtRequiredRate(state);
        Stat("BT 接收",_btReceiveRate is double received ? $"近 10 秒 {received:0.00} MB/s" : "采样中（约 10 秒）");
        Stat("估算需求",needed is double rate ? $"{rate:0.00} MB/s（全片平均 · 当前倍速）" : "等待影片时长");
        Stat("BT 节点",$"{Math.Max(0,_torrent.ConnectedPeers)} 个已连接");
        bool waiting=state.IsBuffering && !state.IsPaused && !_pauseRequested && !_scrub.HoldsPosition;
        string note=waiting
            ? _btReceiveRate is double current && needed is double target && current<target*.8
                ? "接收速度低于全片平均需求"
                : "正在等待连续分片或补足缓存"
            : "缓存充足时可能暂时停止接收";
        Stat("缓冲说明",note);
    }
}
