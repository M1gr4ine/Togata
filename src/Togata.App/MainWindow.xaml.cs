using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows.Interop;
using System.Windows.Automation;
using System.Windows.Media.Animation;
using Microsoft.Win32;

namespace Togata.App;

public partial class MainWindow : Window
{
    private enum Page { Discover, Library, Saved, History, Results, Options }
    private readonly MovieDesk _desk = new();
    private Profile P => _desk.Profile;
    private Page _page;
    private readonly List<Film> _focus;
    private int _heroIndex;
    private Film HeroMovie => _focus.Count>0 ? _focus[_heroIndex] : new Film {Title="Togata"};
    private readonly DispatcherTimer _resize = new() { Interval = TimeSpan.FromMilliseconds(95) };
    private readonly DispatcherTimer _delay = new() { Interval = TimeSpan.FromMilliseconds(200) };
    private readonly DispatcherTimer _toast = new() { Interval = TimeSpan.FromSeconds(3) };
    private readonly List<(WrapPanel Panel, bool Wide, Film[] Films)> _shelves = [];
    private readonly List<Film> _results = [];
    private string _query = "";
    private bool _changing, _started, _leaving, _canClose, _full, _queryBusy;
    private string _filter = "全部";
    private int _searchCount, _searchDone;
    private CancellationTokenSource? _find;
    private Film? _detail;
    private long _lastHover;
    private bool InPlayer => Player.Visibility == Visibility.Visible;
    internal bool Searching => _page == Page.Results;
    private double UsableWidth => Math.Max(584,Body.ActualWidth-2*Gutter+16);
    private double Gutter => Look switch
    {
        "dusk" => Body.ActualWidth>=1210?54:32,
        "poster" => Body.ActualWidth>=1210?46:28,
        "weekend" => Body.ActualWidth>=1210?38:24,
        "material" => 26,
        _ => Body.ActualWidth>=1210?36:28
    };
    private int Columns(bool wide) => Math.Clamp((int)(UsableWidth / (wide ? 288 : Look=="poster"?165:Material?180:190)),wide?2:4,wide?6:10);

    public MainWindow()
    {
        InitializeComponent();
        LocationChanged+=(_,_)=>{ if (_full && WindowState==WindowState.Normal) QueueFullscreenFit(); };
        if (App.BackgroundCheck)
        {
            ShowActivated=false;
            ShowInTaskbar=false;
            P.Muted=true;
            P.Volume=0;
            Activated+=(_,_)=>App.Log($"unexpected activation during background check active={IsActive}");
            Deactivated+=(_,_)=>App.Log($"background deactivated active={IsActive}");
            ContentRendered+=(_,_)=>{SendTestWindowBehind(); App.Log($"first content rendered active={IsActive}");};
            App.Log($"background check pid={Environment.ProcessId} local={DateTimeOffset.Now:O} active={IsActive}");
        }
        var area = SystemParameters.WorkArea;
        Width = Math.Min(Width, Math.Max(MinWidth, area.Width - 70));
        Height = Math.Min(Height, Math.Max(MinHeight, area.Height - 52));
        UseLook(P.Appearance,false);
        _focus=[];
        RefreshPicks();
        _choose.Tick+=(_,_)=>{ _choose.Stop(); PresentVerified(true); };
        _artworkTick.Tick+=(_,_)=>{_artworkTick.Stop(); ShowVisibleArt();};
        _resultTick.Tick+=(_,_)=>FlushResults();
        Resolving.IsVisibleChanged+=(_,_)=>MatchPulse.BeginAnimation(TranslateTransform.XProperty,Resolving.IsVisible?
            new DoubleAnimation(-60,176,TimeSpan.FromMilliseconds(980)) { RepeatBehavior=RepeatBehavior.Forever }:null);
        _desk.Message += Toast;
        _toast.Tick += (_,_) => { Notice.Visibility=Visibility.Collapsed; _toast.Stop(); };
        _resize.Tick += (_,_) => { _resize.Stop(); LayoutPage(); };
        _delay.Tick += (_,_) =>
        {
            _delay.Stop();
            var q = Search.Text.Trim();
            if (!BtHeader && FilmSearch.IsSearchTerm(q) && !InPlayer && !Resolving.IsVisible && !Shade.IsVisible)
                BeginSearch(q,false,preview:true);
        };
        Player.Initialize(_desk, this);
        Player.Return += LeaveMovie;
        Player.SearchAgain += q => { LeaveMovie(); Submit(q); };
    }

    private void Ready(object sender, RoutedEventArgs e)
    {
        _started = true;
        Navigate(Page.Discover);
        LayoutPage();
        if (P.SelectedSites==null) ChooseSources();
        if (_desk.Store.Warning != null) Toast(_desk.Store.Warning);
        Dispatcher.BeginInvoke(DispatcherPriority.ApplicationIdle, new Action(() =>
        {
            App.Log("browse ready");
            if (!_leaving) Player.Prepare();
        }));
    }

