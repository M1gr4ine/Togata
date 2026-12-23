namespace Togata.App;

public partial class MainWindow
{
    // Keep each bounded, local list mounted. Its contents are reused only
    // when the data, theme and complete filter selection still match.
    private readonly record struct PageStamp(string Look,long Profile,long Grades,long Until,DateTimeOffset BtUntil);
    private readonly record struct Selection(Page Page,string Channel,string Filter,string Genre,string Area,
        string Era,string Order,string Panel,int Number,string Kind,string Site,string Subs);
    private PageStamp? _homeStamp;

    // Each wall already has a panel. Keep its matching header and empty state
    // too, so going through a third tab doesn't re-rank every movie on return.
    private sealed record ListState(PageStamp Stamp,Selection Selection,string Title,string Subtitle,
        UIElement[] Actions,UIElement[] Hints,UIElement? First,UIElement? Last,
        string EmptyTitle,string EmptyHint,object EmptyAction,Visibility EmptyButton);
    private readonly Dictionary<Page,ListState> _lists=[];
    private ListState? _mounted;
    private WrapPanel Movies=>_page switch
    {
        Page.History=>HistoryMovies,
        Page.Saved=>SavedMovies,
        Page.Results=>ResultMovies,
        _=>LibraryMovies
    };

    // A placeholder reserves the same row height as a card. The full button
    // tree, source ranking and badges are needed only close to the viewport.
    private sealed class PendingTile(Film film,QualityMode? grade) : FrameworkElement
    {
        internal Film Movie=film;
        internal QualityMode? Grade=grade;
    }
    private static Film BoundMovie(UIElement item)=>item is FilmTile tile?tile.Movie:((PendingTile)item).Movie;
    private IEnumerable<Film> ListedMovies=>Movies.Children.Cast<UIElement>().Select(BoundMovie);

    private FilmTile RealizeCard(int index,double width,bool wide)
    {
        var pending=(PendingTile)Movies.Children[index];
        var tile=new FilmTile(this,_desk,pending.Movie,wide,pending.Grade);
        tile.SizeTile(width);
        Movies.Children.RemoveAt(index);
        Movies.Children.Insert(index,tile);
        return tile;
    }

    // Use the measured row positions rather than estimating a visible index.
    // Re-evaluate on each batch so a scroll or page change supersedes old work.
    private bool FillViewport(int budget)
    {
        if(!ListPage.IsVisible || BtHeader || !Movies.IsArrangeValid)return false;
        var grid=Movies;
        return FillRange(grid,grid.TranslatePoint(new Point(),CanvasScroll).Y,CanvasScroll.ActualHeight,budget);
    }

    private bool FillRange(WrapPanel grid,double top,double bottom,int budget)
    {
        var cards=grid.Children;
        if(cards.Count==0)return false;
        bool wide=grid.Tag is true;
        double width=TileWidth(Columns(wide));
        for(int i=0;i<cards.Count;i++)
        {
            var item=cards[i];
            double y=top+VisualTreeHelper.GetOffset(item).Y;
            double h=item.RenderSize.Height;
            if(y>bottom+2*h || y+h < -2*h)
            {
                if(item is FilmTile old)
                {
                    old.UnloadDistantArt(y,bottom);
                    if(cards.Count>100 && !old.IsKeyboardFocusWithin && !old.IsMouseCaptureWithin &&
                        (y>bottom*4 || y < -bottom*3))
                    {
                        cards.RemoveAt(i);
                        cards.Insert(i,new PendingTile(old.Movie,old.ShelfGrade){Width=old.Width,Height=h});
                    }
                }
                continue;
            }
            if(item is FilmTile card)card.LoadAt(y,bottom);
            else
            {
                if(budget--<=0)return true;
                RealizeCard(i,width,wide).LoadAt(y,bottom);
            }
        }
        return false;
    }

    private void ScheduleViewport()
    {
        if(!DeferTiles || _viewportQueued)return;
        _viewportQueued=true;
        BrowseMotion.AfterInput(CanvasScroll,()=>
        {
            _viewportQueued=false;
            if(FillViewport(2))ScheduleViewport();
        });
    }
    private bool _viewportQueued;

    private Selection CurrentSelection()=>new(_page,_channel,_filter,_group,_area,_era,_order,_filterPanel,
        _pageNumber,_externalKind,_externalSite,_externalSubs);

    private PageStamp CapturePage()
    {
        var now=DateTimeOffset.UtcNow;
        var expiry=DateTimeOffset.MaxValue;
        foreach(var row in _desk.BtMeasurements)
            if(row.Fresh(now) && row.CheckedAt.AddDays(30)<expiry)expiry=row.CheckedAt.AddDays(30);
        return new(Look,_desk.BrowseRevision,_desk.Grades.Revision,_desk.Grades.NextExpiry(),expiry);
    }

