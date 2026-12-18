using System.Diagnostics;
using System.Runtime.InteropServices;
using Togata.Playback;
using Togata.Streaming;

namespace Togata.App;

public partial class PlayerPane : UserControl
{
    private MovieDesk _desk = null!;
    private MainWindow _owner = null!;
    private Profile P => _desk.Profile;
    private readonly DispatcherTimer _tick = new(DispatcherPriority.Background) { Interval=TimeSpan.FromMilliseconds(160) };
    private readonly HashSet<string> _tried = new(StringComparer.Ordinal);
    private readonly CancellationTokenSource _lifetime = new();
    private CancellationTokenSource? _attempt;
    private Task<MpvPlayer>? _creating;
    private MpvPlayer? _engine;
    private ProgressiveStream? _progressive;
    private HlsStream? _hls;
    private Film? _movie;
    private MovieSource? _source;
    private string _address="", _transport="";
    private int _version;
    private bool _playing, _finished, _failed, _closing, _holdScreen, _paused, _pauseRequested, _loadQueued;
    private long _click, _attemptStart, _lastCommit, _stall, _noticeUntil;
    private double _resume, _clickMs, _loadMs, _speed=1;
    private PlayerState _state = new();
    private static long Now => Environment.TickCount64;
    private bool Busy => _movie!=null && !_finished && !_failed && !_closing;
    public event Action? Return;
    public event Action<string>? SearchAgain;
    public bool MenuOpen => Sheet.IsOpen;

    public PlayerPane() => InitializeComponent();

    internal void Initialize(MovieDesk desk, MainWindow owner)
    {
        _desk=desk;
        _owner=owner;
        InitVolume();
        _tick.Tick+=Tick;
        Sheet.CustomPopupPlacementCallback=PlaceMenu;
        SizeChanged+=(_,_)=>ResizeControls();
        owner.StateChanged+=(_,_)=>UpdateWindowButton();
        owner.LocationChanged+=(_,_)=>Sheet.IsOpen=false;
        owner.Deactivated+=(_,_)=>
        {
            ++_interaction;
            _singleClick.Stop();
            Sheet.IsOpen=false;
        };
        UpdateWindowButton();
    }

    private async Task<MpvPlayer> CreateEngine()
    {
        var handle=await Surface.WhenReady.WaitAsync(_lifetime.Token);
        var player=await Task.Run(()=>new MpvPlayer(handle));
        player.PlaybackStarted+=timing=>Dispatch(timing.Source,()=>Started(timing));
        player.Error+=message=>Dispatch(player.State.Source,()=>
        {
            if (!_playing || message.StartsWith("无法播放影片") || message.StartsWith("不支持自动展开"))
                Fail("视频读取失败");
            else InfoMessage(message);
        });
        player.Ended+=()=>Dispatch(player.State.Source,Ended);
        player.SeekCompleted+=ms=>
        {
            var state=player.State;
            double observed=SeekNow;
            Dispatch(state.Source,()=>SeekRestarted(state,ms,observed));
        };
        App.Log("mpv ready " + player.Version);
        return _engine=player;
    }

    private void Dispatch(string address, Action action)
    {
        int version=Volatile.Read(ref _version);
        Dispatcher.BeginInvoke(DispatcherPriority.Normal,new Action(()=>
        {
            if (Busy && version==_version && address==_address && address.Length!=0) action();
        }));
    }

    private Task<MpvPlayer> Engine() => _creating ??= CreateEngine();

    public async void Prepare()
    {
        if (_closing) return;
        try { await Engine(); }
        catch (Exception e) { App.Log("mpv init " + e.GetBaseException().GetType().Name); }
    }

    public void Open(Film film, MovieSource? selected, bool fromStart,long start,double? startAt=null)
    {
        if (_movie!=null) StopMovie();
        _movie=film;
        ApplyPlayerLook(P.Appearance);
        _tried.Clear();
        _click=start;
        _pauseRequested=false;
        _speed=1;
        _chosenSub=null;
        _subsOff=!P.ShowChineseSubtitles;
        ResetCaptions();
        ResetComments();
        _resume=fromStart ? 0 : startAt ?? P.Find(film)?.Resume ?? 0;
        if (selected?.DurationSeconds>0 && (!Catalog.SameCut(film.DurationSeconds,selected.DurationSeconds) ||
            _resume>=selected.DurationSeconds)) _resume=0;
        TitleLabel.Text=film.Title;
        TitleLabel.ToolTip=film.Year>0 ? $"{film.Title} ({film.Year})" : film.Title;
        RefreshHeart();
        _tick.Start();
        Reveal();
        Standby.Source=null;
        LoadStill(film);
        Start(selected ?? _desk.Sources(film).First(),false);
    }