    private void WindowReady(object? sender, EventArgs e)
    {
        if (App.BackgroundCheck) ProtectTestWindow();
        else HwndSource.FromHwnd(new WindowInteropHelper(this).Handle)?.AddHook(FullscreenDisplayChanged);
        try
        {
            int yes = 1;
            DwmSetWindowAttribute(new WindowInteropHelper(this).Handle, 20, ref yes, sizeof(int));
        }
        catch (DllNotFoundException) { }
    }
    [DllImport("dwmapi.dll")] private static extern int DwmSetWindowAttribute(nint hwnd, int key, ref int value, int length);

    internal void Toast(string text)
    {
        if (InPlayer) { Player.InfoMessage(text); return; }
        NoticeText.Text=text;
        Notice.Visibility=Visibility.Visible;
        BrowseMotion.Reveal(Notice,dy:10,milliseconds:195);
        _toast.Stop(); _toast.Start();
    }

    private static Brush BrushOf(string name) => Application.Current.MainWindow is MainWindow w && w.Browse!=null
        ? (Brush)w.Browse.FindResource(name) : (Brush)Application.Current.FindResource(name);
    private static Button ActionButton(string text, Action action, string? style = null)
    {
        var button = new Button { Content = text };
        if (style != null) button.Style = (Style)Application.Current.FindResource(style);
        button.Click += (_,_) => action();
        return button;
    }

    private static TextBlock Label(string text, string? style = null, bool wrap = false)
    {
        var t = new TextBlock { Text = text };
        if (style != null) t.Style = (Style)Application.Current.FindResource(style);
        if (wrap) { t.TextWrapping=TextWrapping.Wrap; t.LineHeight=23; }
        return t;
    }

    private void HomeClick(object sender, RoutedEventArgs e) => Navigate(Page.Discover);
    private void LibraryClick(object sender, RoutedEventArgs e) => SelectChannel(sender,e);
    private void SavedClick(object sender, RoutedEventArgs e) => Navigate(Page.Saved);
    private void HistoryClick(object sender, RoutedEventArgs e) => Navigate(Page.History);
    private void SettingsClick(object sender, RoutedEventArgs e) => Navigate(Page.Options);
    private void OpenClick(object sender, RoutedEventArgs e) => OpenPanel();
    private void ShowCollection(string filter)
    {
        if(P.QualityLocked && QualityPolicy.ShelfGrade(filter) is { } grade && grade!=P.Quality)
        {
            P.Quality=grade;
            _desk.CancelWarm();
            _desk.Save();
        }
        _channel=filter=="本机与片单"?"本机":"典藏";
        _filter=filter;
        _group="全部类型";_area="不限地区";_era="不限年代";_order="默认顺序";_filterPanel="";
        _pageNumber=1;
        Navigate(Page.Library);
    }

    private void Navigate(Page page,bool openBt=false)
    {
        var from=_page;
        bool wasBt=BtHeader;
        _delay.Stop();
        StopSearch();
        AbortMatch();
        StopCatalog();
        HideDrawer();
        ChangePage(page,openBt);
        if (page!=Page.Results)
        {
            SetQuery("");
            _query="";
            _results.Clear();
        }
        bool cover=page==Page.Discover && FullBleed;
        Grid.SetRow(CanvasScroll,cover?0:2);
        Grid.SetRowSpan(CanvasScroll,cover?3:1);
        BuildNavigation();
        SelectMovieSurface(from,openBt);
        CanvasScroll.ScrollToTop();
        if(page!=Page.Results) FocusBrowse();
        ShowBrowsePage(from,openBt);
        if(from!=page)
        {
            int direction=page.CompareTo(from);
            var content=openBt?(FrameworkElement)BtWorkspace:CanvasScroll;
            if(page==Page.Results || from==Page.Results)
                BrowseMotion.Reveal(content,dy:9,milliseconds:185);
            else if(Look is "dusk" or "poster")
                BrowseMotion.Reveal(content,dx:direction*22,milliseconds:255);
            else
                BrowseMotion.Reveal(content,dy:direction*16,milliseconds:245);
            if(page==Page.Library)BrowseMotion.Reveal(LibraryModes,dy:-9);
        }
        else if(page==Page.Library && !wasBt && !openBt)
            BrowseMotion.Reveal(CanvasScroll,dy:10,milliseconds:195);
    }

    private static bool DeferTiles=>!App.BackgroundCheck;

    private void BodyChanged(object sender, SizeChangedEventArgs e)
    {
        if (!_started || !e.WidthChanged) return;
        _resize.Stop(); _resize.Start();
    }