    private bool IsCurrent(PageStamp? stamp)=>stamp is {} s && s.Look==Look &&
        s.Profile==_desk.BrowseRevision && s.Grades==_desk.Grades.Revision &&
        s.Until>Environment.TickCount64 && s.BtUntil>DateTimeOffset.UtcNow;

    private void SelectMovieSurface()
    {
        bool list=_page is not (Page.Options or Page.Discover);
        foreach(WrapPanel panel in MovieLayers.Children)
        {
            bool active=list && panel==Movies;
            // Don't retain hidden search URLs or unbounded lists.
            if(!active && panel.Children.Count>0 && (panel==ResultMovies || panel.Children.Count>100))
            {
                panel.Children.Clear();
                if(panel!=ResultMovies)
                    _lists.Remove(panel==HistoryMovies?Page.History:panel==SavedMovies?Page.Saved:Page.Library);
            }
            // ListPage itself collapses outside lists. Its measured child can
            // stay in place when visiting Discover and returning to this tab.
            if(list)panel.Visibility=Visible(active);
        }
    }

    private void ShowList(bool openBt)
    {
        bool local=!openBt && !Searching && (_page!=Page.Library || _channel!="在线");
        ListState? cached=null;
        if(local && _lists.TryGetValue(_page,out var state) && IsCurrent(state.Stamp) &&
            (_page!=Page.Library || state.Selection==CurrentSelection()))
            cached=state;
        if(cached!=null && ReferenceEquals(cached,_mounted))
        {
            // The viewport may have changed while Discover was covering this list.
            if(Movies.Children.Count>0 && Movies.Children[0] is FrameworkElement tile &&
                tile.Width!=Math.Max(114,TileWidth(Columns(Movies.Tag is true))))LayoutMovies();
            return;
        }

        _mounted=null;
        CinemaFilters.Visibility=Visibility.Collapsed;
        TopPager.Child=EndPager.Child=null;
        ListSubtitle.ToolTip=null;
        ListActions.Children.Clear();
        Suggestions.Children.Clear();
        if(cached!=null)
        {
            _mounted=cached;
            CinemaFilters.Visibility=Visible(_page==Page.Library);
            ListTitle.Text=cached.Title;
            ListSubtitle.Text=cached.Subtitle;
            foreach(var action in cached.Actions)ListActions.Children.Add(action);
            foreach(var hint in cached.Hints)Suggestions.Children.Add(hint);
            TopPager.Child=cached.First;
            EndPager.Child=cached.Last;
            Empty.Visibility=Visible(Movies.Children.Count==0);
            EmptyTitle.Text=cached.EmptyTitle;
            EmptyHint.Text=cached.EmptyHint;
            EmptyAction.Content=cached.EmptyAction;
            EmptyAction.Visibility=cached.EmptyButton;
            LayoutMovies();
            return;
        }

        _lists.Remove(_page);
        if(openBt || Searching)return;
        BuildList();
        if(_page==Page.Library && _channel=="在线")return;
        _mounted=_lists[_page]=new(CapturePage(),CurrentSelection(),ListTitle.Text,ListSubtitle.Text,
            ListActions.Children.Cast<UIElement>().ToArray(),Suggestions.Children.Cast<UIElement>().ToArray(),
            TopPager.Child,EndPager.Child,EmptyTitle.Text,EmptyHint.Text,EmptyAction.Content,EmptyAction.Visibility);
    }

    private void ShowBrowsePage(Page from,bool openBt)
    {
        bool home=_page==Page.Discover;
        bool options=_page==Page.Options;
        bool freshHome=home && !IsCurrent(_homeStamp);
        HeroFrame.Visibility=Visible(home && (freshHome || _focus.Count!=0));
        Shelves.Visibility=Visible(home);
        ListPage.Visibility=Visible(!home && !options);
        SettingsPage.Visibility=Visible(options);
        if(from==Page.Options && !options) SettingsPage.Children.Clear();

        if(home)
        {
            if(freshHome)
            {
                RefreshPicks();
                UpdateHero();
                BuildShelves();
                _homeStamp=CapturePage();
            }
            else
            {
                ResumeHome();
            }
            UpdateHomeScroll();
        }
        else if(options) BuildSettings();
        else ShowList(openBt);
        if(!home && !options && !openBt)ScheduleViewport();
        if(!_artworkTick.IsEnabled)_artworkTick.Start();
    }
}
