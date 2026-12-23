using System.Diagnostics;
using System.Windows.Automation;
using System.Windows.Controls.Primitives;
using Microsoft.Win32;
using Togata.Playback;

namespace Togata.App;

public partial class PlayerPane
{
    private bool _full, _volumeReady;
    private long _lastMove;
    private Point _pointer;
    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern uint GetDoubleClickTime();
    private readonly DispatcherTimer _singleClick=new();
    private int _interaction;
    private string? _target;
    private readonly Dictionary<string,TextBlock> _stats=new();
    private const string StatsTitle="播放信息";
    private long _statsTime;
    private Subtitle? _chosenSub;
    private double _captionOffset;
    private bool _subsOff;
    private readonly Dictionary<string,int> _loadedSubs=new();
    private string? _addingSub;

    public bool Full
    {
        get=>_full;
        set
        {
            _full=value;
            UpdateWindowButton();
            Reveal();
            ExpandMark.Visibility=_full?Visibility.Collapsed:Visibility.Visible;
            ShrinkMark.Visibility=_full?Visibility.Visible:Visibility.Collapsed;
            AutomationProperties.SetName(Expand,_full?"退出全屏":"全屏");
            Expand.ToolTip=_full?"退出全屏 (Esc)":"全屏 (F)";
            App.Log("fullscreen="+_full);
        }
    }

    internal void SetVideoFrame(VideoFrame? frame)
    {
        Surface.SetVideoFrame(frame);
        if (frame==null && Top.Visibility!=Visibility.Visible) Reveal();
    }

    private void CheckChrome()
    {
        if (!_playing || _closing || (!_full && _owner.WindowState!=WindowState.Maximized)) return;
        var point=Mouse.GetPosition(this);
        if (point!=_pointer) { _pointer=point; if (_owner.IsActive) Reveal(); return; }
        // Paused frames can also carry subtitles behind the transport.
        if (_scrub.HoldsPosition || Sheet.IsOpen || _state.IsBuffering || Now-_lastMove<(_paused?4200:2400) ||
            Bottom.IsMouseOver || Top.IsMouseOver || Now<_noticeUntil) return;
        if (Top.Visibility==Visibility.Visible)
        {
            Top.Visibility=Bottom.Visibility=Visibility.Collapsed;
            Cursor=Cursors.None;
        }
    }
    private void Moved(object sender,MouseEventArgs e)
    {
        var point=e.GetPosition(this);
        if (point==_pointer) return;
        _pointer=point;
        Reveal();
    }
    private void Reveal()
    {
        _lastMove=Now;
        if (Top.Visibility!=Visibility.Visible) Top.Visibility=Bottom.Visibility=Visibility.Visible;
        if (Cursor!=null) Cursor=null;
    }

    private void ResizeControls()
    {
        Sheet.IsOpen=false;
        SheetScroll.MaxHeight=Math.Clamp(ActualHeight-208,130,410);
        ArrangePlayer(ActualWidth);
    }

    private void UpdateWindowButton()
    {
        bool max=Full || _owner.WindowState==WindowState.Maximized;
        MaxMark.Visibility=max?Visibility.Collapsed:Visibility.Visible;
        RestoreMark.Visibility=max?Visibility.Visible:Visibility.Collapsed;
        string action=Full?"退出全屏":max?"还原":"最大化";
        Maximize.ToolTip=action;
        AutomationProperties.SetName(Maximize,action);
    }

    internal void DismissPlayerMenu(bool exitFullscreen)
    {
        if (exitFullscreen || !BackRouteMenu()) Sheet.IsOpen=false;
    }