    private void CanvasScrollChanged(object sender, ScrollChangedEventArgs e)
    {
        if (!_started) return;
        if(_page==Page.Discover)UpdateHomeScroll();
        if (e.VerticalChange!=0 || e.ViewportHeightChange!=0)
        {
            if (!_artworkTick.IsEnabled) _artworkTick.Start();
        }
        if (e.ViewportHeightChange == 0) return;
        _resize.Stop(); _resize.Start();
    }

    private void LayoutPage()
    {
        if (!_started || InPlayer || Body.ActualWidth < 1) return;
        ArrangeCover();
        Shelves.Margin=new(Gutter,0,Gutter,0);
        ListPage.Margin=new(Gutter,_page==Page.Library?0:Material?10:22,Gutter,0);
        SettingsPage.Margin=new(Gutter,21,Gutter,0);
        SettingsPage.Width=Math.Min(SettingsPage.MaxWidth, Math.Max(1,Body.ActualWidth-2*Gutter));
        if(_page==Page.Discover)
        {
            foreach(var (panel,wide,films) in _shelves)
                if(panel.MinHeight==0)FillShelf(panel,wide,films);
        }
        else if(ListPage.Visibility==Visibility.Visible)LayoutMovies();
        if (!_artworkTick.IsEnabled) _artworkTick.Start();
    }
    private readonly DispatcherTimer _artworkTick=new(DispatcherPriority.Background){Interval=TimeSpan.FromMilliseconds(48)};
    private void ShowVisibleArt()
    {
        if (_leaving || InPlayer) return;
        if(BtHeader)return;
        if(_page==Page.Discover)
        {
            foreach(var (panel,wide,films) in _shelves)
            {
                var top=panel.TranslatePoint(new Point(),CanvasScroll).Y;
                if(panel.MinHeight>0 && top<CanvasScroll.ActualHeight+440 && top+panel.MinHeight> -340)
                    QueueShelf(panel,wide,films);
                foreach(FilmTile tile in panel.Children)tile.LoadAt(top,CanvasScroll.ActualHeight);
            }
        }
        else if(ListPage.Visibility==Visibility.Visible && FillViewport(2))ScheduleViewport();
    }

    private void RefreshPicks()
    {
        string? old=_focus.Count>0?_focus[_heroIndex].Id:null;
        _focus.Clear();
        if (P.QualityLocked)
        {
            _focus.AddRange(Filtered(GradeMovies(P.Quality).Concat(P.Imports)).Where(f=>f.Id is not ("recent:world-dominion" or "recent:ia-emesis-blue"))
                .OrderByDescending(f=>f.Backdrop.Length>0).ThenByDescending(f=>f.HasAudio)
                .ThenByDescending(f=>f.Subtitles.Length>0).DistinctBy(f=>f.Identity).Take(5));
            _heroIndex=Math.Max(0,_focus.FindIndex(x=>x.Id==old));
            return;
        }
        if(HasFeatures)
        {
            foreach(var t in new[]{"流浪地球2","星际穿越","花样年华","千与千寻"})
                if (_desk.Features.FirstOrDefault(f=>f.Title==t && f.Backdrop.Length>0) is { } f) _focus.Add(f);
        }
        foreach(var f in _desk.ForeignFilms.Concat(_desk.PublicFilms.Where(f=>f.HasAudio && f.Subtitles.Length>0))
                    .Concat(_desk.PublicFilms).Where(f=>f.Id is not ("recent:world-dominion" or "recent:ia-emesis-blue")).DistinctBy(f=>f.Identity))
        {
            if (_focus.Count>=5) break;
            if (_focus.All(x=>x.Identity!=f.Identity)) _focus.Add(f);
        }
        _heroIndex=Math.Max(0,_focus.FindIndex(x=>x.Id==old));
    }

    private string? _loadedHero;
    private void ResumeHome()
    {
        if(_focus.Count!=0 && (_loadedHero!=HeroMovie.Id || HeroImage.Source==null))UpdateHero();
        ArrangeCover();
    }

