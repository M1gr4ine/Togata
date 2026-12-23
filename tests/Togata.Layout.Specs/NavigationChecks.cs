using System.Diagnostics;
using System.Text.Json;

namespace Togata.App;

// This fixture replaces providers with a fixed local page. Measure through
// WPF measure/arrange, excluding image IO, rendering and monitor presentation.
public partial class MainWindow
{
    private readonly List<Film> _results=[];
    private bool DeferTiles {get;set;}
    private sealed class ArtProbe
    {
        public bool IsEnabled=>false;
        public void Start() {}
    }
    private readonly ArtProbe _artworkTick=new();
    private readonly DelayProbe _resize=new();
    private static void StopCatalog() {}
    private static void FocusBrowse() {}
    private static void BuildSettings() => throw new NotSupportedException();
    private Film[] _fixturePage=[];
    private void BuildList()
    {
        if(_page is Page.Saved or Page.History)
        {
            RenderMovies(_fixturePage,false);
            return;
        }
        if(_page!=Page.Library)throw new NotSupportedException();
        CinemaFilters.Visibility=Visibility.Visible;
        CinemaPage();
        ListSubtitle.Text="离线片库";
        RenderMovies(_fixturePage,false);
    }

    internal bool CheckPageChanges(string look,string output)
    {
        InitializeComponent();
        UseLook(look,false);
        _desk.Pictures.CacheArt=true;
        _fixturePage=Enumerable.Range(0,36).Select(i=>_desk.Films[i%16] with
        {
            Id="local-"+i,Title="本地片目 "+i,Origin=Origin.Community
        }).ToArray();
        var checks=new Dictionary<string,bool>();
        var size=new Size(1320,850);
        void Layout(){Measure(size);Arrange(new Rect(size));UpdateLayout();}
        Layout();
        var home=new List<double>();var library=new List<double>();
        var bytes=new List<long>();
        var previousTiles=new HashSet<FilmTile>();
        int retained=0;
        for(int i=0;i<12;i++)
        {
            foreach(var page in new[]{Page.Discover,Page.Library})
            {
                long before=GC.GetAllocatedBytesForCurrentThread();
                var start=Stopwatch.GetTimestamp();
                VisitFixturePage(page);
                Layout();
                var elapsed=Stopwatch.GetElapsedTime(start).TotalMilliseconds;
                if(i>=2)
                {
                    (page==Page.Discover?home:library).Add(elapsed);
                    bytes.Add(GC.GetAllocatedBytesForCurrentThread()-before);
                }
                if(page==Page.Library)
                {
                    var current=Movies.Children.OfType<FilmTile>().ToHashSet();
                    retained=current.Count(previousTiles.Contains);
                    previousTiles=current;
                    checks["library"+i]=current.Count==36 && ListPage.Visibility==Visibility.Visible &&
                        Shelves.Visibility==Visibility.Collapsed && CinemaFilters.Visibility==Visibility.Visible;
                }
                else checks["home"+i]=Shelves.Visibility==Visibility.Visible &&
                    ListPage.Visibility==Visibility.Collapsed && _shelves.Count>0;
            }
        }
        checks["sameCards"]=retained==36;
        // Returning via a third tab used to discard the previous list stamp.
        // Use distinct IDs to detect stale bindings on any of the four tabs.
        var circuit=new List<double>();
        var circuitBytes=new List<long>();
        var libraryFilms=_fixturePage;
        var savedFilms=libraryFilms.Select(f=>f with {Id="saved-"+f.Id}).ToArray();
        var historyFilms=libraryFilms.Select(f=>f with {Id="history-"+f.Id}).ToArray();
        for(int i=0;i<10;i++)
        {
            foreach(var page in new[]{Page.Saved,Page.History,Page.Discover,Page.Library})
            {
                _fixturePage=page switch { Page.Saved=>savedFilms,Page.History=>historyFilms,_=>libraryFilms };
                long before=GC.GetAllocatedBytesForCurrentThread();
                long start=Stopwatch.GetTimestamp();
                VisitFixturePage(page);
                Layout();
                if(i>=2)
                {
                    circuit.Add(Stopwatch.GetElapsedTime(start).TotalMilliseconds);
                    circuitBytes.Add(GC.GetAllocatedBytesForCurrentThread()-before);
                }
                if(page!=Page.Discover)
                    checks[page+"Circuit"+i]=ListedMovies.SequenceEqual(_fixturePage) &&
                        (CinemaFilters.Visibility==Visibility.Visible)==(page==Page.Library);
            }
        }
        var originalCard=(FilmTile)Movies.Children[0];
        var originalWidth=originalCard.Width;
        VisitFixturePage(Page.Discover);
        size=new(1060,720);
        Layout();
        VisitFixturePage(Page.Library);Layout();
        checks["resizeWhileHidden"]=originalCard==Movies.Children[0] && originalCard.Width!=originalWidth &&
            originalCard.Width==TileWidth(Columns(false));
        VisitFixturePage(Page.Discover);
        size=new(1320,850);
        Layout();
        VisitFixturePage(Page.Library);Layout();
        checks["restoreWhileHidden"]=originalCard.Width==originalWidth;

        var originalColor=((SolidColorBrush)SideRail.Background).Color;
        var originalMark=LibraryTrack.CurrentBounds;
        UseLook(look=="editorial"?"editorial-light":"editorial",false);
        BuildNavigation();SelectLibraryTab(false);Layout();
        checks["paletteInPlace"]=SideRail.Background is SolidColorBrush rail && rail.Color!=originalColor &&
            originalCard==Movies.Children[0] && originalMark==LibraryTrack.CurrentBounds;
        UseLook(look,false);BuildNavigation();SelectLibraryTab(false);Layout();
        checks["paletteRestored"]=SideRail.Background is SolidColorBrush restored && restored.Color==originalColor &&
            ListedMovies.SequenceEqual(_fixturePage);
        // Bind a different page with the production deferred path. Count and
        // identity remain available before the offscreen templates exist.
        Movies.Children.Clear();
        DeferTiles=true;
        RenderMovies(_fixturePage,false);
        Layout();
        checks["deferred"]=Movies.Children.OfType<FilmTile>().Count()==Columns(false) &&
            ListedMovies.SequenceEqual(_fixturePage);
        double reserved=Movies.ActualHeight;
        ShowLibraryLayer(true,true);
        Layout();
        ShowLibraryLayer(true,false);
        Layout();
        checks["btRoundTrip"]=Movies==LibraryMovies && !BtHeader && ListedMovies.SequenceEqual(_fixturePage);
        int count=Movies.Children.OfType<FilmTile>().Count();
        bool more=FillRange(Movies,0,620,2);
        Layout();
        checks["firstBatch"]=more && Movies.Children.OfType<FilmTile>().Count()==count+2;
        for(int j=0;j<22 && FillRange(Movies,630-reserved,630,2);j++)Layout();
        Layout();
        checks["jumpToEnd"]=Movies.Children[35] is FilmTile last && last.Movie==_fixturePage[35];

        for(int i=0;i<Movies.Children.Count;i++)
            if(Movies.Children[i] is PendingTile)RealizeCard(i,TileWidth(Columns(false)),false);
        Layout();
        checks["rowHeight"]=Math.Abs(Movies.ActualHeight-reserved)<1 && ListedMovies.SequenceEqual(_fixturePage);
        DeferTiles=false;
        VisitFixturePage(Page.Discover);Layout();
        _fixturePage[0]=_fixturePage[0] with {Title="变更后的电影"};
        _desk.BrowseRevision++;
        VisitFixturePage(Page.Library);Layout();
        checks["profileChanged"]=ListedMovies.First().Title=="变更后的电影";
        VisitFixturePage(Page.Discover);Layout();
        _fixturePage[0]=_fixturePage[0] with {Title="画质更新"};
        _desk.Grades.Clear();
        VisitFixturePage(Page.Library);Layout();
        checks["gradesChanged"]=ListedMovies.First().Title=="画质更新";
        VisitFixturePage(Page.Discover);Layout();
        _fixturePage[0]=_fixturePage[0] with {Title="翻页后的电影"};
        _pageNumber++;
        VisitFixturePage(Page.Library);Layout();
        checks["pageChanged"]=ListedMovies.First().Title=="翻页后的电影";
        var libraryPanel=Movies;
        DeferTiles=true;
        var original=_fixturePage;
        _fixturePage=Enumerable.Range(0,145).Select(i=>original[i%36] with { Id="history-"+i }).ToArray();
        foreach(var target in new[]{Page.History,Page.Saved})
        {
            VisitFixturePage(target);Layout();
            var before=Movies.ActualHeight;
            for(int j=0;j<28 && FillRange(Movies,600-before,600,2);j++)Layout();
            Layout();
            checks[target+"Tail"]=Movies.Children[144] is FilmTile && Movies.Children[0] is PendingTile
                && ListedMovies.SequenceEqual(_fixturePage);
            for(int j=0;j<28 && FillRange(Movies,0,600,2);j++)Layout();
            Layout();
            checks[target+"Head"]=Movies.Children[0] is FilmTile && Movies.Children[144] is PendingTile
                && Math.Abs(Movies.ActualHeight-before)<1 && ListedMovies.SequenceEqual(_fixturePage);
        }
        _fixturePage=original;
        DeferTiles=false;
        VisitFixturePage(Page.Library);Layout();
        checks["isolatedPanels"]=Movies==libraryPanel && ListedMovies.SequenceEqual(original);
        CheckHeaderScroll(look,output,checks);
        static double Median(List<double> samples)=>Math.Round(samples.Order().ElementAt(samples.Count/2),3);
        var report=new{look,checks,retained,homeMs=Median(home),libraryMs=Median(library),
            allocatedKiB=Math.Round(bytes.Average()/1024,1),home,library,circuitMs=Median(circuit),
            circuitKiB=Math.Round(circuitBytes.Average()/1024,1),circuit};
        File.WriteAllText(Path.Combine(output,look+"-navigation.json"),JsonSerializer.Serialize(report));
        return checks.Values.All(c=>c);
    }

