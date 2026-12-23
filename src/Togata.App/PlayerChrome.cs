using System.Windows.Automation;
using System.Windows.Controls.Primitives;

namespace Togata.App;

// Both color schemes use the same controls and native playback surface.
public partial class PlayerPane : UserControl
{
    private bool _remaining;
    private Button? _menuAnchor;
    private string? _look;
    private int _clockSecond=-1, _durationSecond=-1;
    private static readonly FontFamily MagazineClock=new("Bahnschrift, Segoe UI");
    private static SolidColorBrush Solid(string color)
    {
        var brush=new SolidColorBrush((Color)ColorConverter.ConvertFromString(color));
        brush.Freeze();
        return brush;
    }
    private static Visibility ShowWhen(bool visible)=>visible?Visibility.Visible:Visibility.Collapsed;
    private static void MoveTo(FrameworkElement child,Panel destination,int index)
    {
        if(child.Parent==destination && destination.Children.IndexOf(child)==index) return;
        (child.Parent as Panel)?.Children.Remove(child);
        destination.Children.Insert(index,child);
    }

    internal void ApplyPlayerLook(string look)
    {
        if (_look==look) return;
        _look=look;
        bool light=look=="editorial-light";
        void Tint(string name,string press,string paper)=>Resources[name]=Solid(light?paper:press);
        Tint("Bright","#FAF7EF","#22211F");
        Tint("Subtle","#BDBBB4","#625F59");
        Tint("InkControl","#E5E4DF","#35332F");
        Tint("Deck","#111210","#F8F6F0");
        Tint("KeyLight","#F8F5EC","#22211F");
        Tint("OnKey","#141512","#F8F6F0");
        Tint("Accent","#FF8067","#C34429");
        Tint("SelectedSurface","#382723","#F2DED6");
        Tint("Line","#403F3C","#D8D3C9");
        Tint("Paper","#20211F","#FFFDF8");
        Tint("Cluster","Transparent","Transparent");
        Tint("Lift","#1EFFFFFF","#1622211F");
        Tint("Press","#35FFFFFF","#3022211F");
        Tint("IntermissionVeil","#88111110","#DDF8F6F0");
        Tint("IntermissionButton","#18FFFFFF","#1822211F");
        Resources["ToolShape"]=new CornerRadius(6);
        Resources["PanelShape"]=new CornerRadius(9);
        Resources["KeyShape"]=new CornerRadius(22);
        TitleLabel.FontFamily=(FontFamily)FindResource("Sans");
        TitleLabel.FontSize=21;
        TitleLabel.FontWeight=FontWeights.SemiBold;
        TitleLabel.Padding=new Thickness(0);
        InterTitle.FontFamily=TitleLabel.FontFamily;
        InterTitle.FontWeight=TitleLabel.FontWeight;
        InterTitle.FontSize=30;
        Top.Height=54;
        Grid.SetRow(Byline,0);
        Grid.SetColumn(Byline,1);
        Grid.SetColumnSpan(Byline,1);
        Byline.Margin=new Thickness(12,2,0,0);
        SourceLabel.FontSize=13;
        BackButton.SetResourceReference(BackgroundProperty,"Deck");
        BackButton.Tag=WatchButton.Tag=null;
        BackButton.BorderBrush=WatchButton.BorderBrush=Brushes.Transparent;
        WatchButton.Background=Brushes.Transparent;
        LiveBadge.SetResourceReference(BackgroundProperty,"Cluster");
        SizeMenu(false);
        SheetHeading.FontWeight=FontWeights.SemiBold;
        SheetHeading.FontFamily=TitleLabel.FontFamily;
        var stretch=new GridLength(1,GridUnitType.Star);
        Grid.SetColumn(LeftBank,0);
        Grid.SetColumn(Transport,1);
        LeftSpace.Width=RightSpace.Width=stretch;
        PlaySpace.Width=GridLength.Auto;
        ControlRow.Height=46;
        Toggle.Width=Toggle.Height=44;
        Toggle.Margin=new Thickness(12,0,12,0);
        MoveTo(Toggle,Transport,1);
        RewindButton.SetResourceReference(BackgroundProperty,"Cluster");
        ForwardButton.SetResourceReference(BackgroundProperty,"Cluster");
        VolumeDivider.Visibility=UtilityDivider.Visibility=Visibility.Visible;
        LanguageGroup.Padding=FormatGroup.Padding=new Thickness(0);
        LanguageGroup.Margin=FormatGroup.Margin=new Thickness(0);
        FormatGroup.SetResourceReference(BackgroundProperty,"Cluster");
        AudioButton.Width=SubButton.Width=44;
        Expand.SetResourceReference(BackgroundProperty,"Cluster");
        MoveTo(LanguageGroup,LeftBank,3);
        Position.SetResourceReference(BackgroundProperty,"Deck");
        Volume.SetResourceReference(BackgroundProperty,"Deck");
        Bottom.CornerRadius=new CornerRadius(0);
        Bottom.Margin=new Thickness(0);
        Position.Configure(light,false);
        Volume.Configure(light,true);
        // Active paths hold local brush values, so refresh them when the palette changes.
        if(SubButton.Tag is "lit") Indicate(SubButton,SubMark,SubLines,true);
        ArrangePlayer(ActualWidth);
    }

