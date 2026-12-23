using System.Text.Json;
using System.Windows.Automation;
using System.Windows.Media.Animation;

namespace Togata.App;

public partial class MainWindow
{
    private static IEnumerable<T> FindVisuals<T>(DependencyObject root) where T:DependencyObject
    {
        if(root is T item) yield return item;
        for(int i=0;i<VisualTreeHelper.GetChildrenCount(root);i++)
            foreach(var child in FindVisuals<T>(VisualTreeHelper.GetChild(root,i)))yield return child;
    }

    private static bool Shown(FrameworkElement element)
    {
        for(DependencyObject? current=element;current!=null;current=VisualTreeHelper.GetParent(current))
            if(current is UIElement ui && ui.Visibility!=Visibility.Visible)return false;
        return true;
    }
    internal bool WriteLibraryHeaderChecks(string look,string output)
    {
        InitializeComponent();UseLook(look,false);_resultsInLibrary=false;
        RefreshPicks();UpdateHero();
        var checks=new Dictionary<string,bool>();var details=new List<object>();
        var images=new List<BitmapSource>();
        foreach(var (w,h) in new[]{(905,590),(1060,665),(1200,750),(1320,850),(1440,900)})
        {
            var size=new Size(w,h);
            void Layout(){Measure(size);Arrange(new Rect(size));UpdateLayout();}
            Rect Bounds(FrameworkElement element)=>element.TransformToAncestor(this).TransformBounds(new Rect(element.RenderSize));
            Rect[]? home=null;
            Rect homeMark=Rect.Empty,ordinaryMark=Rect.Empty;
            Button? homeButton=null;
            for(int scene=0;scene<3;scene++)
            {
                bool library=scene>0,bt=scene==2;
                _page=library?Page.Library:Page.Discover;
                Grid.SetRow(CanvasScroll,!library?0:2);
                Grid.SetRowSpan(CanvasScroll,!library?3:1);
                ShowLibraryLayer(library,bt);BuildNavigation();
                for(int i=0;i<4;i++){Layout();ArrangeCover();}
                Layout();
                var emblem=(Image)AvatarBack.Child;
                checks["emblem"+w+scene]=Shown(emblem) && emblem.Source is BitmapSource {PixelWidth:>0} &&
                    Shown(SideRail) && Bounds(emblem).Width>0 && Bounds(emblem).Right<=Bounds(SearchBox).Left;
                var track=RailTrack;
                var strip=RailTabs;
                var first=(Button)strip.Children[0];
                if(scene==0)
                {
                    homeButton=first;
                    homeMark=track.CurrentBounds;
                    // Retarget twice before the next layout pass. The marker is
                    // still at Discover, so the second motion must also go down.
                    _page=Page.History;BuildNavigation();
                    _page=Page.Saved;BuildNavigation();
                    checks["interruptedDown"+w]=track.DirectionToSelection(-1)==1;
                    _page=Page.Discover;BuildNavigation();Layout();
                }
                else if(scene==1)
                {
                    checks["retainsNav"+w]=ReferenceEquals(homeButton,first);
                    CheckGlide("nav"+w,homeMark,track.CurrentBounds,false,checks);
                    ordinaryMark=LibraryTrack.CurrentBounds;
                    _page=Page.Discover;BuildNavigation();
                    checks["interruptedUp"+w]=track.DirectionToSelection(1)==-1;
                    _page=Page.Library;BuildNavigation();Layout();
                    var marker=(Border)LibraryTrack.Children[0];
                    checks["sharedOutline"+w]=marker.BorderThickness==new Thickness(1) &&
                        marker.BorderBrush is SolidColorBrush brush && brush.Color==((SolidColorBrush)BrushOf("Accent")).Color &&
                        OrdinaryTab.Style==FindResource("LibraryTab") && BtTab.Style==OrdinaryTab.Style;
                    checks["ball"+w]=homeMark.Width==6 && homeMark.Height==6 && track.CurrentBounds.Y-homeMark.Y==56;
                }
                else
                {
                    checks["retainsLibrary"+w]=ReferenceEquals(homeButton,first);
                    CheckGlide("modes"+w,ordinaryMark,LibraryTrack.CurrentBounds,true,checks);
                }
                var boxes=new[]{Bounds(SearchBox),Bounds(WindowKeys)};
                string prefix=scene switch {0=>"home",1=>"ordinary",_=>"bt"};
                var present=SearchBox.Visibility==Visibility.Visible && SearchBox.ActualWidth>=180 &&
                    WindowKeys.ActualWidth>0 && boxes.All(new Rect(size).Contains);
                var expectedName=bt?"搜索 BT 片库":library?"搜索普通片库":"搜索电影";
                checks[prefix+"Visible"+w]=present;
                checks[prefix+"Name"+w]=AutomationProperties.GetName(Search)==expectedName;
                checks[prefix+"Hint"+w]=SearchHint.Text==(bt?"搜索 BT 片名、年份、IMDb 或链接":"搜索电影、导演或视频链接") &&
                    Search.ToolTip?.ToString()?.Contains(bt?"BT":"片库",StringComparison.Ordinal)==true;
                checks[prefix+"NoQuality"+w]=!FindVisuals<Button>(Masthead).Any(b=>Shown(b) &&
                    (AutomationProperties.GetName(b).StartsWith("播放画质",StringComparison.Ordinal) ||
                     AutomationProperties.GetName(b).StartsWith("只看，",StringComparison.Ordinal)));
                if(scene==0)home=boxes;
                else checks[prefix+"MatchesHome"+w]=home!=null && boxes.Zip(home).All(pair=>
                    Math.Abs(pair.First.X-pair.Second.X)<=1 && Math.Abs(pair.First.Y-pair.Second.Y)<=1 &&
                    Math.Abs(pair.First.Width-pair.Second.Width)<=1 && Math.Abs(pair.First.Height-pair.Second.Height)<=1);
                details.Add(new{w,scene=prefix,searchName=AutomationProperties.GetName(Search),
                    hint=SearchHint.Text,boxes=boxes.Select(b=>b.ToString()).ToArray()});
                if(w==1320)
                {
                    var bmp=new RenderTargetBitmap(w,h,96,96,PixelFormats.Pbgra32);bmp.Render(this);
                    int cropHeight=Math.Clamp((int)Math.Ceiling(Bounds(Masthead).Bottom),1,h);
                    images.Add(new CroppedBitmap(bmp,new Int32Rect(0,0,w,cropHeight)));
                }
            }
        }
        var draw=FindVisuals<Button>(RailTabs).Single(b=>AutomationProperties.GetName(b)=="随机放映");
        int beforeDraw=_drawClicks;
        draw.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        checks["navRandomAction"]=_drawClicks==beforeDraw+1;
        var wrapped=new WrapPanel();
        for(int j=0;j<4;j++)wrapped.Children.Add(new Border{Width=70,Height=28});
        wrapped.Measure(new Size(140,56));
        wrapped.Arrange(new Rect(0,0,140,56));
        checks["filterRightLeft"]=BrowseMotion.Between(wrapped,0,1)==new Vector(1,0) &&
            BrowseMotion.Between(wrapped,1,0)==new Vector(-1,0);
        checks["filterDownUp"]=BrowseMotion.Between(wrapped,1,2)==new Vector(0,1) &&
            BrowseMotion.Between(wrapped,2,1)==new Vector(0,-1);
        checks["sameTabStill"]=BrowseMotion.Between(wrapped,1,1)==default && BrowseMotion.Between(wrapped,-1,2)==default;
        _heroIndex=0;
        StepCover(-1);
        checks["coverPrevWrap"]=_heroIndex==_focus.Count-1 && HeroTitle.Text==_focus[^1].Title;
        StepCover(1);
        checks["coverNextWrap"]=_heroIndex==0 && HeroTitle.Text==_focus[0].Title;
        ((Button)HeroDots.Children[2]).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        checks["coverJump"]=_heroIndex==2 && HeroTitle.Text==_focus[2].Title;
        CheckSearchBehavior(checks);
        if(images.Count==3)
        {
            int rowHeight=images.Max(image=>image.PixelHeight)+16;
            var visual=new DrawingVisual();
            using(var dc=visual.RenderOpen())
            {
                dc.DrawRectangle(new SolidColorBrush(Color.FromRgb(30,30,31)),null,new Rect(0,0,1430,rowHeight*3));
                var labels=new[]{"首页","普通片库","BT 片库"};
                for(int i=0;i<3;i++)
                {
                    var label=new FormattedText(labels[i],System.Globalization.CultureInfo.GetCultureInfo("zh-CN"),
                        FlowDirection.LeftToRight,new Typeface("Microsoft YaHei UI"),15,Brushes.White,1);
                    dc.DrawText(label,new Point(14,i*rowHeight+(rowHeight-label.Height)/2));
                    dc.DrawImage(images[i],new Rect(110,i*rowHeight,1320,images[i].PixelHeight));
                }
            }
            var sheet=new RenderTargetBitmap(1430,rowHeight*3,96,96,PixelFormats.Pbgra32);sheet.Render(visual);
            var encoder=new PngBitmapEncoder();encoder.Frames.Add(BitmapFrame.Create(sheet));
            using var file=File.Open(Path.Combine(output,look+"-header-comparison.png"),FileMode.CreateNew,FileAccess.Write);encoder.Save(file);
        }
        File.WriteAllText(Path.Combine(output,look+"-library-headers.json"),JsonSerializer.Serialize(new{look,checks,details},new JsonSerializerOptions{WriteIndented=true}));
        return checks.Values.All(v=>v);
    }
    // Seek actual WPF timelines without a native window or a running render loop.
    // Use the live track geometry, including asymmetric text widths and margins.
    private static void CheckGlide(string key,Rect start,Rect end,bool horizontal,Dictionary<string,bool> checks)
    {
        double Axis(Rect r)=>horizontal?r.X+r.Width/2:r.Y+r.Height/2;
        double Length(Rect r)=>horizontal?r.Width:r.Height;
        checks[key+"Track"]=!start.IsEmpty && !end.IsEmpty && Axis(end)>Axis(start);
        if(!checks[key+"Track"])return;
        static double Sample(DoubleAnimationBase? a,double value,int ms)
        {
            if(a==null)return value;
            var clock=a.CreateClock();
            clock.Controller!.SeekAlignedToLastTick(TimeSpan.FromMilliseconds(ms),TimeSeekOrigin.BeginTime);
            return clock.CurrentState==ClockState.Stopped?value:a.GetCurrentValue(value,value,clock);
        }
        static Rect Frame(Rect a,Rect b,int time)
        {
            var motion=TabTrack.Slide(a,b);
            var width=b.Width*Sample(motion.Width,1,time);
            var height=b.Height*Sample(motion.Height,1,time);
            return new Rect(b.X+Sample(motion.X,0,time)+(b.Width-width)/2,
                b.Y+Sample(motion.Y,0,time)+(b.Height-height)/2,width,height);
        }
        static bool Close(Rect a,Rect b)=>Math.Abs(a.Left-b.Left)+Math.Abs(a.Top-b.Top)+Math.Abs(a.Width-b.Width)+Math.Abs(a.Height-b.Height)<.01;
        var slide=TabTrack.Slide(start,end);
        checks[key+"OnlyMovingAxis"]=horizontal?slide.Y==null && slide.Height==null:slide.X==null && slide.Width==null;
        var hold=TabTrack.HoldOutline();
        checks[key+"OutlineAfterLanding"]=Sample(hold,1,0)==0 && Sample(hold,1,294)==0 &&
            Sample(hold,1,295)==1 && Close(Frame(start,end,295),end);
        foreach(var direction in new[]{-1,1})
        {
            var incoming=BrowseMotion.TabEntrance(direction,16);
            var m=Sample(incoming,0,78);
            checks[key+"Follow"+direction]=Math.Sign(m)==-direction && Math.Abs(m)<16 &&
                Math.Abs(m)>Math.Abs(Sample(incoming,0,200)) && Sample(incoming,0,295)==0;
        }
        var early=Frame(start,end,52);
        var mid=Frame(start,end,128);
        var late=Frame(start,end,224);
        checks[key+"Progress"]=Close(Frame(start,end,0),start) && Axis(start)<Axis(early) &&
            Axis(early)<Axis(mid) && Axis(mid)<Axis(late) && Axis(late)<Axis(end) && Close(Frame(start,end,300),end);
        checks[key+"Reverse"]=Close(Frame(early,start,0),early) && Axis(Frame(early,start,72))<Axis(early)
            && Close(Frame(early,start,300),start);
        var peak=Frame(start,end,78);
        checks[key+"Flow"]=Length(peak)>Math.Max(Length(start),Length(end)) &&
            Length(peak)<=Math.Max(Length(start),Length(end))+24.01 && Length(late)<Length(peak);
        checks[key+"CrossAxis"]=Math.Abs(horizontal?peak.Height-end.Height:peak.Width-end.Width)<.01;
        checks[key+"NoJump"]=Close(Frame(mid,start,0),mid) && Close(Frame(late,start,0),late);
    }