    public void HandleKey(KeyEventArgs e)
    {
        if (e.Key==Key.Escape) { e.Handled=true; _owner.EscapePlayer(e.IsRepeat); return; }
        if (Keyboard.Modifiers.HasFlag(ModifierKeys.Alt)) return;
        if (Keyboard.FocusedElement is TextBox) return;
        if (Keyboard.Modifiers==ModifierKeys.Control && e.Key is Key.D1 or Key.D2)
        {
            if(!e.IsRepeat && !_scrub.Dragging && !Volume.IsMouseCaptured) ChangeLook(AppearanceCatalog.KeyAt((int)e.Key-(int)Key.D1));
            e.Handled=true;
            return;
        }
        if (Sheet.IsOpen && e.Key is Key.Up or Key.Down)
        {
            FocusMenuOption();
            e.Handled=true;
            return;
        }
        if (e.IsRepeat && e.Key is Key.F or Key.M or Key.S or Key.I or Key.C or Key.F11 or Key.Space or Key.K) { e.Handled=true; return; }
        switch (e.Key)
        {
            case Key.Space: case Key.K: PauseOrResume(); break;
            case Key.Left: case Key.J: Skip(-10); break;
            case Key.Right: case Key.L: Skip(10); break;
            case Key.Up: ChangeVolume(5); break;
            case Key.Down: ChangeVolume(-5); break;
            case Key.F: case Key.F11: _owner.Fullscreen(!Full); break;
            case Key.M: FlipMute(); break;
            case Key.I: StatsClick(LiveBadge,e); break;
            case Key.C when _playing: SubClick(SubButton,e); break;
            case Key.S: SaveFrame(this,e); break;
            case Key.Home when Busy: SeekTo(0); break;
            case Key.OemComma: AdjustSpeed(-0.25); break;
            case Key.OemPeriod: AdjustSpeed(0.25); break;
            default: return;
        }
        e.Handled=true;
        Reveal();
    }

    private void DragTop(object sender,MouseButtonEventArgs e)
    {
        if (e.ChangedButton!=MouseButton.Left) return;
        if (e.ClickCount>=2) _owner.ToggleMaximize();
        else if (!Full && e.LeftButton==MouseButtonState.Pressed) _owner.DragMove();
    }
    private void BackClick(object sender,RoutedEventArgs e) => Return?.Invoke();
    private void CloseClick(object sender,RoutedEventArgs e) => _owner.Close();
    private void MinClick(object sender,RoutedEventArgs e) => _owner.WindowState=WindowState.Minimized;
    private void MaxClick(object sender,RoutedEventArgs e) => _owner.ToggleMaximize();
    private void ExpandClick(object sender,RoutedEventArgs e) => _owner.Fullscreen(!Full);
    private void FindClick(object sender,RoutedEventArgs e)
    {
        if (_movie!=null) SearchAgain?.Invoke(_movie.Title);
    }
    private Film? _watchFilm;
    private void WatchClick(object sender,RoutedEventArgs e)
    {
        if (_watchFilm==null) return;
        bool added=P.Toggle(_watchFilm);
        _desk.Save();
        ShowWatchState(added);
        InfoMessage(added?"已加入想看":"已移出想看");
    }
    private void SurfaceClick(object sender,MouseButtonEventArgs e)
    {
        if (!_playing) return;
        ++_interaction;
        if (e.ClickCount==2)
        {
            _singleClick.Stop();
            _owner.Fullscreen(!Full);
        }
        else if (e.ClickCount==1)
        {
            _singleClick.Stop();
            _singleClick.Interval=TimeSpan.FromMilliseconds(GetDoubleClickTime());
            _singleClick.Start();
        }
        e.Handled=true;
    }
    private void PauseOrResume()
    {
        _singleClick.Stop();
        if (_failed || _finished) { ReplayClick(this,new RoutedEventArgs()); return; }
        if (!Busy) return;
        _pauseRequested=!_pauseRequested;
        if (_loadQueued)
        {
            if (_pauseRequested) { PauseSpeech(); _engine?.Pause(); } else _engine?.Play();
        }
        if (!_playing || _scrub.AtEnd)
        {
            PlayState.Text=_pauseRequested?"就绪后暂停":"正在载入";
            SetPlayButton(_pauseRequested);
        }
        Reveal();
    }
    private void PauseClick(object sender,RoutedEventArgs e) => PauseOrResume();
    private void ReplayClick(object sender,RoutedEventArgs e)
    {
        if (_movie==null) return;
        var route=_source ?? _desk.Sources(_movie).FirstOrDefault();
        if (route==null) return;
        _pauseRequested=false;
        _click=Stopwatch.GetTimestamp();
        _tried.Clear();
        ClearNotice();
        Start(route,false);
    }
    private readonly PlayerScrub _scrub=new();
    private static double SeekNow => App.Lifetime.Elapsed.TotalMilliseconds;

    private void Skip(double delta)
    {
        if (!Busy || _scrub.Dragging) return;
        if (!Position.IsEnabled)
        {
            if (_playing) { ResetSpeechPosition(); _engine!.SeekRelative(delta); }
            return;
        }
        SeekTo((_scrub.Pending?.Target ?? Position.Value)+delta);
    }
    private void BackTen(object sender,RoutedEventArgs e) => Skip(-10);
    private void ForwardTen(object sender,RoutedEventArgs e) => Skip(10);