    internal void ArrangePlayer(double width)
    {
        if (width<=0) return;
        bool slim=width<1040;
        int gutter=slim?14:23;
        Bottom.Padding=new Thickness(gutter,0,gutter,9);
        Volume.Width=slim?68:Math.Clamp((width-815)*.27,74,100);
        VolumePercent.Visibility=Visibility.Collapsed;
        VolumeGroup.Margin=new Thickness(0);
        VolumeDivider.Margin=UtilityDivider.Margin=new Thickness(slim?9:17,0,slim?9:17,0);
        CaptureText.Visibility=ShowWhen(!slim);
        CaptureButton.Width=slim?40:80;
        RightBank.InvalidateMeasure();
        TitleLabel.MaxWidth=Math.Max(140,width-640);
        MoveTo(ClockNow,Timeline,0);
        MoveTo(EndButton,Timeline,2);
        ClockInBar.Visibility=Visibility.Collapsed;
        ClockInBar.Margin=new Thickness(slim?8:16,0,0,0);
        RouteText.Text="画质";
        ClockNow.Margin=new Thickness(5,0,9,0);
        ClockNow.TextAlignment=TextAlignment.Left;
        EndButton.HorizontalContentAlignment=HorizontalAlignment.Right;
        ClockNow.FontFamily=ClockEnd.FontFamily=MagazineClock;
        ClockNow.FontWeight=FontWeights.Medium;
        ClockEnd.FontWeight=FontWeights.Normal;
        EndButton.Margin=new Thickness(6,0,0,0);
    }

    internal void UpdateTransport(bool canPlay,bool canSeek)
    {
        AudioButton.IsEnabled=SubButton.IsEnabled=canPlay;
        CaptureButton.IsEnabled=canPlay;
        RewindButton.IsEnabled=ForwardButton.IsEnabled=canSeek;
        Position.IsEnabled=canSeek;
        EndButton.IsEnabled=canSeek;
        SeekArea.Cursor=canSeek?Cursors.Hand:Cursors.Arrow;
    }