    private async void LoadStill(Film film)
    {
        if (film.Backdrop.Length==0) return;
        var image=await _desk.Pictures.Get(film.Backdrop,1600);
        if (_movie?.Identity==film.Identity) Standby.Source=image;
    }

    private async void Start(MovieSource route, bool direct,double? knownDuration=null)
    {
        if (_closing || _movie==null) return;
        // A user can choose a line after dragging but before the first frame.
        // Preserve that last intent before releasing the old stream.
        if(_source!=null)
            _resume=_scrub.CarryOver(_resume,SameEdition(route),
                _source.Url==route.Url && _state.Duration>0?_state.Duration:route.DurationSeconds);
        ReleaseRoute();
        var v=_version;
        _attempt=new CancellationTokenSource();
        var token=_attempt.Token;
        _attemptStart=Now;
        _stall=0;
        _tried.Add(route.Url);
        _source=route;
        _playing=_finished=_failed=_paused=_loadQueued=false;
        _loadedSubs.Clear();
        _addingSub=null;
        _state=new();
        _clickMs=_loadMs=0;
        _transport=route.Local ? "本机文件" : "直连";
        ShowStill(_resume>=3 ? "从 "+Display.Time(_resume)+" 继续" : "正在开场",Display.Join(route.Label,route.Quality),false);
        PlayState.Text=_pauseRequested?"就绪后暂停":"正在载入";
        LiveBadge.Content=route.Quality.Length==0?"播放信息":route.Quality;
        LiveBadge.ToolTip="实际画质和起播耗时 (I)";
        string credit=_movie.Origin switch
        {
            Origin.Community=>route.Label.Split('·',2)[0].Trim(),
            Origin.Studio when _movie.Credit.Contains("Blender",StringComparison.OrdinalIgnoreCase)=>"Blender Studio",
            Origin.Personal=>route.Local?"本地视频":"视频链接",
            _=>route.Label.Split('·',2)[0].Trim()
        };
        SourceLabel.Text=Display.Join(_movie.Year>0?_movie.Year.ToString():null,credit);
        SourceLabel.ToolTip=route.Label;
        _captionOn=false;
        IndicateCaption(false);
        UpdateCommentButton();
        UpdateTransport(false,knownDuration>0 || route.DurationSeconds>0 || _movie.DurationSeconds>0);
        RefreshLines();
        SetPlayButton(_pauseRequested);
        ShowPosition(_resume,knownDuration ?? (route.DurationSeconds>0 ? route.DurationSeconds : _movie.DurationSeconds));
        App.Log($"opening choice={_tried.Count} direct={direct} resume={_resume:F1} class={_movie.Origin} hls={route.IsHls} size={route.Width}x{route.Height}");
        try
        {
            var engine=Engine();
            _address=route.Url;
            if (route.Local && !File.Exists(route.Url)) { Fail("文件已移动或删除"); return; }
            if (route.IsHls)
            {
                var pending=_desk.Hls.TryOpen(route.Url);
                if (pending==null)
                {
                    await _desk.Hls.CheckAsync(route.Url,token);
                    if (token.IsCancellationRequested) return;
                    pending=_desk.Hls.TryOpen(route.Url);
                }
                if (pending==null) { Fail("分段视频暂时不可用"); return; }
                _hls=pending;
                _address=pending.Url;
                _transport="HLS";
                pending.Faulted+=()=>TransportError(v);
            }
            else if (!direct && P.Warmup && !route.Local && (_progressive=_desk.Mp4.TryOpenForPlayback(route.Url))!=null)
            {
                _address=_progressive.Url;
                _transport="片头缓存";
                _progressive.Faulted+=()=>TransportError(v);
            }
            var player=await engine;
            if (token.IsCancellationRequested) return;
            player.SetMuted(P.Muted);
            player.SetVolume(P.Volume);
            player.SetSpeed(_speed);
            player.Load(_address,_resume,_pauseRequested);
            _loadQueued=true;
            if (_progressive?.IsFaulted==true || _hls?.IsFaulted==true) TransportError(v);
        }
        catch (Exception e)
        {
            if (token.IsCancellationRequested) return;
            App.Log("open " + e.GetBaseException().GetType().Name);
            if (_creating?.IsFaulted==true)
            {
                _creating=null;
                ShowFailure("无法启动播放器，请确认解压了完整的 Windows 包。");
            }
            else Fail(route.IsHls ? "未能读取这条未加密线路" : "无法打开影片");
        }
    }

