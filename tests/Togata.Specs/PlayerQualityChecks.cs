global using Togata.Core;
using System.Diagnostics;
using Togata.Playback;

namespace Togata.App;

// Exercise the actual player selection logic, with a controlled async master
// response and a record of playback requests. No native player or WPF window.
internal static class App { public static bool BackgroundCheck; public static void Log(string _) { } }

public partial class PlayerPane
{
    private sealed class Desk
    {
        public Desk Hls => this;
        public readonly TaskCompletionSource<MovieSource> Probe = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public async Task<(int Width,int Height,double DurationSeconds,int LatencyMs,bool Measured,int[] AvailableTiers,int[] MeasuredTiers,string MasterRevision,string Codec,int Discontinuities,int OpeningKbps)>
            CheckAsync(string url,int height,CancellationToken token)
        {
            var result=await Probe.Task.WaitAsync(token);
            return (result.Width,result.Height,result.DurationSeconds,result.StartupMs,result.Measured,result.AvailableTiers,result.MeasuredTiers,result.MasterRevision,
                result.Codec,result.Discontinuities,result.OpeningKbps);
        }
        public List<MovieSource> Sources(Film movie,QualityMode mode)=>MovieSource.RankFor(movie.Sources,mode).ToList();
    }
    private readonly Desk _desk=new();
    private readonly Profile P=new();
    private readonly HashSet<string> _tried=new(StringComparer.Ordinal);
    private readonly CancellationTokenSource _lifetime=new();
    private MovieSource? _source;
    private Film? _movie;
    private readonly PlayerState _state=new() {Duration=5400};
    private long _click=Stopwatch.GetTimestamp();
    private bool _playing=true,_finished=false,_closing=false,_failed=false,_pauseRequested=false,_paused=false;
    private readonly List<MovieSource> _started=[];
    private object? _menuAnchor=null;
    private object LineButton {get;}=new();
    private (bool IsOpen,bool Detached) Sheet=(false,true);
    private (bool HoldsPosition,bool Other) _scrub=(false,false);
    private void RenderLines() { }
    private void RefreshLines() { }
    private string _notice="";
    private void InfoMessage(string message)=>_notice=message;
    private void ClearNotice()=>_notice="";
    private void Commit() { }
    private void Fail(string message,bool retry) { _failed=true; _notice=message; }
    private void Start(MovieSource candidate,bool direct)
    {
        _changingGrade?.Cancel();
        _source=candidate;
        _tried.Add(candidate.Url);
        _started.Add(candidate);
    }