    private void SeekTo(double target)
    {
        ++_interaction;
        if (!Position.IsEnabled)
        {
            if (_playing) { ResetSpeechPosition(); _engine!.Seek(target,true); }
            return;
        }
        if (_scrub.Queue(target,Position.Maximum,SeekNow)) SendSeek();
    }

    private double TargetAt(MouseEventArgs e) =>
        PlayerScrub.At(e.GetPosition(SeekArea).X,SeekArea.ActualWidth,Position.Maximum);

    private void BeginSeek(object sender,MouseButtonEventArgs e)
    {
        if (!Busy || !Position.IsEnabled || !SeekArea.CaptureMouse()) return;
        e.Handled=true;
        ++_interaction;
        _singleClick.Stop();
        ResetSpeechPosition();
        _scrub.Begin();
        ShowSeekHint(e,TargetAt(e));
        ShowPosition(TargetAt(e),Position.Maximum);
        Reveal();
    }

    private void SeekHover(object sender,MouseEventArgs e)
    {
        if (!Busy || !Position.IsEnabled) return;
        double target=TargetAt(e);
        if (_scrub.Dragging) ShowPosition(target,Position.Maximum);
        ShowSeekHint(e,target);
    }
    private void ShowSeekHint(MouseEventArgs e,double target)
    {
        double width=SeekArea.ActualWidth;
        double x=Math.Clamp(e.GetPosition(SeekArea).X,0,width);
        string text=Display.Time(target);
        if (SeekTime.Text!=text) SeekTime.Text=text;
        var margin=text.Length<=5?62:88;
        Canvas.SetLeft(SeekReadout,Math.Round(Math.Clamp(x+margin+18<width?x+13:x-margin-13,0,Math.Max(0,width-margin))));
        SeekReadout.Visibility=Visibility.Visible;
    }
    private void HideSeekHint()=>SeekReadout.Visibility=Visibility.Collapsed;
    private void SeekLeave(object sender,MouseEventArgs e)
    {
        if (!_scrub.Dragging) HideSeekHint();
    }
    private void FinishSeek(object sender,MouseButtonEventArgs e)
    {
        if (!_scrub.Dragging) return;
        e.Handled=true;
        // End the drag before releasing capture: LostMouseCapture is synchronous.
        bool queued=_scrub.Release(TargetAt(e),Position.Maximum,SeekNow);
        SeekArea.ReleaseMouseCapture();
        HideSeekHint();
        if (queued || _scrub.AtEnd) SendSeek();
    }

    private void LostSeek(object sender,MouseEventArgs e)
    {
        HideSeekHint();
        if (!_scrub.Dragging || SeekArea.IsMouseCaptured) return;
        if (e.LeftButton==MouseButtonState.Released && _scrub.Release(TargetAt(e),Position.Maximum,SeekNow))
        {
            SendSeek();
            return;
        }
        _scrub.CancelDrag();
        if (_scrub.Pending!=null || _scrub.AtEnd) SendSeek();
        else ShowPosition(_playing?_engine!.State.Position:_resume,Position.Maximum);
    }

    private void SendSeek()
    {
        if (!Busy || _scrub.Dragging) return;
        if (_scrub.AtEnd) { ResolveEnd(); return; }
        if (_scrub.Pending is not { } pending) return;
        _replaying=null;
        double duration=_state.Duration>0?_state.Duration:Position.Maximum;
        if (_playing && _scrub.Take(duration,SeekNow) is { } request)
        {
            _stall=0;
            ResetSpeechPosition();
            _engine!.Seek(request.Target,exact:true);
            _resume=request.Target;
            pending=request;
        }
        ShowPosition(pending.Target,duration);
        Reveal();
    }

    private void SeekRestarted(PlayerState state,double engineMs,double observedMs)
    {
        if (_scrub.Pending is not { } request)
        {
            App.Log($"seek restart={engineMs:F1} position={state.Position:F1} dropped={state.DroppedFrames}");
            return;
        }
        if (!_scrub.Complete(state.Position,engineMs,observedMs)) return;
        _stall=0;
        _resume=state.Position;
        if (!_scrub.Dragging) ShowPosition(state.Position,state.Duration>0?state.Duration:Position.Maximum);
        App.Log($"seek restart={engineMs:F1} id={request.Id} releaseMs={observedMs-request.ReleasedMs:F1} target={request.Target:F3} position={state.Position:F3} errorMs={(state.Position-request.Target)*1000:F1} dropped={state.DroppedFrames}");
    }