    private async void UpdateHero()
    {
        AbortMatch();
        HeroFrame.Visibility=Visible(_focus.Count>0 && !Forma);
        if (_focus.Count==0) { HeroImage.Source=PreviousHero.Source=null; HeroDots.Children.Clear(); return; }
        var f=HeroMovie;
        HeroNo.Text=$"{_heroIndex+1:00}   /   {_focus.Count:00}";
        HeroTitle.Text=f.Title;
        var subtitle=f.Title switch
        {
            "流浪地球2" when f.Year==2023=>"The Wandering Earth II",
            "花样年华" when f.Year==2000=>"In the Mood for Love",
            _=>f.Title==f.OriginalTitle ? f.Director : f.OriginalTitle
        };
        HeroOriginal.Text=!Material && subtitle.Any(ch=>ch>127)?subtitle:
            string.Join(Material?"\u200A":"\u2009",subtitle.ToUpperInvariant().EnumerateRunes());
        HeroOriginal.Visibility=HeroOriginal.Text.Length>0?Visibility.Visible:Visibility.Collapsed;
        HeroMeta.Text=Display.Join(f.Year>0?f.Year.ToString():"",Display.Runtime(f.DurationSeconds),string.Join(" / ",f.Genres.Take(2)));
        HeroDescription.Text=f.Description;
        SetBadges(HeroQuality,f,large:true);
        UpdateHeroActions();
        HeroDots.Children.Clear();
        var still=_desk.Pictures.Get(f.Backdrop.Length>0?f.Backdrop:f.Poster,2240);
        for(int i=0;i<_focus.Count;i++) HeroDots.Children.Add(CoverIndexButton(i));
        if(!InPlayer)
        {
            if (f.Indexed) FocusIndex(f,300);
            else _desk.Warm(f,60);
        }
        // Leave the current frame in place while the next one decodes.
        var image=await still;
        if (_leaving || _focus.Count==0 || !ReferenceEquals(HeroMovie,f) || _page!=Page.Discover) return;
        if (image==null)
        {
            HeroImage.Source=PreviousHero.Source=null;
            if (f.Indexed && !InPlayer && !_taking && !_detailsRequested && !Shade.IsVisible &&
                _focus.FindIndex(x=>x.Id=="charge") is int fallback && fallback>=0)
            { _heroIndex=fallback; UpdateHero(); }
            return;
        }
        _loadedHero=f.Id;
        if(ReferenceEquals(HeroImage.Source,image))return;
        bool fade=BrowseMotion.Enabled(CanvasScroll) && HeroImage.Source!=null;
        PreviousHero.Source=fade?HeroImage.Source:null;
        HeroImage.BeginAnimation(OpacityProperty,null);
        HeroImage.Source=image;
        if(fade)
        {
            var dissolve=BrowseMotion.Ease(0,1,320);
            dissolve.Completed+=(_,_)=>{if(ReferenceEquals(HeroImage.Source,image))PreviousHero.Source=null;};
            HeroImage.BeginAnimation(OpacityProperty,dissolve);
        }
    }

    private void UpdateHeroActions()
    {
        if(_page==Page.Discover && FormaHome.Children.Count>0)
        {
            if(Look=="weekend") UpdateWeekendHero();
            else if(Forma) UpdateFeatureHero();
        }
        bool saved=P.IsSaved(HeroMovie);
        HeroSaveLabel.Text=saved ? "已想看":"想看";
        HeroSaveIcon.Kind=saved?"marked":"saved";
        HeroSave.ToolTip=saved?"移出想看":"加入想看";
        AutomationProperties.SetName(HeroSave,saved?"移出想看":"加入想看");
        var progress=P.Find(HeroMovie);
        RefreshCoverAfterLayout();
        HeroAction.Text=progress?.Resume > 0 ? "继续播放" : progress?.Finished==true ? "再看一次" : "立即播放";
    }

    private void PlayHero(object sender, RoutedEventArgs e) => Play(HeroMovie);
    private void SaveHero(object sender, RoutedEventArgs e) => ToggleSaved(HeroMovie);
    private void HeroDetails(object sender, RoutedEventArgs e) => Details(HeroMovie);
    private void PrevHero(object sender, RoutedEventArgs e) { if(_focus.Count==0) return; _heroIndex=(_heroIndex+_focus.Count-1)%_focus.Count; UpdateHero(); }
    private void NextHero(object sender, RoutedEventArgs e) { if(_focus.Count==0) return; _heroIndex=(_heroIndex+1)%_focus.Count; UpdateHero(); }