    internal static async Task RunQualityChecks(Action<bool,string> check)
    {
        MovieSource Route(int width,int height)=>new() {
            Url=$"https://test.invalid/{width}.mp4", Width=width,Height=height,DurationSeconds=5400,Measured=true };
        var sd=Route(1280,720);
        var hd=Route(1920,1080);
        var uhd=Route(3840,1608);
        var qhd=Route(2560,1440);
        var master=hd with {Url="https://test.invalid/adaptive.m3u8", TargetHeight=1080,AvailableTiers=[720,1080,1440,2160]};
        var seed=new Film {Id="mock",Title="测试",Year=1996,Origin=Origin.Community,DurationSeconds=5400};
        PlayerPane Playing(MovieSource first,QualityMode preference=QualityMode.Hd,bool locked=false)
        {
            var player=new PlayerPane{_movie=seed with {Sources=[first]},_source=first};
            player.P.Quality=preference;
            player.P.QualityPicked=locked;
            player.ConfigureQuality(player._movie,first,false);
            player._tried.Add(first.Url);
            return player;
        }
        void Merge(PlayerPane player,MovieSource next)=>player.MergeAvailable([seed with {Sources=[next]}]);

        var auto=Playing(sd,QualityMode.Highest);
        Merge(auto,hd);
        check(auto._started.SequenceEqual([hd]) && auto.CompatibleRoute()==sd,
            "early upgrade retains playable route on failure");
        Merge(auto,uhd);
        check(auto._started.SequenceEqual([hd,uhd]) && auto.CompatibleRoute()==hd,
            "late highest upgrade can advance twice and retain the previous edition");
        auto.Start(auto.CompatibleRoute()!,false);
        Merge(auto,uhd);
        check(auto._source==hd && auto._started.Count==3 && auto.CompatibleRoute()==sd,
            "failed upgrade cannot create a retry loop");

        var browsing=Playing(sd,QualityMode.Highest);
        browsing.Sheet.IsOpen=true;
        browsing._menuAnchor=browsing.LineButton;
        browsing._showingBt=true;
        Merge(browsing,hd);
        check(browsing._started.Count==0 && browsing._movie!.Sources.Contains(hd),
            "late direct routes remain available without interrupting BT selection");

        var standard=Playing(sd);
        Merge(standard,uhd);
        Merge(standard,hd);
        check(standard._started.SequenceEqual([hd]),"default waits for matching HD");
        var strict=Playing(hd,QualityMode.Hd,true);
        Merge(strict,uhd);
        check(!strict._started.Any() && strict.CompatibleRoute()==null,"fixed quality never silently changes");
        strict._awaitingSize=true;
        check(!strict.DecodedSize(new PlayerState{Width=1280,Height=720,Duration=5400}) && strict._failed && !strict._awaitingSize,
            "decoded mismatch fails a fixed selection");
        var edit=Playing(hd,QualityMode.Highest);
        Merge(edit,uhd with {DurationSeconds=5460});
        check(edit.CompatibleRoute()==null && !edit._started.Any(),"a different cut never inherits this timeline");

        var temporary=Playing(master,QualityMode.Uhd,true);
        temporary.ConfigureQuality(seed,master,true,QualityMode.Qhd);
        check(temporary._playQuality==QualityMode.Qhd && temporary._strictTier &&
            temporary.P.FilterGrade==QualityMode.Uhd && !temporary._autoChoice,
            "a temporary checked HLS variant requests its own strict tier without changing the global filter");

        var pending=Playing(master);
        pending._failed=true;
        pending._playing=false;
        var select=pending.SwitchGradeAsync(QualityMode.Qhd);
        Merge(pending,hd);
        check(!pending._started.Any() && !select.IsCompleted,"pending manual switch takes precedence over a late recovery");
        pending._desk.Probe.SetResult(qhd);
        await select.WaitAsync(TimeSpan.FromSeconds(2));
        check(pending._started.Single().Rank==1440 && pending._source!.TargetHeight==1440 && pending._strictTier,
            "validated HLS rendition receives the user selection");
        var manual=Playing(master);
        var interrupted=manual.SwitchGradeAsync(QualityMode.Uhd);
        manual.ManualLine(hd);
        manual._desk.Probe.SetResult(uhd);
        await interrupted.WaitAsync(TimeSpan.FromSeconds(2));
        check(manual._started.SequenceEqual([hd]) && manual._playQuality==QualityMode.Hd,"manual route supersedes a pending quality probe");
        var late=Playing(master);
        var tryNew=late.SwitchGradeAsync(QualityMode.Qhd);
        Merge(late,qhd);
        late._desk.Probe.SetException(new InvalidDataException());
        await tryNew.WaitAsync(TimeSpan.FromSeconds(2));
        check(late._started.SequenceEqual([qhd]),"late matching alternate is considered after a failed master check");
        var stale=Playing(master);
        stale._desk.Probe.SetResult(uhd with {DurationSeconds=5250});
        await stale.SwitchGradeAsync(QualityMode.Uhd);
        check(!stale._started.Any() && stale._source==master && stale._notice.Contains("暂时没有"),
            "stale master cannot displace a playing edition");
        foreach (var reason in new[]{"paused","dragging","late","finished","closed"})
        {
            var p=Playing(sd);
            p._paused=reason=="paused";
            p._scrub.HoldsPosition=reason=="dragging";
            p._finished=reason=="finished";
            p._closing=reason=="closed";
            if(reason=="late")p._click-=Stopwatch.Frequency*4;
            Merge(p,hd);
            check(p._started.Count==0,"no unsolicited switch while "+reason);
        }
    }
}