    internal void SetPlayButton(bool showPlay)
    {
        if (showPlay==(PlayMark.Visibility==Visibility.Visible) &&
            AutomationProperties.GetName(Toggle)==(showPlay?"播放":"暂停")) return;
        PlayMark.Visibility=ShowWhen(showPlay);
        PauseMark.Visibility=ShowWhen(!showPlay);
        string name=showPlay?"播放":"暂停";
        Toggle.ToolTip=name+"  ·  空格";
        AutomationProperties.SetName(Toggle,name);
    }
    internal void ShowRate(double rate)
    {
        string label=$"{rate:0.##}×";
        SpeedButton.Content=label;
        SpeedButton.Tag=_menuAnchor==SpeedButton?"menu":rate!=1?"active":null;
        AutomationProperties.SetName(SpeedButton,"倍速 "+label);
    }
    internal void ShowRoutes(int count)
    {
        RouteText.Text="画质";
        LineButton.ToolTip=count>1 ? $"切换画质和线路   ·   {count} 条线路" : "画质与线路";
        AutomationProperties.SetName(LineButton,count>1?$"画质与线路，共 {count} 条":"画质与线路");
    }
    private void Indicate(Button button,System.Windows.Shapes.Path contour,System.Windows.Shapes.Path lines,bool on)
    {
        button.Tag=on?"lit":null;
        contour.Fill=on?(Brush)FindResource("Accent"):null;
        if(on) lines.Stroke=(Brush)FindResource("OnKey");
        else lines.SetBinding(System.Windows.Shapes.Shape.StrokeProperty,new System.Windows.Data.Binding("Foreground"){Source=button});
    }
    internal void IndicateCaption(bool on)
    {
        Indicate(SubButton,SubMark,SubLines,on);
        SubButton.ToolTip=on?"字幕已开启，选择语言和时间":"字幕与 CC";
        AutomationProperties.SetName(SubButton,on?"字幕，已开启":"字幕");
    }

    internal void IndicateVolume(bool muted,double volume)
    {
        bool silent=muted || volume<1;
        Silence.Visibility=ShowWhen(silent);
        Quiet.Visibility=ShowWhen(!silent);
        Medium.Visibility=ShowWhen(!silent && volume>=35);
        Loud.Visibility=ShowWhen(!silent && volume>=70);
        Volume.Opacity=silent ? 0.55:1;
        string action=silent?"取消静音":"静音";
        AutomationProperties.SetName(Mute,action);
        Volume.ToolTip=$"音量 {volume:0}%";
        VolumePercent.Text=$"{volume:0}%";
        Mute.ToolTip=action+"  ·  M";
    }

    internal void RenderPosition(double seconds,double total,double bufferedSeconds)
    {
        var maximum=total>0 ? total:1;
        if (Position.Maximum!=maximum) Position.Maximum=maximum;
        Position.Value=Math.Clamp(seconds,0,maximum);
        Position.BufferedUntil=bufferedSeconds;
        SetClock(seconds,total);
    }
    private void SetClock(double seconds,double total)
    {
        // Reserve the same horizontal space on both sides of an hour
        // boundary. Otherwise the same screen coordinate changes timestamp
        // between mouse-down and mouse-up as the timecode gains a digit.
        int digits=total>=3600000?4:total>=360000?3:total>=36000?2:total>=3600?1:0;
        int width=digits==0?37:43+digits*9;
        if(ClockNow.Width!=width)
        {
            ClockNow.Width=width;
            EndButton.Width=width+20;
        }
        bool changed=_clockSecond!=(int)seconds;
        if (changed)
        {
            _clockSecond=(int)seconds;
            ClockNow.Text=Display.Time(seconds);
        }
        int end=total<=0?-2:_remaining?(int)Math.Ceiling(Math.Max(0,total-seconds)):(int)total;
        if (_durationSecond!=end)
        {
            _durationSecond=end;
            ClockEnd.Text=total<=0?"—":(_remaining?"−":"")+Display.Time(end);
        }
    }
    private void ClockClick(object sender,RoutedEventArgs e)
    {
        _remaining=!_remaining;
        _durationSecond=-1;
        SetClock(Position.Value,Position.Maximum);
        string next=_remaining?"查看总时长":"查看剩余时间";
        EndButton.ToolTip=next;
        AutomationProperties.SetName(EndButton,next);
    }

    // The callback uses device coordinates on a DPI-scaled desktop. Measuring
    // the anchor in both coordinate systems avoids querying a different monitor.
    private CustomPopupPlacement[] PlaceMenu(Size popup,Size target,Point offset) =>
        LocateMenu(_menuAnchor??SpeedButton,popup,target);