    private void BuildShelves()
    {
        _shelves.Clear();
        _homeRows.Clear();
        RefreshCoverAfterLayout();
        Shelves.Children.Clear();
        SetCoverCopy(Forma?null:HeroText);
        if(!Forma)_homeRows.AddRange([HeroQuality,HeroControls]);
        if(Forma)
        {
            FormaHome.Visibility=Visibility.Visible;
            if(Look=="weekend") BuildWeekendHome();
            else BuildFeatureHome();
            ArrangeCover();
        }
        if(Look=="poster" && !P.QualityLocked)
            AddShelf("海报放映单",_desk.PublicFilms.Where(f=>f.Poster.Length>0 && f.Id!=HeroMovie.Id),false,()=>ShowCollection("全部"));
        if(Look!="weekend") AddShelf("继续观看", P.History.Where(h=> h.Resume>0 && Catalog.Browseable(h.Movie)).Select(h=>h.Movie), true, ()=>Navigate(Page.History));
        if(P.QualityLocked) { GradeShelves(); return; }
        var classics=_desk.PublicFilms.Where(f=>f.Origin==Origin.Classics).ToArray();
        if(HasFeatures)
        {
            var primary=_desk.Features.Where(f=>f.Id!=HeroMovie.Id).ToArray();
            AddShelf("本期片单",primary,false,()=>ChooseChannel("精选"));
            var fresh=primary.Where(f=>f.Year>=DateTime.Today.Year-1 && f.Backdrop.Length>0).Take(15);
            AddShelf("新片放映",fresh,true,()=>{ _channel="精选";_group="全部类型";_area="不限地区";_era="近两年";_pageNumber=1;Navigate(Page.Library); });
            AddShelf("华语佳作",primary.Skip(8).Where(f=>CinemaIndex.InRegion(f.Region,"华语")),false,
                ()=>{_channel="精选";_area="华语";_group="全部类型";_era="不限年代";_pageNumber=1;Navigate(Page.Library);});
        }
        if (HasDirectory) AddShelf("片源目录",_desk.DirectoryFilms,false,()=>ChooseChannel("片源目录"));
        AddShelf("近年长片 · 4K / 2K",_desk.ForeignFilms.Where(Catalog.RecentMovie),false,()=>ChooseChannel("外网",kind:"近年长片"));
        AddShelf("外网 · 电影与纪录片",_desk.ForeignFilms.Where(f=>!Catalog.RecentMovie(f)),false,()=>ChooseChannel("外网"));
        if (HasFeatures) AddShelf("动画长片",_desk.Features.Skip(10).Where(f=>f.Genres.Contains("动画")),false,()=>ChooseChannel("精选","动画"));
        AddShelf("华语经典",classics.Where(f=>ChineseTitles.Contains(f.Title)),true,()=>ShowCollection("华语经典"));
        AddShelf("4K 经典电影",classics.Where(f=>f.Sources.Any(s=>s.Rank==2160)).OrderByDescending(f=>f.HasAudio && f.Subtitles.Length>0),true,()=>ShowCollection("4K"));
        AddShelf("2K 影厅",classics.Where(f=>f.Sources.Any(s=>s.Rank==1440)).OrderByDescending(f=>f.HasAudio && f.Subtitles.Length>0),true,()=>ShowCollection("2K"));
        AddShelf("海外馆藏",classics.Where(f=>!ChineseTitles.Contains(f.Title)),true,()=>ShowCollection("海外"));
        AddShelf("带字幕的长片",classics.Where(f=>f.DurationSeconds>=2400 && f.Subtitles.Length>0),true,()=>ShowCollection("随片字幕"));
    }

    private void AddShelf(string name, IEnumerable<Film> available, bool wide, Action more)
    {
        bool enable=HasOnline;
        var films=Filtered(available).Where(m=>m.Indexed?enable:_desk.Eligible(m).Any()).Take(wide?6:10).ToArray();
        if (films.Length==0) return;
        var bar=new DockPanel{Margin=new(0,11,0,Material?13:15)};
        var all=GlyphButton("arrow","查看全部"+name,more,20, "查看全部",34);
        DockPanel.SetDock(all,Dock.Right); bar.Children.Add(all);
        var heading=ActionButton("",more,"Flat");
        heading.Content=Label(name,"Heading");
        heading.FontFamily=DisplayFace(_skin);
        heading.HorizontalAlignment=HorizontalAlignment.Left;
        heading.Foreground=BrushOf("Bright");
        heading.Padding=new(0,2,8,2);
        if(heading.Content is TextBlock h)
        {
            h.FontSize=Look=="poster"?27:Material?22:24;
            h.FontWeight=Forma?FontWeights.Bold:Material?FontWeights.Medium:FontWeights.Normal;
            if(!Material) TextOptions.SetTextRenderingMode(h,TextRenderingMode.Grayscale);
        }
        AutomationProperties.SetName(heading,name);
        bar.Children.Add(heading);
        _homeRows.Add(bar);
        var panel=new WrapPanel { Margin = new Thickness(0,0,-16,0) };
        if(Look=="poster")
        {
            bar.Margin=new(0,20,0,12);
            Shelves.Children.Add(new Border{Child=bar,BorderBrush=Paint(_skin.Text),
                BorderThickness=new Thickness(0,0,0,1),Margin=new Thickness(0,0,0,16)});
        }
        else Shelves.Children.Add(bar);
        Shelves.Children.Add(panel);
        _shelves.Add((panel,wide,films));
        if(_shelves.Count<=2 || App.BackgroundCheck) FillShelf(panel,wide,films);
        else
        {
            panel.MinHeight=FilmTile.ArtHeight(TileWidth(Columns(wide)),wide)+(Material?74:73);
            if(!_artworkTick.IsEnabled)_artworkTick.Start();
        }
    }