    private void TransportError(int version) => Dispatcher.BeginInvoke(new Action(()=>
    {
        if (version==_version && Busy) Fail("连接中断");
    }));

    private void Started(PlaybackStart timing)
    {
        if (_engine==null || _movie==null || _playing) return;
        _clickMs=Stopwatch.GetElapsedTime(_click).TotalMilliseconds;
        _loadMs=timing.RestartMs;
        _playing=true;
        _lastCommit=Now;
        Intermission.Visibility=Visibility.Hidden;
        Surface.Visibility=Visibility.Visible;
        var s=_engine.State;
        App.Log($"playing path={_transport} click={_clickMs:F1} load={_loadMs:F1} parsed={timing.FileLoadedMs:F1} video={s.Width}x{s.Height} hw={s.HardwareDecoder} codec={s.VideoCodec} pos={s.Position:F2} duration={s.Duration:F1} drop={s.DroppedFrames}");
        UpdateTransport(true,s.Duration>0 || Position.IsEnabled);
        CaptureButton.IsEnabled=!_capturing;
        UpdateState(s);
        _engine.SetCaptionDelay(_captionOffset);
        PreparePlaylistCaptions((_hls?.Captions??[]).Select(t=>(t.Id,t.Language,t.Name,t.IsCc,t.Forced,t.IsDefault)));
        StartCaptions();
        StartComments();
        if (_scrub.Pending!=null) SendSeek();
        else if (_resume>=3 && !_scrub.Dragging) InfoMessage("已从 "+Display.Time(_resume)+" 继续");
        Reveal();
    }

    private void Tick(object? sender,EventArgs e)
    {
        if (_movie==null || _closing) return;
        if (Now>=_noticeUntil && Feedback.Visibility==Visibility.Visible) Feedback.Visibility=Visibility.Collapsed;
        CheckChrome();
        if (!Busy || _scrub.AtEnd) return;
        if (!_playing)
        {
            if (Now-_attemptStart>14500) Fail("这条线路连接超时");
            return;
        }
        if (_engine?.State is not { } state || state.Source!=_address) return;
        UpdateState(state);
        if (state.IsBuffering && !state.IsPaused && !_pauseRequested && !_scrub.Dragging)
        {
            if (_stall==0) _stall=Now;
            if (Now-_stall>16000) { Fail("长时间没有新画面"); return; }
        }
        else _stall=0;
        if (Now-_lastCommit>=8000 && !state.IsPaused) Commit();
    }

    private void UpdateState(PlayerState s)
    {
        if (s.Source!=_address) return;
        var old=_state;
        _state=s;
        if (_scrub.Pending is { } missed && _scrub.Reconcile(s.Position,s.IsBuffering,SeekNow))
        {
            _stall=0;
            _resume=s.Position;
            App.Log($"seek reconciled id={missed.Id} releaseMs={SeekNow-missed.ReleasedMs:F1} target={missed.Target:F3} position={s.Position:F3} errorMs={(s.Position-missed.Target)*1000:F1}");
        }
        if (_scrub.Pending is { } request && _scrub.Expire(SeekNow))
        {
            App.Log($"seek timeout id={request.Id} releaseMs={SeekNow-request.ReleasedMs:F1} target={request.Target:F3} position={s.Position:F3} errorMs={(s.Position-request.Target)*1000:F1}");
            _resume=s.Position;
            if (!_scrub.Dragging && Math.Abs(s.Position-request.Target)>0.5)
                InfoMessage("定位超时，已同步当前播放位置");
        }
        if (_scrub.Pending==null && s.Position>0) _resume=s.Position;
        if (s.IsPaused!=_paused)
        {
            _paused=s.IsPaused;
            if (_paused) { Reveal(); Commit(); }
            App.Log($"pause={_paused} position={s.Position:F1} cache={s.CacheSeconds:F2} drop={s.DroppedFrames}");
        }
        HoldScreen(s.IsPlaying);
        string status=_scrub.Pending is { } pending && SeekNow-pending.ReleasedMs>350 ? "定位中" :
            s.IsBuffering ? "缓冲中" : s.IsPaused ? "已暂停" : "";
        if (PlayState.Text!=status) PlayState.Text=status;
        SetPlayButton(s.IsPaused);
        bool selected=s.Tracks.Any(t=>t.Type=="sub" && t.IsSelected);
        if(selected!=_captionOn) IndicateCaption(_captionOn=selected);
        if (s.Width!=old.Width || s.Height!=old.Height || s.HardwareDecoder!=old.HardwareDecoder)
        {
            LiveBadge.Content=Display.Join(Display.Resolution(s.Width,s.Height), Hardware(s) ? "硬解" : "软解");
            LiveBadge.ToolTip=s.Width>0 ? $"{s.Width} × {s.Height}   播放信息 (I)" : "播放信息 (I)";
        }
        if (!_scrub.HoldsPosition) ShowPosition(s.Position,s.Duration);
        if (Sheet.IsOpen && _target==StatsTitle && Now-_statsTime>=500) RefreshStats();
    }