    internal CustomPopupPlacement[] LocateMenu(Button anchor,Size popup,Size target)
    {
        var p=anchor.TranslatePoint(new Point(),this);
        double scale=target.Width>0 && anchor.ActualWidth>0 ? target.Width/anchor.ActualWidth:1;
        double left=p.X*scale, top=p.Y*scale, inset=12*scale;
        double dx=Math.Clamp(left+(target.Width-popup.Width)/2,inset,Math.Max(inset,ActualWidth*scale-popup.Width-inset))-left;
        double gap=8*scale;
        bool below=p.Y<ActualHeight/2;
        double bottomTop=Bottom.TranslatePoint(new Point(),this).Y*scale;
        double y=below?top+target.Height+gap:Math.Min(top,bottomTop)-popup.Height-gap;
        double dy=Math.Clamp(y,inset,Math.Max(inset,ActualHeight*scale-popup.Height-inset))-top;
        return [new CustomPopupPlacement(new Point(dx,dy),PopupPrimaryAxis.Horizontal)];
    }
    private void Option(string name,Action click,bool active=false,string? detail=null,bool keepOpen=false,Panel? parent=null)
    {
        var row=new DockPanel();
        if (active)
        {
            var mark=new System.Windows.Shapes.Path
            {
                Style=(Style)FindResource("Stroke"),Stroke=(Brush)FindResource("Accent"),
                Data=Geometry.Parse("M5.5,12 L10,16.5 L18.5,8"),VerticalAlignment=VerticalAlignment.Center
            };
            DockPanel.SetDock(mark,Dock.Right);
            row.Children.Add(mark);
        }
        var label=new StackPanel { MaxWidth=328,HorizontalAlignment=HorizontalAlignment.Left };
        label.Children.Add(new TextBlock {Text=name,TextWrapping=TextWrapping.Wrap});
        if (!string.IsNullOrEmpty(detail))
            label.Children.Add(new TextBlock {Text=detail,FontSize=12,Foreground=(Brush)FindResource("Subtle"),
                Margin=new Thickness(0,3,0,0),TextWrapping=TextWrapping.Wrap});
        row.Children.Add(label);
        var button=new Button { Content=row,Style=(Style)FindResource("SheetOption"),Tag=active?"active":null };
        AutomationProperties.SetName(button,Display.Join(name,detail,active?"已选中":null));
        button.Click+=(_,_)=> { if(!keepOpen)Sheet.IsOpen=false; click(); };
        (parent??SheetList).Children.Add(button);
    }
    internal void ShowOtherSources(int count,MovieSource? source)
    {
        OtherSources.Visibility=ShowWhen(source?.TorrentInput!=null || count>1 || source?.AvailableTiers.Length>1);
    }

    internal void BtChoiceButton(BtTitle? title,IReadOnlyList<MovieSource> verified,Action browse,Panel slot)
    {
        if(title==null && verified.Count==0)return;
        string grades=string.Join(" / ",BtListing.Tiers.Where(t=>title?.Includes(t)==true ||
            verified.Any(s=>s.BtEdition?.Measurement.Quality==t)).Select(BtListing.Label));
        Option("BT 片源  ·  "+grades+"   ›",browse,detail:Display.Join(
            verified.Count>0?$"{verified.Count} 个已核验":null,
            title!=null?"查看站点标称版本":null),keepOpen:true,parent:slot);
    }

    internal void BtOptionButton(BtOption option,Action confirm,Panel parent) =>
        Option(option.Description,confirm,detail:Display.Limit(option.Name,100),keepOpen:true,parent:parent);