    private void QueueShelf(WrapPanel panel,bool wide,Film[] films)
    {
        if(panel.Tag is true)return;
        panel.Tag=true;
        BrowseMotion.AfterInput(panel,()=>
        {
            panel.Tag=null;
            if(_page!=Page.Discover || !Shelves.Children.Contains(panel) || panel.MinHeight==0)return;
            int n=Math.Min(Columns(wide),films.Length);
            FillShelf(panel,wide,films,2);
            if(panel.Children.Count>=n)panel.MinHeight=0;
            else QueueShelf(panel,wide,films);
            if(!_artworkTick.IsEnabled)_artworkTick.Start();
        });
    }

    private double TileWidth(int columns)
    {
        var scale=VisualTreeHelper.GetDpi(this).DpiScaleX;
        return Math.Floor((UsableWidth*scale-1)/columns)/scale;
    }
    private void FillShelf(WrapPanel panel, bool wide, Film[] films,int batch=0)
    {
        int cols=Columns(wide);
        int n=Math.Min(cols,films.Length);
        if(batch>0)n=Math.Min(n,panel.Children.Count+batch);
        double width=TileWidth(cols);
        while(panel.Children.Count>n) panel.Children.RemoveAt(panel.Children.Count-1);
        for(int i=0;i<n;i++)
        {
            if (panel.Children.Count<=i) panel.Children.Add(new FilmTile(this,_desk,films[i],wide));
            ((FilmTile)panel.Children[i]).SizeTile(width);
        }
    }

    private IEnumerable<Film> BrowseMovies => _desk.PublicFilms.Concat(VerifiedBtMovies).DistinctBy(f=>f.Identity).Concat(P.Imports);
    private static readonly string[] ChineseTitles = ["马路天使","小城之春","铁扇公主","夜半歌声","十字街头","白毛女","大路","我这一辈子","渔光曲","恋爱与义务","红侠"];
    private void BuildList()
    {
        if(_page==Page.Library) { CinemaPage();return; }
        IEnumerable<Film> films;
        Suggestions.Children.Clear();
        ListActions.Children.Clear();
        switch (_page)
        {
            case Page.Saved:
                ListTitle.Text="想看";
                ListActions.Children.Add(DrawButton(true));
                films=P.Watchlist;
                ListSubtitle.Text=$"已收藏 {P.Watchlist.Count} 部";
                break;
            case Page.History:
                ListTitle.Text="观看历史";
                films=P.History.Select(h=>h.Movie);
                ListSubtitle.Text=P.Remember ? "按最近观看时间排序，点击可从上次位置继续。" : "已暂停记录新的观看进度。";
                ListActions.Children.Add(ActionButton(P.Frames.Count>0?$"我的留影  {P.Frames.Count}":"我的留影",()=>ShowFrames(),"Secondary"));
                if (P.History.Count>0 || P.Frames.Count>0) ListActions.Children.Add(ActionButton("清空记录",ConfirmClear,"Link"));
                break;
            default: return;
        }
        var shown=Filtered(films).ToList();
        if (P.QualityLocked)
            ListSubtitle.Text=$"只看 {P.Quality.Title()}    ·    {shown.Count} / {(_page==Page.Saved?P.Watchlist.Count:P.History.Count)} 部";
        RenderMovies(shown,false);
    }

    private static Button Chip(string text, Action click, bool on=false)
    {
        var b = ActionButton(text,click);
        b.Margin=new(0,0,8,7); b.Padding=new(14,7,14,7);
        b.FontSize=13; b.Background=BrushOf(on?"Bright":"Panel"); b.Foreground=BrushOf(on?"Base":"Subtle");
        return b;
    }

    private void LayoutMovies()
    {
        if (Movies.Children.Count==0) return;
        bool wide=Movies.Tag is true;
        double width=TileWidth(Columns(wide));
        foreach(UIElement entry in Movies.Children)
        {
            if(entry is FilmTile card)card.SizeTile(width);
            else if(entry is PendingTile pending)
            {
                pending.Width=Math.Max(114,width);
                pending.Height=FilmTile.ArtHeight(width,wide)+(Material?74:73);
            }
        }
    }

