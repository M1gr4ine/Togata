using System.Windows.Automation;
using System.Windows.Controls.Primitives;

namespace Togata.App;

// Both desks drive the same controls. A look change moves the existing groups
// instead of copying their state or recreating the native playback surface.
public partial class PlayerPane : UserControl
{
    private bool _materialPlayer;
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
        bool m=_materialPlayer=look=="material";
        bool dusk=look=="dusk", poster=look=="poster", weekend=look=="weekend";
        bool forma=dusk || poster || weekend;
        void Tint(string name,string press,string material)=>Resources[name]=Solid(m?material:press);
        Tint("Bright","#FAF7EF","#FFF1EB");
        Tint("Subtle","#BDBBB4","#D9BFB5");
        Tint("InkControl","#E5E4DF","#F5DED5");
        Tint("Deck","#111210","#1E1614");
        Tint("KeyLight","#F8F5EC","#FFB59B");
        Tint("OnKey","#141512","#511F0E");
        Tint("Accent","#FF8067","#FFBA9F");
        Tint("SelectedSurface","#382723","#663C2F");
        Tint("Line","#403F3C","#56423B");
        Tint("Paper","#20211F","#30231F");
        Tint("Cluster","Transparent","#372925");
        Tint("Lift","#1EFFFFFF","#21FFE4D9");
        Tint("Press","#35FFFFFF","#3AFFDACD");
        if(forma)
        {
            Resources["Bright"]=Solid("#F8F8F3");
            Resources["Subtle"]=Solid("#C1C7C3");
            Resources["InkControl"]=Solid("#E5EAE6");
            Resources["Deck"]=Solid(weekend?"#121F1A":poster?"#101110":"#101519");
            Resources["KeyLight"]=Solid(weekend?"#C6F3DB":poster?"#FF6943":"#FAF8F3");
            Resources["OnKey"]=Solid(weekend?"#10271C":"#171917");
            Resources["Accent"]=Solid(weekend?"#9ADCB6":poster?"#FF6943":"#FF8A6D");
            Resources["SelectedSurface"]=Solid(weekend?"#294638":"#44302A");
            Resources["Line"]=Solid(weekend?"#385346":"#3D4240");
            Resources["Paper"]=Solid(weekend?"#1D3027":"#202322");
            Resources["Cluster"]=Solid(weekend?"#293E34":"Transparent");
        }
        Resources["ToolShape"]=new CornerRadius(weekend?22:m?22:6);
        Resources["PanelShape"]=new CornerRadius(weekend?18:m?22:9);
        Resources["KeyShape"]=new CornerRadius(dusk||weekend?26:poster?6:m?16:22);
        TitleLabel.FontFamily=(FontFamily)FindResource("Sans");
        TitleLabel.FontSize=forma?17:m?16:21;
        TitleLabel.FontWeight=FontWeights.SemiBold;
        TitleLabel.Padding=new Thickness(0);
        InterTitle.FontFamily=TitleLabel.FontFamily;
        InterTitle.FontWeight=TitleLabel.FontWeight;
        InterTitle.FontSize=forma?26:m?25:30;
        Top.Height=forma?58:m?60:54;
        Grid.SetRow(Byline,m?1:0);
        Grid.SetColumn(Byline,m?0:1);
        Grid.SetColumnSpan(Byline,m?2:1);
        Byline.Margin=m?new Thickness(0,1,0,0):new Thickness(12,2,0,0);
        SourceLabel.FontSize=m?12:13;
        BackButton.SetResourceReference(BackgroundProperty,m?"Cluster":"Deck");
        BackButton.Tag=Heart.Tag=dusk?"ring":null;
        BackButton.BorderBrush=Heart.BorderBrush=Solid(dusk?"#52605D":"Transparent");
        if(dusk) { BackButton.Background=Heart.Background=Solid("#262F31"); }
        else { BackButton.SetResourceReference(BackgroundProperty,m?"Cluster":"Deck"); Heart.Background=Brushes.Transparent; }
        LiveBadge.SetResourceReference(BackgroundProperty,"Cluster");
        MenuSurface.Padding=m?new Thickness(11,10,11,12):new Thickness(8,8,8,9);
        MenuSurface.MinWidth=m?230:208;
        SheetHeading.FontWeight=FontWeights.SemiBold;
        SheetHeading.FontSize=m?16:19;
        SheetHeading.FontFamily=TitleLabel.FontFamily;
        var stretch=new GridLength(1,GridUnitType.Star);
        Grid.SetColumn(LeftBank,m||poster?1:0);
        Grid.SetColumn(Transport,m||poster?0:1);
        LeftSpace.Width=m||poster?GridLength.Auto:stretch;
        PlaySpace.Width=m||poster?stretch:GridLength.Auto;
        RightSpace.Width=m||poster?GridLength.Auto:stretch;
        ControlRow.Height=weekend||dusk?56:m?50:46;
        Toggle.Width=weekend||dusk?52:m?68:44;
        Toggle.Height=weekend||dusk?52:m?46:44;
        Toggle.Margin=new Thickness(poster?0:m?6:12,0,poster?6:m?6:12,0);
        MoveTo(Toggle,Transport,poster?0:1);
        RewindButton.SetResourceReference(BackgroundProperty,"Cluster");
        ForwardButton.SetResourceReference(BackgroundProperty,"Cluster");
        VolumeDivider.Visibility=UtilityDivider.Visibility=ShowWhen(!m);
        LanguageGroup.Padding=FormatGroup.Padding=m?new Thickness(3,2,3,2):new Thickness(0);
        LanguageGroup.Margin=m?new Thickness(0,0,9,0):new Thickness(0);
        FormatGroup.Margin=m?new Thickness(0,0,9,0):new Thickness(0);
        FormatGroup.Background=dusk?Solid("#343C3E"):(Brush)FindResource("Cluster");
        AudioButton.Width=SubButton.Width=m?41:44;
        Expand.SetResourceReference(BackgroundProperty,"Cluster");
        MoveTo(LanguageGroup,m?RightBank:LeftBank,m?0:3);
        Position.SetResourceReference(BackgroundProperty,"Deck");
        Volume.SetResourceReference(BackgroundProperty,"Deck");
        Bottom.CornerRadius=new CornerRadius(weekend?18:0);
        Bottom.Margin=weekend?new Thickness(16,0,16,12):new Thickness(0);
        Position.Configure(m,false,dusk);
        Volume.Configure(m,true);
        ArrangePlayer(ActualWidth);
    }

    internal void ArrangePlayer(double width)
    {
        if (width<=0) return;
        bool m=_materialPlayer, slim=width<1040;
        bool dusk=_look=="dusk";
        int gutter=slim?14:m?20:23;
        Bottom.Padding=new Thickness(gutter,0,gutter,m?12:9);
        Volume.Width=slim?68:Math.Clamp((width-815)*.27,74,100);
        VolumePercent.Visibility=ShowWhen(dusk && width>=1150);
        VolumeGroup.Margin=m?new Thickness(slim?9:20,0,0,0):new Thickness(0);
        VolumeDivider.Margin=UtilityDivider.Margin=new Thickness(slim?9:17,0,slim?9:17,0);
        CaptureText.Visibility=ShowWhen(!slim && !m);
        CommentGlyph.Visibility=ShowWhen(!slim);
        // Updating a nested label alone can leave a previously measured
        // button wide for a layout pass when the bank changes parents.
        CaptureButton.Width=slim||m ? 40:80;
        RightBank.InvalidateMeasure();
        CommentButton.Width=slim ? 40:double.NaN;
        TitleLabel.MaxWidth=Math.Max(140,width-(m?510:640));
        bool below=m;
        if(below)
        {
            MoveTo(ClockNow,ClockInBar,0);
            MoveTo(EndButton,ClockInBar,2);
        }
        else
        {
            MoveTo(ClockNow,Timeline,0);
            MoveTo(EndButton,Timeline,2);
        }
        ClockInBar.Visibility=ShowWhen(below);
        ClockInBar.Margin=new Thickness(slim?8:16,0,0,0);
        RouteText.Text="画质";
        ClockNow.Margin=new Thickness(below?0:5,0,below?7:9,0);
        ClockNow.TextAlignment=below?TextAlignment.Right:TextAlignment.Left;
        EndButton.HorizontalContentAlignment=below?HorizontalAlignment.Left:HorizontalAlignment.Right;
        ClockNow.FontFamily=ClockEnd.FontFamily=m?(FontFamily)FindResource("Sans"):MagazineClock;
        ClockNow.FontWeight=m?FontWeights.SemiBold:FontWeights.Medium;
        ClockEnd.FontWeight=FontWeights.Normal;
        EndButton.Margin=new Thickness(below?4:6,0,0,0);
    }

    internal void UpdateTransport(bool canPlay,bool canSeek)
    {
        CommentButton.IsEnabled=CommentsMore.IsEnabled=AudioButton.IsEnabled=SubButton.IsEnabled=canPlay;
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
    internal void IndicateComments(bool on,bool loading)
    {
        CommentGlyph.Text=loading?"读取中":"弹幕";
        AutomationProperties.SetName(CommentButton,loading?"取消读取":on?"关闭弹幕":"开启弹幕");
        Indicate(CommentButton,CommentMark,CommentLines,on);
        if(loading) CommentButton.Tag="active";
        CommentButton.ToolTip=loading?"取消读取  ·  D":on?"关闭弹幕  ·  D":"开启弹幕  ·  D";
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

    internal static readonly double[] Rates=[0.5,0.75,1,1.25,1.5,1.75,2,2.5,3];
    private Button? _rateFocus;
    internal void RateMenu(double current,Action<double> select)
    {
        var choices=new UniformGrid {Columns=3,Rows=3,Margin=new Thickness(1,4,1,0)};
        var fine=new DockPanel {LastChildFill=true,Margin=new Thickness(4,1,4,5)};
        var value=new TextBlock {
            FontSize=_materialPlayer?24:28, FontFamily=(FontFamily)FindResource("Sans"),
            Foreground=(Brush)FindResource("Bright"),HorizontalAlignment=HorizontalAlignment.Center
        };
        Button Step(string label,string hint,string id)
        {
            var b=new Button{Style=(Style)FindResource("Tool"),Content=label,FontSize=22,MinWidth=44,Height=40,
                Background=(Brush)FindResource("Deck"),CommandParameter=id,ToolTip=hint};
            AutomationProperties.SetName(b,hint);
            return b;
        }
        var down=Step("−","放慢 0.25 倍","step-down");
        var up=Step("+","加快 0.25 倍","step-up");
        down.Click+=(_,_)=>Update(Math.Max(.5,current-.25),false);
        up.Click+=(_,_)=>Update(Math.Min(3,current+.25),false);
        DockPanel.SetDock(down,Dock.Left);
        DockPanel.SetDock(up,Dock.Right);
        fine.Children.Add(down);
        fine.Children.Add(up);
        fine.Children.Add(value);
        SheetList.Children.Add(fine);
        SheetList.Children.Add(choices);
        foreach(double rate in Rates)
        {
            string label=rate==1?"原速":rate.ToString("0.##")+"×";
            var b=new Button {Style=(Style)FindResource("Tool"),Content=label,MinWidth=78,Height=40,
                Margin=new Thickness(3),FontSize=15,CommandParameter=rate};
            b.Click+=(_,_)=>Update(rate,true);
            choices.Children.Add(b);
        }
        Update(current,false,true);
        void Update(double rate,bool close,bool initial=false)
        {
            current=rate;
            value.Text=$"{rate:0.##}×";
            down.IsEnabled=rate>.5;
            up.IsEnabled=rate<3;
            _rateFocus=up.IsEnabled?up:down;
            foreach(Button button in choices.Children)
            {
                var chosen=(double)button.CommandParameter==rate;
                button.Tag=chosen?"active":null;
                if(chosen) _rateFocus=button;
                button.Background=(Brush)FindResource(chosen?"SelectedSurface":"Deck");
                AutomationProperties.SetName(button,button.Content+(chosen?"，已选中":""));
            }
            if(close) Sheet.IsOpen=false;
            if(!initial) select(rate);
        }
    }
}

// A continuous 32-DIP hit area surrounds both playheads. The same 6-DIP
// insets are used by PlayerScrub.At so the handle tracks the pointer to the edge.
// Only one small visual is invalidated as the native position changes.
public sealed class PlayerRange : Slider
{
    private bool _level,_material,_holding,_roundThumb;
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
    internal void Configure(bool material,bool level,bool roundThumb=false)
    {
        _material=material;
        _roundThumb=roundThumb;
        _level=level;
        _empty=Paint(material?0x604B42:0x454643);
        _stored=Paint(material?0x946E5F:0x807E78);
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
        if (_material)
        {
            double h=_level?6:hot?12:9;
            double grip=_level?16:hot?28:23;
            Bar(_empty,start,end,h,h/2);
            if(!_level) Bar(_stored,start,X(_bufferedUntil),h,h/2);
            Bar(Foreground,start,now,h,h/2);
            Bar(Background,now-5,now+5,h+1,1.5);
            Bar(Foreground,now-2,now+2,grip,2);
            if(!_level && end-now>15) dc.DrawEllipse(Foreground,null,new Point(end-5,y),1.75,1.75);
        }
        else
        {
            double h=hot?5:3;
            Bar(_empty,start,end,h,h/2);
            if(!_level) Bar(_stored,start,X(_bufferedUntil),h,h/2);
            Bar(Foreground,start,now,h,h/2);
            if(_level || _roundThumb) dc.DrawEllipse(Foreground,null,new Point(now,y),hot?6:4.5,hot?6:4.5);
            else
            {
                Bar(Background,now-3.5,now+3.5,h+1,0);
                Bar(Foreground,now-1.25,now+1.25,hot?23:16,1);
                dc.DrawRoundedRectangle(Foreground,null,new Rect(now-3.5,y-(hot?12:9),7,4),1,1);
            }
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