    private static bool Hardware(PlayerState s) => s.HardwareDecoder is not ("" or "no" or "none");
    private bool _captionOn;
    private void Commit(bool finished=false)
    {
        if (_movie==null || !_playing || !P.Remember || _finished || (!finished && _scrub.HoldsPosition)) return;
        var s=_engine?.State;
        if (s==null || s.Source!=_address || !_playing) s=_state;
        double time=finished && s.Duration>0 ? s.Duration : s.Position;
        if (!finished && time<1) return;
        P.Record(_movie,time,s.Duration,finished);
        _lastCommit=Now;
        _desk.Save();
    }

    private void Ended()
    {
        if (!Busy) return;
        if (!_playing) { Fail("影片没有可播放的内容"); return; }
        if (_hls?.IsFaulted==true || _progressive?.IsFaulted==true)
        { Fail("播放连接意外结束"); return; }
        _loadQueued=false;
        HoldScreen(false);
        _scrub.EndReached();
        ResolveEnd();
    }

    private void ResolveEnd()
    {
        if (!Busy || !_scrub.ResolveEnd(Position.Maximum,_pauseRequested,out var target)) return;
        if (target is { } request && _source!=null)
        {
            _resume=request.Target;
            _click=Stopwatch.GetTimestamp();
            App.Log($"seek eof reopen id={request.Id} target={request.Target:F3} paused={_pauseRequested}");
            Start(_source,direct:_progressive==null,knownDuration:Position.Maximum);
            return;
        }
        Commit(true);
        _finished=true;
        _playing=false;
        ReleaseRoute();
        _resume=0;
        Position.Value=Position.Maximum;
        SetClock(_state.Duration,_state.Duration);
        ShowStill("放映结束",_movie!.Title,true);
        App.Log("ended");
    }

    private void Fail(string reason)
    {
        if (!Busy || _source==null) return;
        if (_scrub.Pending is { } request) _resume=request.Target;
        App.Log($"fallback path={_transport} pos={_resume:F1} reason={reason}");
        Commit();
        if (_progressive!=null)
        {
            InfoMessage("缓存连接中断，正在重连原片");
            Start(_source,true);
            return;
        }
        _desk.Finder.Forget(_source.Url);
        var next=CompatibleRoute();
        if (next!=null)
        {
            InfoMessage("已为你换到 "+next.Label);
            Start(next,false);
        }
        else ShowFailure(reason);
    }

    private void ShowFailure(string reason)
    {
        _failed=true;
        _playing=false;
        ReleaseRoute();
        ShowStill("暂时无法播放",reason,true);
    }

    private void ShowStill(string title,string text,bool options)
    {
        Reveal();
        Surface.Visibility=Visibility.Hidden;
        Intermission.Visibility=Visibility.Visible;
        InterTitle.Text=title;
        InterText.Text=text;
        InterOptions.Visibility=options?Visibility.Visible:Visibility.Collapsed;
        Replay.Content=_finished?"再看一遍":"重试";
        SearchAgainBtn.Visibility=_movie?.Origin==Core.Origin.Personal?Visibility.Collapsed:Visibility.Visible;
        if (options)
        {
            SetPlayButton(true);
            PlayState.Text="";
            UpdateTransport(false,false);
            IndicateCaption(false);
            IndicateComments(false,false);
            string primary=_finished?"再看一遍":"重试";
            Toggle.ToolTip=primary+"  ·  空格";
            System.Windows.Automation.AutomationProperties.SetName(Toggle,primary);
            RefreshLines();
        }
    }

