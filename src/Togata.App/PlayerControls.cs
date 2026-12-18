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
    private readonly DispatcherTimer _singleClick=new() { Interval=TimeSpan.FromMilliseconds(230) };
    private string? _target;
    private readonly Dictionary<string,TextBlock> _stats=new();
    private const string StatsTitle="播放信息";
    private long _statsTime;
    private Subtitle? _chosenSub;
    private bool _subsOff;
    private readonly Dictionary<string,int> _loadedSubs=new();
    private string? _addingSub;

    public bool Full
    {
        get=>_full;
        set
        {
            _full=value;
            Reveal();
            ExpandMark.Visibility=_full?Visibility.Collapsed:Visibility.Visible;
            ShrinkMark.Visibility=_full?Visibility.Visible:Visibility.Collapsed;
            AutomationProperties.SetName(Expand,_full?"退出全屏":"全屏");
            Expand.ToolTip=_full?"退出全屏 (Esc)":"全屏 (F)";
            App.Log("fullscreen="+_full);
        }
    }

    private void CheckChrome()
    {
        if (!_full || !_playing || _closing) return;
        var point=Mouse.GetPosition(this);
        if (point!=_pointer) { _pointer=point; if (_owner.IsActive) Reveal(); return; }
        if (_paused || _scrub.HoldsPosition || Sheet.IsOpen || _state.IsBuffering || Now-_lastMove<2400 ||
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
        Volume.Width=ActualWidth<1020 ? 65 : 92;
    }

    private void UpdateWindowButton()
    {
        bool max=_owner.WindowState==WindowState.Maximized;
        MaxMark.Visibility=max?Visibility.Collapsed:Visibility.Visible;
        RestoreMark.Visibility=max?Visibility.Visible:Visibility.Collapsed;
        string action=max?"还原":"最大化";
        Maximize.ToolTip=action;
        AutomationProperties.SetName(Maximize,action);
    }

    private void SetPlayButton(bool showPlay)
    {
        if (showPlay==(PlayMark.Visibility==Visibility.Visible)) return;
        PlayMark.Visibility=showPlay?Visibility.Visible:Visibility.Collapsed;
        PauseMark.Visibility=showPlay?Visibility.Collapsed:Visibility.Visible;
        Toggle.ToolTip=showPlay?"播放 (空格)":"暂停 (空格)";
    }

    public void HandleKey(KeyEventArgs e)
    {
        if (Keyboard.Modifiers.HasFlag(ModifierKeys.Alt)) return;
        if (Sheet.IsOpen && e.Key==Key.Escape) { Sheet.IsOpen=false; e.Handled=true; return; }
        if (Keyboard.FocusedElement is TextBox) return;
        if (e.IsRepeat && e.Key is Key.F or Key.M or Key.S or Key.I or Key.D or Key.Space or Key.K) { e.Handled=true; return; }
        switch (e.Key)
        {
            case Key.Space: case Key.K: PauseOrResume(); break;
            case Key.Left: case Key.J: Skip(-10); break;
            case Key.Right: case Key.L: Skip(10); break;
            case Key.Up: ChangeVolume(5); break;
            case Key.Down: ChangeVolume(-5); break;
            case Key.F: case Key.F11: _owner.Fullscreen(!Full); break;
            case Key.M: FlipMute(); break;
            case Key.D: ToggleComments(); break;
            case Key.I: StatsClick(StatsButton,e); break;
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
    private void RefreshHeart()
    {
        if (_movie==null) return;
        bool saved=P.IsSaved(_movie);
        HeartMark.Fill=saved ? (Brush)FindResource("Accent") : null;
        Heart.Foreground=(Brush)FindResource(saved?"Accent":"Bright");
        string action=saved?"移出想看":"想看";
        Heart.ToolTip=action;
        AutomationProperties.SetName(Heart,action);
    }
    private void HeartClick(object sender,RoutedEventArgs e)
    {
        if (_movie==null) return;
        bool added=P.Toggle(_movie);
        _desk.Save();
        RefreshHeart();
        InfoMessage(added?"已加入想看":"已移出想看");
    }
    private void SurfaceClick(object sender,MouseButtonEventArgs e)
    {
        if (!_playing) return;
        if (e.ClickCount==2)
        {
            _singleClick.Stop();
            _owner.Fullscreen(!Full);
        }
        else if (e.ClickCount==1) _singleClick.Start();
        e.Handled=true;
    }
    private void PauseOrResume()
    {
        if (_failed || _finished) { ReplayClick(this,new RoutedEventArgs()); return; }
        if (!Busy) return;
        _pauseRequested=!_pauseRequested;
        if (_loadQueued)
        {
            if (_pauseRequested) _engine?.Pause(); else _engine?.Play();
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
        var route=_finished ? _source : _desk.Sources(_movie).FirstOrDefault();
        if (route==null) return;
        _pauseRequested=false;
        _click=Stopwatch.GetTimestamp();
        _tried.Clear();
        Start(route,false);
    }
    private readonly PlayerScrub _scrub=new();
    private static double SeekNow => App.Lifetime.Elapsed.TotalMilliseconds;

    private void Skip(double delta)
    {
        if (!Busy || _scrub.Dragging) return;
        if (!Position.IsEnabled)
        {
            if (_playing) _engine!.SeekRelative(delta);
            return;
        }
        SeekTo((_scrub.Pending?.Target ?? Position.Value)+delta);
    }
    private void BackTen(object sender,RoutedEventArgs e) => Skip(-10);
    private void ForwardTen(object sender,RoutedEventArgs e) => Skip(10);

    private void SeekTo(double target)
    {
        if (!Position.IsEnabled)
        {
            if (_playing) _engine!.Seek(target,true);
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
        _scrub.Begin();
        SeekArea.ToolTip=null;
        ShowPosition(TargetAt(e),Position.Maximum);
        Reveal();
    }

    private void SeekHover(object sender,MouseEventArgs e)
    {
        if (!Busy || !Position.IsEnabled) return;
        double target=TargetAt(e);
        if (_scrub.Dragging) ShowPosition(target,Position.Maximum);
        else SeekArea.ToolTip=Display.Time(target);
    }

    private void FinishSeek(object sender,MouseButtonEventArgs e)
    {
        if (!_scrub.Dragging) return;
        e.Handled=true;
        // End the drag before releasing capture: LostMouseCapture is synchronous.
        bool queued=_scrub.Release(TargetAt(e),Position.Maximum,SeekNow);
        SeekArea.ReleaseMouseCapture();
        if (queued || _scrub.AtEnd) SendSeek();
    }

    private void LostSeek(object sender,MouseEventArgs e)
    {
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
        double duration=_state.Duration>0?_state.Duration:Position.Maximum;
        if (_playing && _scrub.Take(duration,SeekNow) is { } request)
        {
            _stall=0;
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
        if (Position.IsEnabled!=(duration>0)) Position.IsEnabled=duration>0;
        double maximum=duration>0?duration:1;
        if (Position.Maximum!=maximum) Position.Maximum=maximum;
        Position.Value=Math.Clamp(time,0,Position.Maximum);
        SetClock(time,duration);
    }

    private void InitVolume()
    {
        _singleClick.Tick+=(_,_)=>{_singleClick.Stop(); PauseOrResume();};
        Volume.Value=P.Volume;
        _volumeReady=true;
        VolumeIcon();
    }
    private void VolumeIcon()
    {
        bool silent=P.Muted || P.Volume<1;
        Silence.Visibility=silent?Visibility.Visible:Visibility.Collapsed;
        Quiet.Visibility=silent?Visibility.Collapsed:Visibility.Visible;
        Medium.Visibility=!silent && P.Volume>=35?Visibility.Visible:Visibility.Collapsed;
        Loud.Visibility=!silent && P.Volume>=70?Visibility.Visible:Visibility.Collapsed;
        AutomationProperties.SetName(Mute,P.Muted?"取消静音":"静音");
        Volume.ToolTip=$"音量 {P.Volume:0}%";
        Mute.ToolTip=P.Muted?"取消静音 (M)":"静音 (M)";
    }
    private void FlipMute()
    {
        if (P.Muted && P.Volume<1) Volume.Value=35;
        else
        {
            P.Muted=!P.Muted;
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
        _engine?.SetVolume(P.Volume);
        _engine?.SetMuted(P.Muted);
        VolumeIcon();
    }
    private void ChangeVolume(double amount)
    {
        Volume.Value=Math.Clamp(Volume.Value+amount,0,100);
        InfoMessage($"音量  {Volume.Value:0}%");
    }
    private void VolumeWheel(object sender,MouseWheelEventArgs e)
    {
        if (Sheet.IsOpen || !_playing) return;
        ChangeVolume(Math.Sign(e.Delta)*5);
        e.Handled=true;
    }
    private void AdjustSpeed(double delta) => Speed(Math.Clamp(_speed+delta,0.5,3));
    private void Speed(double value)
    {
        _speed=value;
        _engine?.SetSpeed(value);
        SpeedButton.Content=$"{value:0.##}×";
        Reveal();
    }
    private async void SaveFrame(object sender,RoutedEventArgs e)
    {
        if (!_playing || _movie==null || _engine==null || _capturing) return;
        _capturing=true;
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
        finally { _capturing=false; }
    }
    private bool _capturing;

    // Align the menu to the right edge of its tool, clear of the seek bar.
    private static CustomPopupPlacement[] PlaceMenu(Size popup,Size target,Point offset) =>
        [new(new Point(target.Width-popup.Width,-popup.Height-target.Height*.8),PopupPrimaryAxis.Horizontal)];

    private void CloseMenu(object sender,RoutedEventArgs e) => Sheet.IsOpen=false;

    private bool Menu(string title,Button anchor)
    {
        if (Sheet.IsOpen && _target==title) { Sheet.IsOpen=false; return false; }
        Sheet.IsOpen=false;
        _target=title;
        _stats.Clear();
        SheetHeading.Text=title;
        SheetList.Children.Clear();
        SheetScroll.ScrollToTop();
        bool hidden=Bottom.Visibility!=Visibility.Visible;
        Reveal();
        if (hidden) UpdateLayout();
        Sheet.PlacementTarget=anchor;
        Sheet.IsOpen=true;
        return true;
    }
    private void SheetClosed(object? sender,EventArgs e)
    {
        if (Sheet.IsOpen) return;
        _stats.Clear();
        _target=null;
        Reveal();
        if (_movie!=null && !_closing && !App.BackgroundCheck && _owner.IsActive) Focus();
    }
    private void Option(string name,Action click,bool active=false,string? detail=null)
    {
        var row=new DockPanel();
        if (active)
        {
            var mark=new System.Windows.Shapes.Path
            {
                Style=(Style)FindResource("Stroke"),Stroke=(Brush)FindResource("Accent"),
                Data=Geometry.Parse("M6,12 L10,16 L18,8"),VerticalAlignment=VerticalAlignment.Center
            };
            DockPanel.SetDock(mark,Dock.Right);
            row.Children.Add(mark);
        }
        var label=new StackPanel { MaxWidth=344,HorizontalAlignment=HorizontalAlignment.Left };
        label.Children.Add(new TextBlock {Text=name,TextWrapping=TextWrapping.Wrap});
        if (!string.IsNullOrEmpty(detail))
            label.Children.Add(new TextBlock {Text=detail,FontSize=12,Foreground=(Brush)FindResource("Subtle"),
                Margin=new Thickness(0,3,0,0),TextWrapping=TextWrapping.Wrap});
        row.Children.Add(label);
        var button=new Button { Content=row,Style=(Style)FindResource("SheetOption") };
        AutomationProperties.SetName(button,Display.Join(name,detail,active?"已选中":null));
        button.Click+=(_,_)=> { Sheet.IsOpen=false; click(); };
        SheetList.Children.Add(button);
    }
    private void Caption(string text)
    {
        SheetList.Children.Add(new TextBlock {Text=text,Margin=new Thickness(9,5,8,7),FontSize=12,
            TextWrapping=TextWrapping.Wrap,Foreground=(Brush)FindResource("Subtle")});
    }
    private void ShowQuick(object sender,MouseButtonEventArgs e)
    {
        if(!_playing || !Menu("放映",SpeedButton)) return;
        Option(_state.IsPaused?"继续播放":"暂停",PauseOrResume);
        Option("切换线路",()=>SourcesClick(LineButton,e));
        Option("弹幕与时间",CommentMenu);
        Option("载入字幕",PickSubtitle);
        Option("保存当前画面    S",()=>SaveFrame(this,e));
        Option("播放信息    I",()=>StatsClick(StatsButton,e));
        Option(Full?"退出全屏    F":"全屏    F",()=>_owner.Fullscreen(!Full));
    }
    private void SourcesClick(object sender,RoutedEventArgs e)
    {
        if (_movie==null || !Menu("播放线路",LineButton)) return;
        foreach(var s in _desk.Sources(_movie))
        {
            bool active=s.Url==_source?.Url;
            string size=s.Width>0&&s.Height>0 ? $"{s.Width} × {s.Height}" : s.Quality;
            string metric=s.StartupMs>0 ? Display.Elapsed(s.StartupMs) : "";
            string cut=Catalog.SameCut(_movie.DurationSeconds,s.DurationSeconds)?"":"片长差异 · "+Display.Runtime(s.DurationSeconds);
            Option(s.Label.Length==0?"视频源":s.Label,()=>
            {
                if (active && _playing) return;
                _click=Stopwatch.GetTimestamp();
                Commit();
                _tried.Clear();
                if (!Catalog.SameCut(_source?.DurationSeconds>0?_source.DurationSeconds:_movie.DurationSeconds,s.DurationSeconds))
                    _resume=0;
                Start(s,false);
            },active,Display.Join(size,s.Format,cut,metric));
        }
        if (_movie.Sources.Any(s=>s.StartupMs>0)) Caption("时间为探测耗时。切换到片长差异较大的版本会从头播放。");
    }
    private void SpeedClick(object sender,RoutedEventArgs e)
    {
        if (!Menu("播放速度",SpeedButton)) return;
        foreach(double v in new[]{0.5,0.75,1,1.25,1.5,1.75,2,2.5,3}) Option(v==1?"原速":v.ToString("0.##")+"×",()=>Speed(v),v==_speed);
    }
    private static string TrackTitle(MediaTrack t) => Display.Join($"#{t.Id}",t.Language,t.Title.Length>0 ? t.Title : t.IsExternal ? "外挂字幕" : "");
    private void TracksClick(object sender,RoutedEventArgs e)
    {
        if (!Menu("音轨",AudioButton)) return;
        foreach(var track in _state.Tracks.Where(t=>t.Type=="audio"))
            Option(Display.Join(TrackTitle(track),track.IsSelected?_state.AudioCodec:null),()=>_engine?.SelectAudio(track.Id),track.IsSelected);
        if (SheetList.Children.Count==0) Caption("当前未找到音轨");
    }
    private void SubClick(object sender,RoutedEventArgs e)
    {
        if (_movie==null || !Menu("字幕",SubButton)) return;
        var tracks=_state.Tracks.Where(t=>t.Type=="sub").ToArray();
        Option("关闭字幕",()=>ChooseCaptionTrack(null),!tracks.Any(t=>t.IsSelected));
        foreach(var sub in AvailableCaptions())
            Option(sub.Label,()=>ChooseCaptionFile(sub),tracks.Any(t=>t.IsSelected && _loadedSubs.GetValueOrDefault(sub.Url)==t.Id));
        foreach(var t in tracks.Where(t=>!_loadedSubs.ContainsValue(t.Id)))
            Option(TrackTitle(t),()=>ChooseCaptionTrack(t),t.IsSelected);
        Option("打开字幕文件…",PickSubtitle);
        if (tracks.Length==0 && !AvailableCaptions().Any())
            Caption("没有可选字幕轨。画面里压制的文字无法单独开关。");
        if (tracks.Length>0 || AvailableCaptions().Any()) TimeAdjustment(false);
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
        if (_loadedSubs.TryGetValue(sub.Url,out int trackId)) { _engine.SelectSubtitle(trackId); return; }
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
                if (ext is not (".vtt" or ".srt")) throw new InvalidDataException();
                var folder=Path.Combine(App.DataPath,"subtitles");
                Directory.CreateDirectory(folder);
                path=Path.Combine(folder,Links.Hash(sub.Url)+ext);
                if (!File.Exists(path))
                {
                    reading.CancelAfter(9000);
                    using var response=await Network.OpenAsync(_desk.Http,uri,reading.Token);
                    var bytes=await Network.ReadLimitedAsync(response.Content,2*1024*1024,reading.Token);
                    if (bytes.Length==0 || bytes.Contains((byte)0) || !System.Text.Encoding.UTF8.GetString(bytes).Contains("-->"))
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
                var track=_engine.State.Tracks.FirstOrDefault(t=>t.Type=="sub" && t.IsExternal && !old.Contains(t.Id));
                if (track==null) continue;
                _loadedSubs[sub.Url]=track.Id;
                if (_subsOff) _engine.SelectSubtitle(0);
                else if (_manualTrack!=null) _engine.SelectSubtitle(_manualTrack.Id);
                else if (_chosenSub!=null && _chosenSub!=sub && _loadedSubs.TryGetValue(_chosenSub.Url,out int newer)) _engine.SelectSubtitle(newer);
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
                fallback=hls!=null && _manualCaption==null && _badCaptions.Add(hls.Id);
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
        if (!Menu(StatsTitle,StatsButton)) return;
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
        Stat("丢帧",s.DroppedFrames.ToString());
        Stat("线路",Display.Join(_transport,_source?.Label));
        Stat("起播",Display.Elapsed(_clickMs));
        Stat("内核",Display.Elapsed(_loadMs));
        if (first) Caption("起播耗时从点击播放算到输出第一帧。");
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
