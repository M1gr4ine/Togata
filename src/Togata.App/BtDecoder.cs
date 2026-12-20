using Togata.Playback;
using Togata.Torrent;

namespace Togata.App;

internal static class BtDecoder
{
    internal static bool Decoded(PlayerState state)=>state.IsPlaying && !state.IsBuffering && !state.IsPaused &&
        state.Position>=.35 && state.Width>0 && state.Height>0 && state.Duration>0 && double.IsFinite(state.Duration) &&
        state.VideoCodec.Length>0 && state.AudioCodec.Length>0;

    // A magnet, a responsive peer and even a parsed container are insufficient.
    // Wait for playback restart, decoded audio/video and an advancing clock.
    internal static async Task<PlayerState> SampleAsync(TorrentPlayback stream,CancellationToken ct)
    {
        await using var player=new MpvPlayer(0,headless:true,headlessGpu:true);
        player.SetMuted(true);
        var started=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        player.PlaybackStarted+=_=>started.TrySetResult();
        int failed=0;
        Exception Failure()=>stream.SafetyRejected?new BtSafetyException("扫描未通过，试播已停止。"):new InvalidDataException("试播未能读取音视频");
        player.Error+=_=>{Interlocked.Exchange(ref failed,1);started.TrySetException(Failure());};
        player.LoadTorrentProbe(stream.Address.AbsoluteUri);
        await started.Task.WaitAsync(ct).ConfigureAwait(false);
        double first=player.State.Position;
        while(true)
        {
            ct.ThrowIfCancellationRequested();
            if(stream.SafetyRejected || Volatile.Read(ref failed)!=0)throw Failure();
            var state=player.State;
            if(Decoded(state) && state.Position-first>=.25)return state;
            if(stream.ProbeLimitReached)throw new IOException("已用完本次探测流量");
            await Task.Delay(55,ct).ConfigureAwait(false);
        }
    }
}
