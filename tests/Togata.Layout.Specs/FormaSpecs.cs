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
                Grid.SetRow(CanvasScroll,!library && FullBleed?0:2);
                Grid.SetRowSpan(CanvasScroll,!library && FullBleed?3:1);
                ShowLibraryLayer(library,bt);BuildNavigation();
                for(int i=0;i<4;i++){Layout();ArrangeCover();}
                Layout();
                bool top=look is "dusk" or "poster";
                var emblem=top?TitleEmblem:(Image)AvatarBack.Child;
                checks["emblem"+w+scene]=Shown(emblem) && emblem.Source is BitmapSource {PixelWidth:>0} &&
                    ReferenceEquals(TitleEmblem.Source,((Image)AvatarBack.Child).Source) &&
                    Shown(TitleEmblem)==top && Shown(SideRail)!=top && Bounds(emblem).Width>0 &&
                    Bounds(emblem).Right<=Bounds(SearchBox).Left &&
                    (!top || Bounds(TitleEmblem).Right<=Bounds(FormaLogo).Left &&
                    Bounds(FormaLogo).Right<=Bounds(TopNavHost).Left);
                var track=look is "dusk" or "poster"?TopTrack:RailTrack;
                var strip=track==RailTrack?RailTabs:TopNav;
                var first=(Button)strip.Children[0];
                if(scene==0)
                {
                    homeButton=first;
                    homeMark=track.CurrentBounds;
                }
                else if(scene==1)
                {
                    checks["retainsNav"+w]=ReferenceEquals(homeButton,first);
                    CheckGlide("nav"+w,homeMark,track.CurrentBounds,track==TopTrack,checks);
                    ordinaryMark=LibraryTrack.CurrentBounds;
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
        static double Sample(DoubleAnimationBase a,double value,int ms)
        {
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

    internal bool WriteFormaLayout(string look,string output)
    {
        InitializeComponent();
        UseLook(look,false);
        Grid.SetRow(CanvasScroll,FullBleed?0:2);
        Grid.SetRowSpan(CanvasScroll,FullBleed?3:1);
        var picks=JsonSerializer.Deserialize<Film[]>(File.ReadAllBytes(Path.Combine(App.ContentPath,"forma-films.json")),JsonSerializerOptions.Web) ?? [];
        if(picks.Length!=3 || picks.Any(f=>!Artwork.Known(f.Poster)||!Artwork.Known(f.Backdrop)||
           f.Sources.Any(s=>s.Url.Length!=0)||f.Website.Length!=0||f.Subtitles.Length!=0))
            throw new InvalidDataException("Unexpected feature fixture");
        picks=picks.Select(MovieDesk.WithKeys).ToArray();
        RefreshPicks();
        _focus.Clear();_focus.AddRange(picks);_heroIndex=0;
        BuildNavigation();UpdateHero();BuildShelves();
        var checks=new Dictionary<string,bool>();
        var headers=new List<object>();
        var sizes=new[]{(905,590),(1320,850),(1440,900)};
        foreach(var (w,h) in sizes)
        {
            var size=new Size(w,h);
            void Layout(){ Measure(size);Arrange(new Rect(size));UpdateLayout(); }
            for(int pass=0;pass<3;pass++)
            {
                Layout();ArrangeCover();
                FormaHome.Margin=new Thickness(Look=="dusk"?0:Gutter,0,Look=="dusk"?0:Gutter,0);
                Shelves.Margin=new Thickness(Gutter,0,Gutter,0);
                foreach(var (panel,wide,films) in _shelves)FillShelf(panel,wide,films);
            }
            foreach(var (panel,_,_) in _shelves)
                foreach(var tile in panel.Children.OfType<FilmTile>())tile.BindOfflinePicture();
            Layout();
            Rect Bounds(FrameworkElement element)=>element.TransformToAncestor(this).TransformBounds(new Rect(element.RenderSize));
            var buttons=FindVisuals<Button>(Masthead).Where(b=>Shown(b) && b.ActualWidth>0 && b.ActualHeight>0).ToArray();
            var header=new Rect(size);
            bool Overlap(Rect a,Rect b)=>a.Left<b.Right-.5 && a.Right>b.Left+.5 && a.Top<b.Bottom-.5 && a.Bottom>b.Top+.5;
            var headerChecks=buttons.Length>=5 && buttons.All(b=>header.Contains(Bounds(b)) &&
                buttons.All(other=>ReferenceEquals(other,b)||!Overlap(Bounds(other),Bounds(b))));
            checks["header"+w]=headerChecks;
            headers.Add(new { w, buttons=buttons.Select(b=>new {name=AutomationProperties.GetName(b),box=Bounds(b).ToString(),
                overlaps=buttons.Where(other=>!ReferenceEquals(other,b)&&Overlap(Bounds(other),Bounds(b))).Select(AutomationProperties.GetName).ToArray()}).ToArray() });
            checks["artwork"+w]=HeroImage.Source is BitmapSource { PixelWidth: >0 } && FormaHome.Visibility==Visibility.Visible;
            var homeButtons=FindVisuals<Button>(FormaHome).Where(b=>Shown(b) && b.ActualWidth>0 && b.ActualHeight>0).ToArray();
            checks["homeButtons"+w]=homeButtons.Length>=3 && homeButtons.Any(b=>AutomationProperties.GetName(b) is "立即播放" or "继续播放");
            if(look=="weekend")
            {
                checks["randomVisible"+w]=homeButtons.Any(b=>AutomationProperties.GetName(b)=="随机放映" &&
                    Bounds(b).Width>=44 && Bounds(b).Height>=38 && header.Contains(Bounds(b)));
                checks["savedEmpty"+w]=_weekendSavedCount?.Text=="0 部影片";
            }
            var bitmap=new RenderTargetBitmap(w,h,96,96,PixelFormats.Pbgra32);
            bitmap.Render(this);
            var png=new PngBitmapEncoder();png.Frames.Add(BitmapFrame.Create(bitmap));
            using var file=File.Open(Path.Combine(output,look+"-"+w+(look=="weekend" && w==1440?"-empty":"")+".png"),FileMode.CreateNew,FileAccess.Write);
            png.Save(file);
        }

        var navRandom=FindVisuals<Button>(look=="weekend"?RailTabs:TopNav)
            .FirstOrDefault(b=>AutomationProperties.GetName(b)=="随机放映" && Shown(b));
        int beforeDraw=_drawClicks;
        if(navRandom!=null)navRandom.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        checks["navRandomAction"]=navRandom!=null && _drawClicks==beforeDraw+1;
        if(look=="weekend")
        {
            beforeDraw=_drawClicks;
            var random=FindVisuals<Button>(FormaHome).SingleOrDefault(b=>AutomationProperties.GetName(b)=="随机放映");
            if(random!=null)random.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            checks["randomAction"]=_drawClicks==beforeDraw+1;
            ToggleSaved(HeroMovie);UpdateWeekendHero();
            checks["savedAction"]=P.IsSaved(HeroMovie) && _weekendSavedCount?.Text=="1 部影片" &&
                _weekendSavedCollage?.Children.Count==1;
            // A detached visual never raises Loaded. Populate the single local
            // thumbnail explicitly to preview the successful saved state.
            if(_weekendSavedCollage?.Children.OfType<Border>().FirstOrDefault() is { } poster)
                poster.Background=new ImageBrush(_desk.Pictures.Read(HeroMovie.Poster,220)){Stretch=Stretch.UniformToFill};
            var size=new Size(1320,850);
            Measure(size);Arrange(new Rect(size));UpdateLayout();
            var bitmap=new RenderTargetBitmap(1320,850,96,96,PixelFormats.Pbgra32);
            bitmap.Render(this);
            var png=new PngBitmapEncoder();png.Frames.Add(BitmapFrame.Create(bitmap));
            using var file=File.Open(Path.Combine(output,look+"-saved.png"),FileMode.CreateNew,FileAccess.Write);
            png.Save(file);
        }
        if(look=="weekend")
        {
            P.Watchlist.Clear();P.Watchlist.AddRange(picks);
            P.History.Clear();
            foreach(var film in picks)
            {
                var watchable=film with {DurationSeconds=1800};
                P.History.Add(new Progress(watchable,420,1800,DateTimeOffset.Now));
            }
            BuildWeekendHome();
            var size=new Size(1440,900);
            for(int pass=0;pass<3;pass++) {Measure(size);Arrange(new Rect(size));UpdateLayout();ArrangeCover();}
            Measure(size);Arrange(new Rect(size));UpdateLayout();
            var savedCards=_weekendSavedCollage!.Children.OfType<Border>().ToArray();
            var savedFilms=Filtered(P.Watchlist).Take(3).Reverse().ToArray();
            for(int i=0;i<Math.Min(savedCards.Length,savedFilms.Length);i++)
                savedCards[i].Background=new ImageBrush(_desk.Pictures.Read(savedFilms[i].Poster,220)){Stretch=Stretch.UniformToFill};
            var historyButtons=FindVisuals<Button>(_weekendBottom!).Where(b=>AutomationProperties.GetName(b).StartsWith("继续播放 ",StringComparison.Ordinal)).ToArray();
            for(int i=0;i<Math.Min(historyButtons.Length,P.History.Count);i++)
            {
                var thumb=FindVisuals<Border>(historyButtons[i]).FirstOrDefault(b=>b.Width==80 && b.Height==52);
                if(thumb!=null)thumb.Background=new ImageBrush(_desk.Pictures.Read(P.History[i].Movie.Backdrop,400)){Stretch=Stretch.UniformToFill};
            }
            checks["populatedHistory"]=historyButtons.Length==3;
            checks["populatedWatchlist"]=_weekendSavedCount?.Text=="3 部影片" && savedCards.Length==3;
            Measure(size);Arrange(new Rect(size));UpdateLayout();
            var bitmap=new RenderTargetBitmap(1440,900,96,96,PixelFormats.Pbgra32);bitmap.Render(this);
            var png=new PngBitmapEncoder();png.Frames.Add(BitmapFrame.Create(bitmap));
            using var file=File.Open(Path.Combine(output,"weekend-1440.png"),FileMode.CreateNew,FileAccess.Write);png.Save(file);
        }
        RunBtBrowserChecks(checks,output,look,_desk.Films.ToArray());
        checks["noWindow"]=Application.Current.Windows.Count==0 && PresentationSource.FromVisual(this)==null;
        File.WriteAllText(Path.Combine(output,look+"-forma.json"),JsonSerializer.Serialize(new{look,checks,headers},new JsonSerializerOptions{WriteIndented=true}));
        return checks.Values.All(v=>v);
    }
}