    private void ShowPosition(double time,double duration)
    {
        if (Position.IsEnabled!=(duration>0))
        {
            UpdateTransport(_playing,duration>0);
            CaptureButton.IsEnabled=_playing && !_capturing;
        }
        // Keep buffer position tied to the decoder even while the user
        // previews a different timestamp.
        RenderPosition(time,duration,_state.Position+Math.Max(0,_state.CacheSeconds));
    }

    private void InitVolume()
    {
        _singleClick.Tick+=(_,_)=>{_singleClick.Stop(); PauseOrResume();};
        Volume.Value=P.Volume;
        _volumeReady=true;
        Volume.LevelPicked+=()=>{if(P.Muted && P.Volume>0) FlipMute();};
        VolumeIcon();
    }
    private void VolumeIcon()=>IndicateVolume(P.Muted,P.Volume);
    private void FlipMute()
    {
        if (P.Volume<1) Volume.Value=35;
        else
        {
            P.Muted=!P.Muted;
            if(P.Muted) PauseSpeech();
            _engine?.SetMuted(P.Muted);
        }
        VolumeIcon();
        Reveal();
    }
    private void MuteClick(object sender,RoutedEventArgs e) => FlipMute();
    private void VolumeChanged(object sender,RoutedPropertyChangedEventArgs<double> e)
    {
        if (!_volumeReady) return;
        P.Volume=e.NewValue;
        P.Muted=e.NewValue==0;
        if(P.Muted) PauseSpeech();
        _engine?.SetVolume(P.Volume);
        _engine?.SetMuted(P.Muted);
        VolumeIcon();
    }
    private void ChangeVolume(double amount)
    {
        Volume.Value=Math.Clamp(Volume.Value+amount,0,100);
        if(P.Muted && P.Volume>0) FlipMute();
        InfoMessage($"音量  {Volume.Value:0}%");
    }
    private void VolumeWheel(object sender,MouseWheelEventArgs e)
    {
        if (Sheet.IsOpen || !_playing || _scrub.Dragging) return;
        ChangeVolume(Math.Sign(e.Delta)*5);
        e.Handled=true;
    }
    private void AdjustSpeed(double delta)
    {
        if(Sheet.IsOpen && _stepRate!=null)_stepRate(delta);
        else Speed(Math.Clamp(_speed+delta,0.5,3));
    }
    private void Speed(double value)
    {
        _speed=value;
        _engine?.SetSpeed(value);
        ShowRate(value);
        Reveal();
    }
    private async void SaveFrame(object sender,RoutedEventArgs e)
    {
        if (!_playing || _movie==null || _engine==null || _capturing) return;
        _capturing=true;
        CaptureButton.IsEnabled=false;
        int version=_version;
        try
        {
            var state=_engine.State;
            var mark=FrameMark.Create(_movie,state.Position,state.Duration,DateTimeOffset.Now);
            string folder=Path.Combine(App.DataPath,"screenshots");
            Directory.CreateDirectory(folder);
            _engine.Screenshot(mark.PathIn(folder));
            for(int i=0;i<48;i++)
            {
                await Task.Delay(125);
                if(_closing) return;
                if(await Task.Run(()=>mark.Ready(folder)))
                {
                    bool saved=P.Mark(mark);
                    if (saved) _desk.Save();
                    if(version==_version) InfoMessage(saved?"已保存到「历史 · 我的留影」  "+Display.Time(mark.Position):"已保存图片到  "+folder);
                    App.Log("frame saved");
                    return;
                }
            }
            if (version==_version) InfoMessage("截图尚未完成，请稍后查看图片文件夹。");
        }
        catch(Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
        { InfoMessage("无法保存截图，请检查数据文件夹权限。"); }
        finally { _capturing=false; CaptureButton.IsEnabled=_playing; }
    }
    private bool _capturing;

    private Button? _dismissedAnchor;
    private long _dismissedAt;
    private void CloseMenu(object sender,RoutedEventArgs e) => Sheet.IsOpen=false;
    private void FocusMenuOption()
    {
        var rows=SheetList.Children.OfType<FrameworkElement>().SelectMany(child=>child switch
        {
            Button button=>new[]{button}.AsEnumerable(),
            StackPanel panel=>panel.Children.OfType<Button>(),
            _=>Enumerable.Empty<Button>()
        });
        (_rateFocus??rows.FirstOrDefault(b=>b.Tag as string=="active")??rows.FirstOrDefault()??MenuClose).Focus();
    }
    private void MenuKey(object sender,KeyEventArgs e)
    {
        if(e.Key==Key.Escape) { e.Handled=true; _owner.EscapePlayer(e.IsRepeat); return; }
        if(_stepRate!=null && e.Key is Key.OemComma or Key.OemPeriod)
        {
            _stepRate(e.Key==Key.OemComma?-.25:.25);
            e.Handled=true;
            return;
        }
        if(e.OriginalSource is TextBox || e.Key is not (Key.Up or Key.Down or Key.Left or Key.Right)) return;
        var direction=e.Key switch
        {
            Key.Down=>FocusNavigationDirection.Down, Key.Up=>FocusNavigationDirection.Up,
            Key.Left=>FocusNavigationDirection.Left, _=>FocusNavigationDirection.Right
        };
        if(Keyboard.FocusedElement is UIElement selected)
            selected.MoveFocus(new TraversalRequest(direction));
        e.Handled=true;
    }

    private void UnmarkMenu()
    {
        if(_menuAnchor is not { } button) return;
        _menuAnchor=null;
        if(_stepRate!=null)SizeMenu(false);
        _stepRate=null;
        _rateFocus=null;
        button.Tag=null;
        if(button==SubButton) IndicateCaption(_playing && _captionOn);
        if(button==SpeedButton) ShowRate(_speed);
        RouteArrow.RenderTransform=Transform.Identity;
    }

    private bool Menu(string title,Button anchor)
    {
        ++_interaction;
        _singleClick.Stop();
        if (Sheet.IsOpen && _target==title) { Sheet.IsOpen=false; return false; }
        // Popup.StaysOpen=false dismisses the menu on pointer down. The click
        // arrives later on the same button and would otherwise reopen it.
        if (_dismissedAnchor==anchor && Now-_dismissedAt<500)
        {
            _dismissedAnchor=null;
            return false;
        }
        _dismissedAnchor=null;
        Sheet.IsOpen=false;
        UnmarkMenu();
        _target=title;
        _stats.Clear();
        SheetHeading.Text=title;
        SubtitleTracksButton.Visibility=anchor==SubButton?Visibility.Visible:Visibility.Collapsed;
        SheetList.Children.Clear();
        SheetScroll.ScrollToTop();
        bool hidden=Bottom.Visibility!=Visibility.Visible;
        Reveal();
        if (hidden) UpdateLayout();
        _menuAnchor=anchor;
        anchor.Tag="menu";
        if(anchor==LineButton) RouteArrow.RenderTransform=new RotateTransform(180);
        Sheet.PlacementTarget=anchor;
        bool keyboard=anchor.IsKeyboardFocused && KeyboardNavigation.GetIsTabStop(anchor) &&
                      InputManager.Current.MostRecentInputDevice is KeyboardDevice;
        Sheet.IsOpen=true;
        if(keyboard && !App.BackgroundCheck)
            Dispatcher.BeginInvoke(DispatcherPriority.Input,new Action(()=>
            {
                if(!Sheet.IsOpen || _menuAnchor!=anchor || !_owner.IsActive) return;
                FocusMenuOption();
            }));
        return true;
    }
    private void SheetClosed(object? sender,EventArgs e)
    {
        if (Sheet.IsOpen) return;
        ClearRouteMenuHistory();
        _btLookup?.Cancel();
        if(_menuAnchor is {} anchor && Mouse.LeftButton==MouseButtonState.Pressed &&
            new Rect(anchor.RenderSize).Contains(Mouse.GetPosition(anchor)))
        {
            _dismissedAnchor=anchor;
            _dismissedAt=Now;
        }
        _stats.Clear();
        _target=null;
        UnmarkMenu();
        Reveal();
        if (_movie!=null && !_closing && !App.BackgroundCheck && _owner.IsActive) Focus();
    }
    private void Caption(string text,Panel? parent=null)
    {
        (parent??SheetList).Children.Add(new TextBlock {Text=text,Margin=new Thickness(9,5,8,7),FontSize=12,
            TextWrapping=TextWrapping.Wrap,Foreground=(Brush)FindResource("Subtle")});
    }
    private void ShowQuick(object sender,MouseButtonEventArgs e)
    {
        if(!_playing || !Menu("放映",SpeedButton)) return;
        Option(_state.IsPaused?"继续播放":"暂停",PauseOrResume);
        Option("切换线路",()=>SourcesClick(LineButton,e));
        Option("载入字幕",PickSubtitle);
        Option("保存当前画面    S",()=>SaveFrame(this,e));
        Option("播放信息    I",()=>StatsClick(LiveBadge,e));
        Option(Full?"退出全屏    F":"全屏    F",()=>_owner.Fullscreen(!Full));
    }
    private void SourcesClick(object sender,RoutedEventArgs e)
    {
        if (_movie==null || !Menu("画质与线路",LineButton)) return;
        RenderLines();
    }
    private void RenderLines()
    {
        if (_movie==null || _confirmingBt) return;
        SheetList.Children.Clear();
        if(_source?.TorrentInput!=null){RenderBtLines();return;}
        _showingBt=false;
        SheetHeading.Text="画质与线路";
        SheetScroll.ScrollToTop();
        var routes=_desk.Sources(_movie,_playQuality);
        var current=_playing && _source is {KnownSize:true} && !_playQuality.Matches(_source)
            ? ForSource(_source) : _playQuality;
        GradeMenu(routes.Where(SameEdition),current,SwitchGrade);
        if(_source!=null && _movie.Origin!=Origin.Personal)AddBtChoice(_movie,_source);
        foreach(var s in routes)
        {
            bool active=s.Url==_source?.Url;
            string size=s.KnownSize ? $"{s.Width} × {s.Height}" : "待核实";
            string metric=s.StartupMs>0 ? Display.Elapsed(s.StartupMs) : "";
            string cut=SameEdition(s)?"":"从头播放 · "+Display.Runtime(s.DurationSeconds);
            Option(Display.Join(s.KnownSize?s.Quality:"",s.Label.Length==0?"视频源":s.Label),()=>ManualLine(s),
                active,Display.Join(size,s.Format,s.RateLabel,s.TimelineLabel,cut,metric));
        }
        if (_movie.Sources.Any(s=>s.StartupMs>0)) Caption("时间为探测耗时。切换到片长差异较大的版本会从头播放。");
    }
    private void SpeedClick(object sender,RoutedEventArgs e)
    {
        if (!Menu("播放速度",SpeedButton)) return;
        RateMenu(_speed,Speed);
    }
    private static string TrackTitle(MediaTrack t) => Display.Join($"#{t.Id}",t.Language,t.Title.Length>0 ? t.Title : t.IsExternal ? "外挂字幕" : "");
    private void TracksClick(object sender,RoutedEventArgs e)
    {
        if (!Menu("音轨",AudioButton)) return;
        foreach(var track in _state.Tracks.Where(t=>t.Type=="audio"))
            Option(Display.Join(TrackTitle(track),track.IsSelected?_state.AudioCodec:null),()=>
            {
                if(track.Id!=SelectedAudio)ResetSpeechPosition(seeking:false);
                _engine?.SelectAudio(track.Id);
            },track.IsSelected);
        if (SheetList.Children.Count==0) Caption("当前未找到音轨");
    }
    private void SubClick(object sender,RoutedEventArgs e)
    {
        if (_movie==null || !Menu("字幕",SubButton)) return;
        SubtitleOptions();
    }

    private void SubtitleTracksClick(object sender,RoutedEventArgs e)
    {
        if(_menuAnchor!=SubButton)return;
        if(SheetHeading.Text!="字幕"){SubtitleOptions();return;}
        SheetHeading.Text="文件与时间";
        SubtitleTracksButton.Content="返回";
        AutomationProperties.SetName(SubtitleTracksButton,"返回字幕菜单");
        SheetList.Children.Clear();
        SheetScroll.ScrollToTop();
        Option("打开字幕文件…",PickSubtitle);
        if (_state.Tracks.Any(t=>t.Type=="sub") || AvailableCaptions().Any() || _bufferedSpeech!=null) CaptionTiming();
        else
            Caption("未找到独立字幕轨。压在画面里的文字无法关闭。");
    }
    private Button MiniButton(string title,string hint,Action action)
    {
        var button=new Button {Style=(Style)FindResource("Tool"),Content=title,Height=34,MinWidth=42,ToolTip=hint};
        AutomationProperties.SetName(button,hint);
        button.Click+=(_,_)=>action();
        return button;
    }
    private void CaptionTiming()
    {
        const string label="字幕";
        var header=new TextBlock{Margin=new(9,12,6,4),Foreground=(Brush)FindResource("Subtle"),FontSize=12};
        void CaptionTime()=>header.Text=label+"时间    "+(Math.Abs(_captionOffset)<.01?"同步":(_captionOffset>0?"延后 ":"提前 ")+Math.Abs(_captionOffset).ToString("0.0")+" 秒");
        CaptionTime(); SheetList.Children.Add(header);
        var row=new UniformGrid{Columns=5,Margin=new(3,0,2,4),MinWidth=300};
        foreach(double delta in new[]{-5,-.5,0,.5,5})
            row.Children.Add(MiniButton(delta==0?"归零":delta.ToString("+0.#;-0.#")+" s",
                delta==0?label+"时间归零":label+(delta>0?"延后":"提前")+Math.Abs(delta)+" 秒",()=>
            {
                var value=delta==0?0:Math.Clamp(_captionOffset+delta,-600,600);
                _captionOffset=value;
                _engine?.SetCaptionDelay(value);
                CaptionTime();
            }));
        SheetList.Children.Add(row);
    }

    private void PickSubtitle()
    {
        if (!_playing) { InfoMessage("影片开播后可添加字幕"); return; }
        var dialog=new OpenFileDialog {Title="选择字幕",Filter="字幕|*.srt;*.vtt;*.ass;*.ssa"};
        if (dialog.ShowDialog(_owner)==true) AddSubtitle(dialog.FileName);
    }
    public void AddSubtitle(string path)
    {
        if (!_playing) { InfoMessage("影片开播后可添加字幕"); return; }
        if (Path.GetExtension(path).ToLowerInvariant() is not (".srt" or ".ass" or ".ssa" or ".vtt"))
        { InfoMessage("请使用 SRT、VTT、ASS 或 SSA 字幕。"); return; }
        ChooseCaptionFile(new Subtitle(Path.GetFileName(path),path));
    }
    private async void UseSubtitle(Subtitle sub)
    {
        if (!_playing || _engine==null || _attempt==null || _addingSub==sub.Url) return;
        _subsOff=false;
        _chosenSub=sub;
        string path=sub.Url;
        int v=_version;
        var token=_attempt.Token;
        var hls=_playlistTracks.FirstOrDefault(x=>x.File==sub);
        using var reading=CancellationTokenSource.CreateLinkedTokenSource(token);
        int request=++_readingId;
        _captionReading=reading;
        _addingSub=sub.Url;
        bool fallback=false;
        try
        {
            byte[]? text=null;
            if(hls!=null)
            {
                var lease=_hls??throw new InvalidDataException();
                text=await lease.ReadCaptionAsync(hls.Id,reading.Token);
            }
            else if (Links.IsPublicWeb(path))
            {
                var uri=new Uri(path);
                var ext=Path.GetExtension(uri.AbsolutePath).ToLowerInvariant();
                if (uri.Host=="commons.wikimedia.org" && CaptionChoice.Trusted(_movie,sub,_desk.Films))ext=".vtt";
                if (ext is not (".vtt" or ".srt")) throw new InvalidDataException();
                var folder=Path.Combine(App.DataPath,"subtitles");
                Directory.CreateDirectory(folder);
                path=Path.Combine(folder,Links.Hash(sub.Url+"\n"+sub.Encoding)+ext);
                if (!File.Exists(path))
                {
                    reading.CancelAfter(9000);
                    using var response=await Network.OpenAsync(_desk.Http,uri,reading.Token);
                    var bytes=await Network.ReadLimitedAsync(response.Content,2*1024*1024,reading.Token);
                    if (sub.Encoding=="windows-1252" && _movie?.Id=="archive:valkaama" && CaptionChoice.Trusted(_movie,sub,_desk.Films))
                    {
                        var cp=System.Text.CodePagesEncodingProvider.Instance.GetEncoding(1252)??throw new InvalidDataException();
                        bytes=System.Text.Encoding.Convert(cp,System.Text.Encoding.UTF8,bytes);
                    }
                    if (bytes.Length==0 || bytes.Length>2*1024*1024 || bytes.Contains((byte)0) || !System.Text.Encoding.UTF8.GetString(bytes).Contains("-->"))
                        throw new InvalidDataException();
                    string temp=path+"."+Guid.NewGuid().ToString("N");
                    try
                    {
                        await File.WriteAllBytesAsync(temp,bytes,reading.Token);
                        File.Move(temp,path,true);
                    }
                    finally { if (File.Exists(temp)) File.Delete(temp); }
                }
            }
            if (text==null && !await Task.Run(()=>File.Exists(path),reading.Token)) throw new FileNotFoundException();
            if (token.IsCancellationRequested || _subsOff || _chosenSub!=sub || _captionReading!=reading) return;
            _captionReading=null;
            var old=_engine.State.Tracks.Where(t=>t.Type=="sub").Select(t=>t.Id).ToHashSet();
            if (text!=null) _engine.AddWebVtt(text);
            else _engine.AddSubtitle(path);
            for(int i=0;i<24;i++)
            {
                await Task.Delay(80,token);
                if (token.IsCancellationRequested || v!=_version || !_playing) return;
                var track=_engine.State.Tracks.FirstOrDefault(t=>t.Type=="sub" && t.IsExternal && !old.Contains(t.Id));
                if (track==null) continue;
                CaptionLoaded(sub,track.Id,path,text,v,token);
                App.Log($"subtitle loaded external={track.Id} hls={hls!=null}");
                return;
            }
            throw new InvalidDataException();
        }
        catch (Exception e)
        {
            if (request==_readingId && !token.IsCancellationRequested && _chosenSub==sub && !_subsOff && _manualTrack==null)
            {
                App.Log("sub "+e.GetType().Name);
                fallback=_manualCaption==null && (hls!=null ? _badCaptions.Add(hls.Id) :
                    _badCatalogCaptions.Count<3 && CaptionChoice.Trusted(_movie,sub,_desk.Films) && _badCatalogCaptions.Add(sub.Url));
                if (!fallback) InfoMessage("字幕读取失败，影片将继续播放。");
            }
        }
        finally
        {
            if(_captionReading==reading) _captionReading=null;
            if (v==_version && request==_readingId && _addingSub==sub.Url) _addingSub=null;
            if (fallback && v==_version && !token.IsCancellationRequested) StartCaptions();
        }
    }

    private void StatsClick(object sender,RoutedEventArgs e)
    {
        if (!Menu(StatsTitle,LiveBadge)) return;
        RefreshStats();
    }

    private void RefreshStats()
    {
        _statsTime=Now;
        if (!_playing)
        {
            Caption(_finished?"放映结束":_failed?"暂无播放数据":"等待第一帧");
            return;
        }
        bool first=_stats.Count==0;
        if (first) SheetList.Children.Clear();
        var s=_state;
        string frame=s.Fps>0?$"{s.Fps:0.##} fps":"";
        string decoder=Hardware(s)?s.HardwareDecoder.ToUpperInvariant():"软件解码";
        Stat("画面",Display.Join($"{s.Width} × {s.Height}",frame));
        Stat("解码",Display.Join(s.VideoCodec.ToUpperInvariant(),decoder));
        Stat("色彩",Display.Join(s.PixelFormat,s.ColorPrimaries,s.ColorTransfer));
        Stat("声音",s.AudioCodec.ToUpperInvariant());
        Stat("缓冲",$"{s.CacheSeconds:0.0} 秒");
        ShowBtStats(s);
        Stat("丢帧",s.DroppedFrames.ToString());
        Stat("线路",Display.Join(_transport,_source?.Label));
        Stat("起播",Display.Elapsed(_clickMs));
        Stat("内核",Display.Elapsed(_loadMs));
        if (first) Caption("起播耗时从点击播放算到内核报告播放开始，屏幕出画可能稍晚。");
    }

    private void Stat(string name,string text)
    {
        if (!_stats.TryGetValue(name,out var value))
        {
            var row=new DockPanel {Width=314,Margin=new Thickness(11,4,11,4)};
            row.Children.Add(new TextBlock {Text=name,Width=58,Foreground=(Brush)FindResource("Subtle"),
                VerticalAlignment=VerticalAlignment.Top});
            value=new TextBlock {TextWrapping=TextWrapping.Wrap};
            row.Children.Add(value);
            _stats.Add(name,value);
            SheetList.Children.Add(row);
        }
        value.Text=text.Length==0?"—":text;
    }
}