    // Exercise the production search event handlers with memory-only results.
    // No keyboard injection, timer, Window, network or platform services.
    private void CheckSearchBehavior(Dictionary<string,bool> checks)
    {
        _checkingSearch=_started=true;
        Search.TextChanged+=TermChanged;
        var args=new RoutedEventArgs();
        foreach(var start in new[]{Page.Discover,Page.Library})
        {
            Navigate(start);
            OpenSearch();
            checks[start+"FocusOnly"]=_page==start && !Searching;
            Search.Text="小城";
            checks[start+"Draft"]=_delay.Pending && _page==start && ClearSearch.Visibility==Visibility.Visible;
            RefreshAfterSelection();
            checks[start+"Preview"]=_query=="小城" && _previewing && LibraryHeader==(start==Page.Library);
            SearchClick(Search,args);
            checks[start+"Submit"]=Searching && _query=="小城" && !_previewing;
            Search.Text="大都会";
            RefreshAfterSelection();
            checks[start+"ChangedDraft"]=_query=="大都会" && _previewing;
            ClearQuery(Search,args);
            checks[start+"Clear"]=_page==start && Search.Text=="" && !_delay.Pending;
        }
        Search.Text="普通搜索";
        SearchClick(Search,args);
        _ordinaryText=Search.Text;
        int selected=0;
        var browser=new BtBrowser((f,token)=>Task.FromResult(f.Search(BtTitles,token)),
            Search,new BtBrowseFilter("离线样片"),BuildBtFilters,(_,_)=>selected++,()=>{},(_,_)=>Task.FromResult<BitmapSource?>(null));
        BtWorkspace.Content=browser;
        ShowLibraryLayer(true,true);
        SetQuery(browser.Filter.Query);
        UpdateSearchScope();
        SearchClick(Search,args);
        checks["btSubmitOnly"]=selected==1 && _query=="普通搜索" && BtHeader;
        RefreshAfterSelection();
        checks["btSettings"]=_ordinaryNeedsRefresh && BtHeader && _query=="普通搜索" && Search.Text=="离线样片";
        ClearQuery(Search,args);
        checks["btClear"]=BtHeader && browser.Filter.Query=="" && Search.Text=="" && _ordinaryText=="普通搜索";
        OrdinaryClick(OrdinaryTab,args);
        checks["restoreOrdinary"]=!BtHeader && LibraryHeader && _query=="普通搜索" && Search.Text==_ordinaryText;
        ClearQuery(Search,args);
        checks["returnToLibrary"]=_page==Page.Library && !Searching && !BtHeader;
        Search.TextChanged-=TermChanged;
        browser.Stop();
        _checkingSearch=_started=false;
    }
}
