namespace Togata.App;

// Only the UI thread owns this state. mpv reports restarts without a request ID.
internal sealed class PlayerScrub
{
    internal readonly record struct Request(long Id,double Target,double ReleasedMs,double? SentMs=null);
    private long _id;
    private double? _unmatchedRestart;
    private double? _btWitnessPosition, _btWitnessAt;

    public bool Dragging { get; private set; }
    public Request? Pending { get; private set; }
    public bool HoldsPosition => Dragging || Pending!=null || AtEnd;
    public bool AtEnd { get; private set; }

    // mpv has closed its playlist entry. Preserve capture until the user's
    // final position is known; seeking the old entry would be a no-op.
    public void EndReached()
    {
        AtEnd=true;
        if (Dragging) Pending=null;
    }

    public bool ResolveEnd(double duration,bool paused,out Request? reopen)
    {
        reopen=null;
        if (!AtEnd || Dragging) return false;
        if (Pending is { } request &&
            (request.SentMs==null || paused || request.Target<duration-0.15))
            reopen=request;
        Reset();
        return true;
    }

    public static double At(double x,double width,double duration)
    {
        // The 12 DIP thumb keeps its centre 6 DIP inside either end of the rail.
        double fraction=Math.Clamp((x-6)/Math.Max(1,width-12),0,1);
        return Clamp(fraction*duration,duration);
    }

    private static double Clamp(double target,double duration) =>
        Math.Clamp(target,0,Math.Max(0,duration-0.15));

    public double CarryOver(double position,bool sameEdition,double nextDuration)
    {
        double last=Pending?.Target??position;
        if (!sameEdition || !double.IsFinite(last) || last<=0 ||
            nextDuration>0 && last>=nextDuration) return 0;
        return last;
    }

    public void Begin() => Dragging=true;
    public void CancelDrag() => Dragging=false;

    public bool Release(double target,double duration,double nowMs)
    {
        if (!Dragging) return false;
        Dragging=false;
        return Queue(target,duration,nowMs);
    }

    public bool Queue(double target,double duration,double nowMs)
    {
        if (Dragging || !double.IsFinite(duration) || duration<=0 || !double.IsFinite(target)) return false;
        _unmatchedRestart=null;
        _btWitnessPosition=_btWitnessAt=null;
        Pending=new Request(++_id,Clamp(target,duration),nowMs);
        return true;
    }

    // Loading can finish after the pointer was released. Recheck the actual
    // duration once, and only send the latest target after mpv is ready.
    public Request? Take(double duration,double nowMs)
    {
        if (AtEnd || Dragging || Pending is not { SentMs:null } request) return null;
        return Pending=request with {SentMs=nowMs,Target=Clamp(request.Target,duration)};
    }

    public bool Complete(double position,double engineMs,double observedMs)
    {
        if (AtEnd || Pending is not { SentMs:double sent } request || observedMs<sent) return false;
        if (observedMs-engineMs<sent-0.5 || !double.IsFinite(position) ||
            Math.Abs(position-request.Target)>0.5)
        {
            _unmatchedRestart=observedMs;
            return false;
        }
        Pending=null;
        return true;
    }

    // A restart can report the previous frame. Only trust a later, non-buffering
    // snapshot near this request, never a speculative time-pos during the seek.
    public bool Reconcile(double position,bool buffering,double nowMs)
    {
        if (AtEnd || buffering || _unmatchedRestart is not double observed || nowMs-observed<100 ||
            Pending is not { } request || !double.IsFinite(position) ||
            Math.Abs(position-request.Target)>0.5) return false;
        Pending=null;
        return true;
    }

    // Some demuxers advance at the target without emitting a matching restart.
    // A single time-pos can be speculative, so require two non-buffering,
    // actively playing samples near the latest target with real progression.
    public bool ReconcileBt(double position,bool buffering,bool playing,double nowMs)
    {
        if(AtEnd || Dragging || Pending is not {SentMs:double sent} request ||
           buffering || !playing || !double.IsFinite(position) || nowMs<sent+100 ||
           position<request.Target-0.5 || position>request.Target+2)
        {
            _btWitnessPosition=_btWitnessAt=null;
            return false;
        }
        if(_btWitnessPosition is double prior && _btWitnessAt is double at &&
           nowMs-at>=100 && position>prior+0.05)
        {
            Pending=null;
            _btWitnessPosition=_btWitnessAt=null;
            return true;
        }
        if(_btWitnessAt==null || nowMs-_btWitnessAt>2000)
        {
            _btWitnessPosition=position;
            _btWitnessAt=nowMs;
        }
        return false;
    }

    // Measure from dispatch, excluding any time spent waiting for the first frame.
    // A missing piece can also be prefetch, so do not attribute it to the target.
    public string? BtWait(double nowMs,int? peers,double pieceWaitSeconds)
    {
        if (AtEnd || Dragging || Pending is not {SentMs:double sent} || nowMs-sent<350) return null;
        string phase=pieceWaitSeconds<=0 ? "等待画面" : peers==0 ? "等待节点" : "等待分片";
        return $"定位 · {phase} {(int)((nowMs-sent)/1000)} 秒";
    }

    // Do not silently revert the scrubber while waiting for remote pieces.
    // Once this deadline elapses the caller displays a retryable failure.
    public Request? BtTimeout(double nowMs) =>
        !AtEnd && !Dragging && Pending is {SentMs:double sent} request && nowMs-sent>=90000 ? request : null;

    // An old HTTP read can outlast our UI deadline. Reopen once at the last
    // release, rather than losing the target to the stale decoder clock.
    public Request? RetryAt(double position,bool buffering,double nowMs,double speed)
    {
        if (AtEnd || Dragging || Pending is not {SentMs:double sent} request || nowMs-sent<RemoteDeadlineMs)
            return null;
        double delta=position-request.Target;
        if (!buffering && delta>=-0.5 && delta<=0.5+Math.Max(0,speed)*(nowMs-sent)/1000)
            return null;
        return request;
    }

    private const int RemoteDeadlineMs=13500;

    public bool Expire(double nowMs,bool remoteFile=false)
    {
        if (Dragging || Pending is not { SentMs:double sent } || nowMs-sent<(remoteFile?RemoteDeadlineMs:8000)) return false;
        Pending=null;
        return true;
    }

    public void Reset()
    {
        AtEnd=false;
        _unmatchedRestart=null;
        _btWitnessPosition=_btWitnessAt=null;
        Dragging=false;
        Pending=null;
    }
}