    internal void GradeMenu(IEnumerable<MovieSource> routes,QualityMode current,Action<QualityMode> select)
    {
        var sources=routes.ToArray();
        var row=new UniformGrid {Columns=5,Rows=1,Margin=new Thickness(0,2,0,8)};
        foreach (var mode in QualityPolicy.Choices)
        {
            bool active=mode==current;
            bool available=sources.Any(s=>s.KnownSize && mode.Matches(s) || mode.CanTry(s) && s.IsHls);
            var b=new Button {Style=(Style)FindResource("Tool"),Content=mode.Title(), MinWidth=57,
                Margin=new Thickness(2),Height=40,Padding=new Thickness(3,0,3,0),FontSize=13,
                CommandParameter=mode,IsEnabled=available,Tag=active?"active":null,
                Background=(Brush)FindResource(active?"SelectedSurface":"Deck"),
                ToolTip=mode.Hint()+(available?"":"   ·   暂无同版线路")};
            AutomationProperties.SetName(b,mode.Hint()+(active?"，已选中":""));
            b.Click+=(_,_)=> { Sheet.IsOpen=false; select(mode); };
            row.Children.Add(b);
        }
        SheetList.Children.Add(row);
    }

    private void SizeMenu(bool compact)
    {
        MenuSurface.Padding=compact?new Thickness(7,4,7,7):new Thickness(8,8,8,9);
        MenuSurface.MinWidth=compact?154:208;
        MenuHeader.Margin=compact?new Thickness(5,0,0,4):new Thickness(13,0,1,7);
        MenuClose.Height=MenuClose.MinWidth=compact?28:34;
        SheetHeading.FontSize=compact?14:19;
    }

    private Button? _rateFocus;
    private Action<double>? _stepRate;

    internal void ShowWatchState(bool saved)
    {
        WatchIcon.Kind=saved?"marked":"saved";
        WatchLabel.Text=saved?"已想看":"想看";
        WatchButton.SetResourceReference(ForegroundProperty,saved?"Accent":"Bright");
        string action=saved?"移出想看":"加入想看";
        WatchButton.ToolTip=action;
        AutomationProperties.SetName(WatchButton,action);
    }

    internal void RateMenu(double current,Action<double> select)
    {
        SizeMenu(true);
        var fine=new DockPanel {LastChildFill=true,Margin=new Thickness(2,0,2,0)};
        var value=new TextBlock {
            FontSize=17, FontFamily=(FontFamily)FindResource("Sans"),
            Foreground=(Brush)FindResource("Bright"),HorizontalAlignment=HorizontalAlignment.Center
        };
        Button Step(string label,string hint,string id)
        {
            var b=new Button{Style=(Style)FindResource("Tool"),Content=label,FontSize=16,MinWidth=32,Height=30,
                Background=(Brush)FindResource("Deck"),CommandParameter=id,ToolTip=hint};
            AutomationProperties.SetName(b,hint);
            return b;
        }
        var down=Step("−","放慢 0.25 倍","step-down");
        var up=Step("+","加快 0.25 倍","step-up");
        _stepRate=Adjust;
        down.Click+=(_,_)=>Adjust(-.25);
        up.Click+=(_,_)=>Adjust(.25);
        DockPanel.SetDock(down,Dock.Left);
        DockPanel.SetDock(up,Dock.Right);
        fine.Children.Add(down);
        fine.Children.Add(up);
        fine.Children.Add(value);
        SheetList.Children.Add(fine);
        Refresh();
        void Adjust(double delta)
        {
            double next=Math.Clamp(current+delta,.5,3);
            if(next==current)return;
            current=next;
            Refresh();
            select(current);
        }
        void Refresh()
        {
            bool moveFocus=down.IsKeyboardFocused && current<=.5 || up.IsKeyboardFocused && current>=3;
            value.Text=$"{current:0.##}×";
            down.IsEnabled=current>.5;
            up.IsEnabled=current<3;
            _rateFocus=up.IsEnabled?up:down;
            if(moveFocus) _rateFocus.Focus();
        }
    }
}

