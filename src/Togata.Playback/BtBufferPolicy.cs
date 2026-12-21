[assembly: System.Runtime.CompilerServices.InternalsVisibleTo("Togata.Torrent.Specs")]

namespace Togata.Playback;

// Owned by the mpv event thread. Recovery is measured in playable media
// seconds, independently of how many (possibly scattered) pieces BT has.
internal sealed class BtBufferPolicy(long bytes, double start)
{
    private const long MiB=1024*1024;
    internal const double FastStart=.5;
    internal int ForwardMiB {get;}=Budget(GC.GetGCMemoryInfo().TotalAvailableMemoryBytes);
    internal double ResumeSeconds {get;private set;}=FastStart;
    private double? target=start, firstPosition;
    private long? stalledAt, lastStall;
    private int recentStalls;

    // A ceiling, not a preallocation. Keep the previous floor on small hosts.
    internal static int Budget(long available) => (int)Math.Clamp(available/MiB/24/64*64,256,1024);

    internal void Seek(double seconds)
    {
        target=seconds;
        firstPosition=null;
        stalledAt=null;
        ResumeSeconds=FastStart;
    }

    internal void Observe(PlayerState state,long now)
    {
        if(state.IsPaused)return;
        if(target is double wanted)
        {
            // A seek can publish a speculative clock or a late restart for
            // the previous position. Require movement near the new target.
            if(!state.IsPlaying)return;
            if(firstPosition==null && Math.Abs(state.Position-wanted)<2)firstPosition=state.Position;
            if(firstPosition==null || state.Position<firstPosition+.5)return;
            target=null;
        }
        if(state.IsBuffering)
        {
            if(stalledAt==null)
            {
                stalledAt=now;
                recentStalls=Math.Min(2,recentStalls+1);
            }
            // A very slow peer should not turn a larger reserve into a long
            // mandatory wait. mpv can also resume early at EOF or a full cache.
            if(now-stalledAt>=20000)ResumeSeconds=Math.Min(ResumeSeconds,6);
            return;
        }
        if(!state.IsPlaying)return;
        if(stalledAt!=null)
        {
            lastStall=now;
            stalledAt=null;
        }
        if(lastStall is long last && now-last>=90000)recentStalls=0;
        // Leave room for variable bitrate peaks and demuxer overhead.
        double limit=bytes>0 && state.Duration>0
            ? Math.Clamp(Math.Floor(.7*ForwardMiB*MiB*state.Duration/bytes),2,24)
            : 24;
        ResumeSeconds=Math.Min(limit,12+6*recentStalls);
    }
}