    private void CheckHeaderScroll(string look,string output,Dictionary<string,bool> checks)
    {
        // Use the reported Chinese title with a local fixture image and two
        // description lines. Measure the text itself, not the position of a clip.
        _started=true;
        VisitFixturePage(Page.Discover);
        var picks=JsonSerializer.Deserialize<Film[]>(File.ReadAllBytes(Path.Combine(App.ContentPath,"forma-films.json")),JsonSerializerOptions.Web)!;
        _focus.Clear();_focus.AddRange(picks.Select(MovieDesk.WithKeys));_heroIndex=0;
        _focus[0]=_focus[0] with {Title="流浪地球2",OriginalTitle="流浪地球2",Director="郭帆",Year=2023,
            DurationSeconds=173*60,Genres=["科幻","冒险"],
            Description="为了让地球离开太阳系，有人要在月球引爆核弹，有人要重启全球互联网。"};
        UpdateHero();
        var title=HeroTitle;
        Rect Box(FrameworkElement element)=>element.TransformToAncestor(this).TransformBounds(new Rect(element.RenderSize));
        bool Whole(FrameworkElement line)
        {
            if(!Shown(line))return true;
            var bounds=Box(line);
            if(line.Opacity<=0 || bounds.Top<Box(Masthead).Bottom-.5)return false;
            for(var v=VisualTreeHelper.GetParent(line);v is FrameworkElement parent && v!=Body;v=VisualTreeHelper.GetParent(v))
            {
                if(parent.Clip==null && !parent.ClipToBounds)continue;
                Rect area=parent.Clip==null?Box(parent):parent.TransformToAncestor(this).TransformBounds(parent.Clip.Bounds);
                if(bounds.Top<area.Top-.5 || bounds.Bottom>area.Bottom+.5)return false;
            }
            return true;
        }
        Shelves.Children.Add(new Border{Height=1350});
        foreach(var (width,height) in new[]{(905,590),(1320,850)})
        {
            var size=new Size(width,height);
            void Layout(){Measure(size);Arrange(new Rect(size));UpdateLayout();}
            for(int pass=0;pass<3;pass++){Layout();ArrangeCover();Shelves.Margin=new Thickness(Gutter,0,Gutter,0);}
            Layout();
            var searchOrigin=SearchBox.TranslatePoint(new Point(),this);
            double section=VisualTreeHelper.GetOffset(Shelves).Y;
            var start=Box(title);
            bool captured=false;
            int step=0;
            foreach(int offset in new[]{0,9,10,12,48,146,170,188,212,(int)section+80,146,0})
            {
                CanvasScroll.ScrollToVerticalOffset(offset);
                Layout();Layout();
                string key="scroll"+width+"_"+step+++"_"+offset;
                checks[key+"Offset"]=Math.Abs(CanvasScroll.VerticalOffset-offset)<1;
                checks[key+"Bar"]=Masthead.Background is SolidColorBrush {Color.A:0} &&
                    SearchBox.TranslatePoint(new Point(),this)==searchOrigin;
                double edge=Masthead.ActualHeight+offset;
                checks[key+"Cover"]=Grid.GetRow(CanvasScroll)==0 && Hero.Clip==null &&
                    HeroImage.Source is BitmapSource {PixelWidth:>0} && Math.Abs(Box(Hero).Right-width)<.5;
                checks[key+"Shelf"]=edge<=section?Shelves.Clip==null:
                    Shelves.Clip is RectangleGeometry crop && Math.Abs(crop.Rect.Top+section-edge)<1;
                checks[key+"Whole"]=Whole(title) && title.Text=="流浪地球2";
                if(offset==0 || width==1320 && offset==146)
                    checks[key+"Readable"]=Shown(title) && title.Opacity==1 && (offset!=0 || Box(title)==start);
                if(width==1320 && offset==146 && !captured)
                {
                    captured=true;
                    var bmp=new RenderTargetBitmap(width,485,96,96,PixelFormats.Pbgra32);
                    bmp.Render(this);
                    var png=new PngBitmapEncoder();png.Frames.Add(BitmapFrame.Create(bmp));
                    using var file=File.Create(Path.Combine(output,look+"-scroll.png"));
                    png.Save(file);
                }
            }

            bool complete=true,hidden=false,faded=false,rowsIntact=true;
            FrameworkElement[] lines=[.._homeRows,.._coverCopy?.Children.Cast<FrameworkElement>()??[]];
            for(int offset=0;offset<section;offset+=2)
            {
                CanvasScroll.ScrollToVerticalOffset(offset);Layout();Layout();
                complete&=Whole(title);
                hidden|=!Shown(title);
                faded|=title.Opacity is >0 and <1;
                rowsIntact&=lines.All(Whole);
            }
            checks["allTitlePositions"+width]=complete && hidden && faded;
            checks["allRows"+width]=rowsIntact;
            // Cycle a poster with different text metrics without moving the
            // viewer. Hidden items must not stick when the original returns.
            CanvasScroll.ScrollToVerticalOffset(146);Layout();Layout();
            _heroIndex=1;UpdateHero();Layout();Layout();
            checks["newMovie"+width]=Whole(title) && lines.All(Whole);
            _heroIndex=0;UpdateHero();Layout();Layout();
            checks["originalMovie"+width]=Whole(title) && lines.All(Whole) &&
                (width!=1320 || Shown(title) && title.Opacity==1);
            CanvasScroll.ScrollToTop();Layout();Layout();
            checks["restored"+width]=Box(title)==start && Shown(title) && title.Opacity==1;
        }
        _started=false;
    }
}