    public void MergeAvailable(IReadOnlyList<Film> films)
    {
        if (_movie==null) return;
        var more=films.FirstOrDefault(x=>x.Identity==_movie.Identity);
        if (more==null || more.Sources.All(s=>_movie.Sources.Any(old=>old.Url==s.Url))) return;
        _movie=Catalog.Merge([_movie,more]).Single();
        RefreshLines();
        if (Sheet.IsOpen && _menuAnchor==LineButton) RenderLines();
        var best=CompatibleRoute();
        if (best==null) return;
        if (_failed) Start(best,false);
        else if (_playing && best.Rank>_source?.Rank) InfoMessage("发现更高清的 "+best.Quality+" 版本，可在「线路」切换");
    }

    private MovieSource? CompatibleRoute()
    {
        if (_movie==null) return null;
        return _desk.Sources(_movie).FirstOrDefault(s=>!_tried.Contains(s.Url) && SameEdition(s));
    }

    private bool SameEdition(MovieSource route)
    {
        if (route.Url==_source?.Url) return true;
        int duration=_state.Duration>0 ? (int)Math.Round(_state.Duration)
            : _source?.DurationSeconds>0 ? _source.DurationSeconds : _movie?.DurationSeconds??0;
        return Catalog.SameCut(duration,route.DurationSeconds);
    }

    private void RefreshLines()
    {
        if (_movie==null) return;
        int n=_desk.Sources(_movie).Count;
        ShowRoutes(n);
        OtherSources.Visibility=n>1?Visibility.Visible:Visibility.Collapsed;
        ShowRate(_speed);
    }

    private void ReleaseRoute()
    {
        Interlocked.Increment(ref _version);
        _attempt?.Cancel();
        CancelCaptionRead();
        CancelCommentLoad();
        _shownComments=0;
        _attempt?.Dispose();
        _attempt=null;
        if (_address.Length!=0 && _engine!=null) _engine.Stop();
        _address="";
        _hls?.Dispose();
        _progressive?.Dispose();
        _hls=null;
        _progressive=null;
        HoldScreen(false);
        _scrub.Reset();
        _dismissedAnchor=null;
        if (SeekArea.IsMouseCaptured) SeekArea.ReleaseMouseCapture();
        if (Volume.IsMouseCaptured) Volume.ReleaseMouseCapture();
        HideSeekHint();
        _singleClick.Stop();
        Sheet.IsOpen=false;
    }

    internal void ChangeLook(string look)
    {
        if (_movie==null || P.Appearance==look) return;
        ++_interaction;
        Sheet.IsOpen=false;
        P.Appearance=look;
        ApplyPlayerLook(look);
        IndicateCaption(_playing && _captionOn);
        UpdateCommentButton();
        VolumeIcon();
        RefreshHeart();
        _desk.Save();
        Reveal();
    }

    public void StopMovie()
    {
        if (_movie==null) return;
        Commit();
        App.Log($"exit playing={_playing} finished={_finished} pos={_resume:F2} drop={_state.DroppedFrames}");
        _movie=null;
        ClearComments();
        _playing=false;
        _tick.Stop();
        ReleaseRoute();
        _source=null;
        Standby.Source=null;
        Feedback.Visibility=Visibility.Collapsed;
        Cursor=null;
        _desk.Save();
    }
    public async Task ShutdownAsync()
    {
        if (_closing) return;
        _closing=true;
        StopMovie();
        _lifetime.Cancel();
        try
        {
            if (_creating!=null)
            {
                var player=await _creating;
                await player.DisposeAsync();
            }
        }
        catch (Exception e) { App.Log("shutdown " + e.GetType().Name); }
        _lifetime.Dispose();
    }

    private void ClearNotice()
    {
        _noticeUntil=0;
        Feedback.Visibility=Visibility.Collapsed;
    }

    public void InfoMessage(string text)
    {
        if (_closing) return;
        Feedback.Text=text;
        Feedback.Visibility=Visibility.Visible;
        _noticeUntil=Now+2800;
        Reveal();
    }

    [DllImport("kernel32.dll")]
    private static extern uint SetThreadExecutionState(uint flags);
    private void HoldScreen(bool hold)
    {
        if (_holdScreen==hold || App.BackgroundCheck) return;
        _holdScreen=hold;
        SetThreadExecutionState(hold ? 0x80000003u : 0x80000000u);
    }
}