// A continuous 32-DIP hit area surrounds both playheads. The same 6-DIP
// insets are used by PlayerScrub.At so the handle tracks the pointer to the edge.
// Only one small visual is invalidated as the native position changes.
public sealed class PlayerRange : Slider
{
    private bool _level,_holding;
    private double _bufferedUntil;
    private Brush _empty=Brushes.DimGray,_stored=Brushes.Gray;
    internal double BufferedUntil
    {
        set
        {
            if(value==_bufferedUntil) return;
            _bufferedUntil=value;
            InvalidateVisual();
        }
    }
    internal void Configure(bool light,bool level)
    {
        _level=level;
        _empty=Paint(light?0xD1CBC0:0x454643);
        _stored=Paint(light?0x9B9388:0x807E78);
        InvalidateVisual();
    }
    private static Brush Paint(int rgb)
    {
        var brush=new SolidColorBrush(Color.FromRgb((byte)(rgb>>16),(byte)(rgb>>8),(byte)rgb));
        brush.Freeze();
        return brush;
    }

    protected override void OnPropertyChanged(DependencyPropertyChangedEventArgs e)
    {
        base.OnPropertyChanged(e);
        if(e.Property==ValueProperty || e.Property==MaximumProperty || e.Property==IsMouseOverProperty ||
           e.Property==IsMouseCapturedProperty || e.Property==ForegroundProperty) InvalidateVisual();
    }
    protected override void OnRender(DrawingContext dc)
    {
        base.OnRender(dc);
        const double start=6;
        if(ActualWidth<=12 || Maximum<=Minimum) return;
        double end=ActualWidth-start,y=ActualHeight/2;
        double X(double t)=>start+(end-start)*Math.Clamp((t-Minimum)/(Maximum-Minimum),0,1);
        double now=X(Value);
        bool hot=IsMouseOver || IsMouseCaptured || Parent is Grid { IsMouseCaptured:true };
        void Bar(Brush brush,double left,double right,double height,double round)
        {
            if(right>left) dc.DrawRoundedRectangle(brush,null,new Rect(left,y-height/2,right-left,height),round,round);
        }
        double h=hot?5:3;
        Bar(_empty,start,end,h,h/2);
        if(!_level) Bar(_stored,start,X(_bufferedUntil),h,h/2);
        Bar(Foreground,start,now,h,h/2);
        if(_level) dc.DrawEllipse(Foreground,null,new Point(now,y),hot?6:4.5,hot?6:4.5);
        else
        {
            Bar(Background,now-3.5,now+3.5,h+1,0);
            Bar(Foreground,now-1.25,now+1.25,hot?23:16,1);
            dc.DrawRoundedRectangle(Foreground,null,new Rect(now-3.5,y-(hot?12:9),7,4),1,1);
        }
    }

    internal event Action? LevelPicked;
    private void LevelAt(MouseEventArgs e)
    {
        double x=Math.Clamp((e.GetPosition(this).X-6)/Math.Max(1,ActualWidth-12),0,1);
        SetCurrentValue(ValueProperty,Math.Round(Minimum+x*(Maximum-Minimum)));
    }
    protected override void OnPreviewMouseLeftButtonDown(MouseButtonEventArgs e)
    {
        if(!_level || !IsEnabled || !CaptureMouse()) return;
        _holding=true;
        LevelAt(e);
        LevelPicked?.Invoke();
        e.Handled=true;
    }
    protected override void OnMouseMove(MouseEventArgs e)
    {
        if(_holding && IsMouseCaptured && e.LeftButton==MouseButtonState.Pressed) { LevelAt(e);e.Handled=true; }
        else base.OnMouseMove(e);
    }
    protected override void OnMouseLeftButtonUp(MouseButtonEventArgs e)
    {
        if(!_holding) { base.OnMouseLeftButtonUp(e);return; }
        LevelAt(e);
        ReleaseMouseCapture();
        e.Handled=true;
    }
    protected override void OnLostMouseCapture(MouseEventArgs e)
    {
        _holding=false;
        base.OnLostMouseCapture(e);
    }
}