    private void RenderMovies(IReadOnlyList<Film> films,bool busy)
    {
        bool wide=_page==Page.History || _page==Page.Library && _filter is "华语经典" or "长片" or "本机与片单" ||
            films.Count>0 && films.All(x=>x.Origin==Origin.Classics);
        if ((Movies.Tag is true) != wide) Movies.Children.Clear();
        Movies.Tag=wide;
        // A new local library page can rebind the same 36 slots. Live search
        // and online updates instead preserve each film's identity and focus.
        bool slots=_page==Page.Library && _channel!="在线" && !busy &&
            !Movies.IsKeyboardFocusWithin && !Movies.IsMouseCaptureWithin;
        var reuse=slots?null:Movies.Children.Cast<UIElement>().ToDictionary(c=>BoundMovie(c).Id);
        int immediate=DeferTiles?Columns(wide):int.MaxValue;
        var grade=_page==Page.Library && _channel=="典藏" ? QualityPolicy.ShelfGrade(_filter) : null;
        int index=0;
        foreach (var movie in films.DistinctBy(f=>f.Id))
        {
            var tile=slots && index<Movies.Children.Count?Movies.Children[index]:reuse?.GetValueOrDefault(movie.Id);
            if(tile is FilmTile ready)
            {
                ready.ShelfGrade=grade;
                ready.Refresh(movie);
            }
            else if(index<immediate)tile=new FilmTile(this,_desk,movie,wide,grade);
            else if(tile is PendingTile waiting)
            {
                waiting.Movie=movie;
                waiting.Grade=grade;
            }
            else tile=new PendingTile(movie,grade);
            if (index>=Movies.Children.Count || Movies.Children[index]!=tile)
            {
                if(VisualTreeHelper.GetParent(tile)==Movies)Movies.Children.Remove(tile);
                Movies.Children.Insert(index,tile);
            }
            index++;
        }
        while (Movies.Children.Count>index) Movies.Children.RemoveAt(Movies.Children.Count-1);
        LayoutMovies();
        ScheduleViewport();
        if(!_artworkTick.IsEnabled) _artworkTick.Start();
        Empty.Visibility=films.Count==0 ? Visibility.Visible : Visibility.Collapsed;
        if (films.Count>0) return;
        if(P.QualityLocked)
        {
            EmptyTitle.Text=(busy?"正在核对 ":"这里暂时没有已核实的 ")+P.Quality.Title()+" 影片";
            EmptyHint.Text=busy?"只显示有该画质的同版正片，先核实的会先出现。":
                "未核实画质的影片暂时隐藏。可以换个片名搜索，或取消画质筛选。";
            EmptyAction.Visibility=Visible(!busy);
            EmptyAction.Content="显示全部画质";
            return;
        }
        if(Searching && _previewing)
        {
            EmptyTitle.Text="本地片库暂时没有匹配的影片";
            EmptyHint.Text="按回车在已选片源中查找。";
            EmptyAction.Visibility=Visibility.Visible;
            EmptyAction.Content="搜索片源";
            return;
        }
        EmptyTitle.Text=busy?"正在查找可播线路":_page switch
        {
            Page.Results => "暂时没找到可直接播放的正片",
            Page.Saved=>"还没有想看的电影",
            Page.History=>"还没有观看记录",
            _=>"这个分类里还没有电影"
        };
        EmptyHint.Text=busy ? "正在核对清单和视频开头，先找到的影片会先显示。" : _page switch
        {
            Page.Results=>"试试更短的片名或原名，也可以在片源设置里查看各条线路的状态。",
            Page.Saved=>"打开影片详情，点「加入想看」就能留在这里。",
            Page.History=>"播放电影后，这里会保留你的观看进度。",
            _=>"可以拖入本机电影，或在上方搜索在线片源。"
        };
        EmptyAction.Visibility=busy ? Visibility.Collapsed : Visibility.Visible;
        EmptyAction.Content=_page==Page.Results ? "查看片源" : "去发现";
    }
    private void EmptyActionClick(object sender,RoutedEventArgs e)
    {
        if(Searching && _previewing) { Submit(Search.Text); return; }
        if(_page==Page.Library && LibraryFiltersActive){ ClearLibraryFilters(); return; }
        if(P.QualityLocked) SetQuality(QualityMode.Hd,false);
        else if(_page==Page.Library && _channel=="在线") ReloadPage();
        else if(_page==Page.Library) ChooseChannel(_channel);
        else if(_page==Page.Results) ChooseSources();
        else Navigate(Page.Discover);
    }
    public void FocusFilm(Film f,MovieSource? selected=null)
    {
        if (InPlayer || _leaving || Shade.Visibility==Visibility.Visible) return;
        _lastHover=Environment.TickCount64;
        f=_desk.Grades.Current(f);
        if (f.Indexed) FocusIndex(f);
        else { if(!_taking&&!_detailsRequested) AbortMatch(); _desk.Warm(f,350,selected); }
    }

    private void ToggleSaved(Film f)
    {
        bool saved=P.Toggle(f); _desk.Save();
        Toast(saved?"已加入想看":"已从想看移除");
        UpdateHeroActions();
        if (_page==Page.Saved) BuildList();
        foreach (var card in _shelves.SelectMany(s=>s.Panel.Children.OfType<FilmTile>()).Concat(Movies.Children.OfType<FilmTile>()))
            if (card.Movie.Identity==f.Identity) card.Refresh(card.Movie);
    }

    private void DragBar(object sender, MouseButtonEventArgs e)
    {
        if (e.ChangedButton!=MouseButton.Left || SearchBox.IsMouseOver || _full) return;
        if (e.ClickCount==2) ToggleMaximize();
        else if (e.LeftButton==MouseButtonState.Pressed) DragMove();
    }
    private void StateUpdated(object? sender, EventArgs e)
    {
        if (MaxButton==null) return;
        bool max=WindowState==WindowState.Maximized;
        MaxIcon.Kind=max?"restore":"max";
        MaxButton.ToolTip=max ? "还原" : "最大化";
        Root.Margin= max && !_full ? SystemParameters.WindowResizeBorderThickness : new Thickness(0);
        if (_full && WindowState!=WindowState.Minimized) QueueFullscreenFit();
    }
    private void MinimizeClick(object sender, RoutedEventArgs e) => WindowState=WindowState.Minimized;
    private void MaximizeClick(object sender, RoutedEventArgs e) => ToggleMaximize();
    private void QuitClick(object sender, RoutedEventArgs e) => Close();
    internal void ToggleMaximize()
    {
        if (_full) Fullscreen(false);
        else WindowState=WindowState==WindowState.Maximized ? WindowState.Normal : WindowState.Maximized;
    }
    private void OnKey(object sender, KeyEventArgs e)
    {
        if (_leaving) return;
        if(Resolving.Visibility==Visibility.Visible)
        {
            if(e.Key==Key.Escape) AbortMatch();
            e.Handled=true;
            return;
        }
        if (InPlayer)
        {
            if (e.Key==Key.Escape && e.IsRepeat) { e.Handled=true; return; }
            if (e.Key==Key.Escape && !Player.MenuOpen)
            {
                if (_full) Fullscreen(false); else LeaveMovie();
                e.Handled=true;
            }
            else Player.HandleKey(e);
            return;
        }
        if (e.Key==Key.Escape)
        {
            if(Shade.Visibility==Visibility.Visible) DismissPanel();
            else if(ActiveBt is {} browser)
            {
                if(!browser.Back())
                {
                    if(Search.Text.Length>0)ClearQuery(sender,e);
                    else FocusBrowse();
                }
            }
            else if(Search.Text.Length>0 || Searching) ClearQuery(sender,e);
            else if(_page==Page.Library && _filterPanel!="")CollapseOrdinaryFilters();
            else FocusBrowse();
            e.Handled=true; return;
        }
        var ctrl=Keyboard.Modifiers==ModifierKeys.Control;
        if (Shade.Visibility==Visibility.Visible && DrawerTitle.Text!="外观") return;
        if (ctrl && e.Key is >= Key.D1 and <= Key.D5)
        {
            if(!e.IsRepeat) UseLook(AppearanceCatalog.KeyAt((int)e.Key-(int)Key.D1),true);
            e.Handled=true;
        }
        else if (Shade.Visibility==Visibility.Visible) return;
        else if (ctrl && e.Key is Key.K or Key.F || e.Key==Key.OemQuestion && Keyboard.FocusedElement is not TextBox)
        {
            OpenSearch();e.Handled=true;
        }
        else if(ctrl && e.Key==Key.R) { if(!e.IsRepeat)ShowDraw();e.Handled=true; }
        else if(Forma && _page==Page.Discover && Keyboard.Modifiers==ModifierKeys.None &&
            Keyboard.FocusedElement is not TextBox && e.Key is Key.Left or Key.Right)
        {
            if(e.Key==Key.Left)PrevHero(sender,e);else NextHero(sender,e);
            e.Handled=true;
        }
        else if(ctrl && e.Key==Key.B) { BtLibrary(); e.Handled=true; }
        else if(ctrl && e.Key==Key.O) { OpenPanel(); e.Handled=true; }
    }

    private async void ClosingWindow(object? sender, CancelEventArgs e)
    {
        if (_canClose) return;
        e.Cancel=true;
        if (_leaving) return;
        _leaving=true;
        StopGradeCheck();
        if (_full) MarkFullscreen(new WindowInteropHelper(this).Handle,false);
        IsEnabled=false;
        StopSearch();
        AbortMatch(); StopCatalog(); CloseBtBrowser(); _artworkTick.Stop();
        _toast.Stop(); _delay.Stop(); _resize.Stop();
        try { await Task.WhenAll(Player.ShutdownAsync(),DrainBtCheck()); }
        finally
        {
            try { await _desk.SaveAsync(); }
            finally
            {
                _desk.Dispose();
                _canClose=true;
                _=Dispatcher.BeginInvoke(new Action(Close));
            }
        }
    }
}
