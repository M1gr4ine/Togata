using System.Windows.Media.Imaging;

namespace Togata.App;

public partial class BtBrowser : UserControl
{
    private readonly Func<BtBrowseFilter,CancellationToken,Task<BtBrowseItem[]>> _browse;
    private readonly Action<BtTitle?,BtBrowseFilter> _select;
    private readonly Action _cancelRead;
    private readonly Action<BtBrowser> _filters;
    private readonly TextBox _query;
    private BtBrowseFilter _filter;
    internal BtBrowseFilter Filter=>_filter;
    internal string PanelName {get;set;}="";
    private CancellationTokenSource? _search;
    private string? _versionTitle;
    private readonly Func<BtTitle,int,Task<BitmapSource?>> _poster;
    private int _columns;
    private double _posterWidth=-1;
    private BtBrowseItem[] _items=[];
    private int _selectedIndex=-1;
    private readonly HashSet<Border> _posterArts=[];
    private bool _postersPending,_submitPending;

    internal BtBrowser(Func<BtBrowseFilter,CancellationToken,Task<BtBrowseItem[]>> browse,TextBox query,
        BtBrowseFilter initial,Action<BtBrowser> filters,Action<BtTitle?,BtBrowseFilter> select,
        Action cancelRead,Func<BtTitle,int,Task<BitmapSource?>> poster)
    {
        InitializeComponent();
        SizeChanged+=(_,_)=>AlignWall();
        _poster=poster;
        _browse=browse;
        _select=select;
        _cancelRead=cancelRead;
        _filters=filters;
        _query=query;
        _filter=initial;
        SetFilters(initial);
    }

    internal void SetFilters(BtBrowseFilter filter,Vector step=default)=>Refresh(filter,step:step);
    internal void SearchTerm(string term)
    {
        if(term.Trim()==_filter.Query)return;
        // Enter is tied to the query that was visible when the key was pressed.
        _submitPending=false;
        Refresh(_filter with {Query=term.Trim()},term.Length>0);
    }
    internal bool CollapsePanel()
    {
        if(PanelName=="")return false;
        PanelName="";
        _filters(this);
        return true;
    }

    private async void Refresh(BtBrowseFilter filter,bool typing=false,Vector step=default)
    {
        _search?.Cancel();
        using var work=_search=new CancellationTokenSource();
        var token=work.Token;
        bool updateBar=!typing || PanelName!="";
        _filter=filter;
        CloseSide();
        PanelName="";
        if(updateBar)_filters(this);
        Lookup.Visibility=filter.Query.Length>0?Visibility.Visible:Visibility.Collapsed;
        Gallery.IsEnabled=false;
        try
        {
            if(typing)await Task.Delay(200,token);
            var found=await _browse(filter,token);
            if(token.IsCancellationRequested)return;
            Count.Text=$"{found.Length:N0} 部电影";
            Empty.Text=found.Length>0?"":
                BtDirectory.LooksLikeInput(filter.Query)?"按回车解析链接":
                filter!=new BtBrowseFilter(filter.Query)?"没有符合筛选条件的电影，可清除筛选或更换范围。":
                "片单暂无匹配。可输入原名和年份，点击「查找版本」联网搜索。";
            bool animateResults=!typing && IsLoaded && Gallery.ItemsSource!=null;
            _items=found;
            _selectedIndex=-1;
            Gallery.ItemsSource=null;
            ArrangePosters(0);
            if(animateResults)BrowseMotion.FollowTab(Gallery,step);
        }
        catch(OperationCanceledException) when(token.IsCancellationRequested){}
        catch(Exception error)
        {
            App.Log("BT browse "+error.GetType().Name);
            _items=[];
            _selectedIndex=-1;
            Gallery.ItemsSource=null;
            Count.Text="未能载入片单";
            Empty.Text="仍可输入片名或链接，点击「查找版本」。";
        }
        finally
        {
            if(_search==work)
            {
                _search=null;
                Gallery.IsEnabled=true;
                if(!token.IsCancellationRequested)
                {
                    LoadingPosters.Visibility=Visibility.Collapsed;
                    LoadingPosters.ItemsSource=null;
                    QueuePosters();
                    if(_submitPending)SubmitCurrent();
                }
            }
        }
    }

    private void AlignWall()
    {
        // Match the ordinary library's responsive page gutter. The extra
        // 16 DIP on the right is the last card's trailing spacing.
        double bodyWidth=ActualWidth;
        double gutter=bodyWidth>=1210?36:28;
        var margin=new Thickness(gutter,0,gutter-16,20);
        if(Shell.Margin!=margin)Shell.Margin=margin;
    }

    private void ResizePosters(object sender,SizeChangedEventArgs e)
    {
        if(e.WidthChanged || LoadingPosters.Visibility==Visibility.Visible)
            ArrangePosters(Anchor(e.PreviousSize.Height));
    }

    private static IEnumerable<T> Parts<T>(DependencyObject root) where T:DependencyObject
    {
        for(int i=0;i<VisualTreeHelper.GetChildrenCount(root);i++)
        {
            var child=VisualTreeHelper.GetChild(root,i);
            if(child is T item)yield return item;
            foreach(var nested in Parts<T>(child))yield return nested;
        }
    }

    // VirtualizingStackPanel estimates offsets for offscreen rows. Use the
    // realized cards instead, including the old viewport when height shrinks.
    private int Anchor(double previousHeight)
    {
        if(_columns==0 || Parts<VirtualizingStackPanel>(Gallery).FirstOrDefault() is not {} panel)return 0;
        int first=int.MaxValue;
        foreach(ListBoxItem row in panel.Children)
        {
            int index=Gallery.ItemContainerGenerator.IndexFromContainer(row);
            if(index<0)continue;
            double top=row.TranslatePoint(new Point(),Gallery).Y;
            if(top+row.ActualHeight<=1 || top>=previousHeight-1)continue;
            if(_selectedIndex>=0 && index==_selectedIndex/_columns)return _selectedIndex;
            first=Math.Min(first,index);
        }
        return first==int.MaxValue?0:first*_columns;
    }

    private void ArrangePosters(int anchor)
    {
        double width=Gallery.ActualWidth;
        if(width<1 || _items.Length==0 && LoadingPosters.Visibility!=Visibility.Visible)return;
        int columns=Math.Clamp((int)(width/190),Side.Visibility==Visibility.Visible?2:4,10);
        double scale=VisualTreeHelper.GetDpi(this).DpiScaleX;
        double card=Math.Floor((width*scale-1)/columns)/scale;
        double cover=FilmTile.ArtHeight(card,false);
        if(_items.Length==0)
        {
            // Match the cover and caption space of just the first viewport.
            var tile=new {Columns=columns,CoverHeight=cover,RowHeight=cover+73};
            int rows=(int)Math.Ceiling(Gallery.ActualHeight/tile.RowHeight);
            LoadingPosters.Width=card*columns;
            LoadingPosters.Height=tile.RowHeight*rows;
            LoadingPosters.DataContext=tile;
            LoadingPosters.ItemsSource=Enumerable.Repeat(tile,columns*rows);
            return;
        }
        if(_posterWidth!=card)
        {
            _posterWidth=card;
            Gallery.DataContext=new {CardWidth=card,CoverHeight=cover};
        }
        // Only materialize lightweight groups. WPF recycles the visible rows of buttons.
        if(_columns!=columns || Gallery.ItemsSource==null)
        {
            _columns=columns;
            Gallery.ItemsSource=_items.Chunk(columns).ToArray();
        }
        if(anchor<_items.Length)Gallery.ScrollIntoView(Gallery.Items[anchor/columns]);
        QueuePosters();
    }

    private void RecyclePoster(object sender,DependencyPropertyChangedEventArgs e)
    {
        var art=(Border)sender;
        art.Background=null;
        art.Tag=null;
        _posterArts.Add(art);
        QueuePosters();
    }

    private void PosterLoaded(object sender,RoutedEventArgs e)
    {
        _posterArts.Add((Border)sender);
        QueuePosters();
    }

    private void PosterUnloaded(object sender,RoutedEventArgs e)=>_posterArts.Remove((Border)sender);

    private void GalleryShown(object sender,DependencyPropertyChangedEventArgs e)=>QueuePosters();
    private void GalleryScrolled(object sender,ScrollChangedEventArgs e)=>QueuePosters();
    private async void QueuePosters()
    {
        if(_postersPending || !Gallery.IsVisible)return;
        _postersPending=true;
        await Task.Delay(85);
        _postersPending=false;
        if(Gallery.IsVisible && Gallery.IsEnabled)LoadVisiblePosters();
    }

    internal void LoadVisiblePosters()
    {
        var viewport=new Rect(Gallery.RenderSize);
        // A just-realized template can already inherit its data context before
        // the handler is attached. Seed the set once if no live cover is known.
        // This also works in detached layouts, where Loaded is not guaranteed.
        if(!_posterArts.Any(art=>art.DataContext is BtBrowseItem && Gallery.IsAncestorOf(art)))
            foreach(var art in Parts<Border>(Gallery).Where(a=>a.Name=="Art"))
                _posterArts.Add(art);
        // Recycling reports each realized cover directly. Avoid walking the
        // entire visual tree every time the scroll position changes.
        foreach(var art in _posterArts.ToArray())
        {
            if(art.Tag!=null || art.DataContext is not BtBrowseItem film ||
                !Gallery.IsAncestorOf(art) ||
                !viewport.IntersectsWith(art.TransformToAncestor(Gallery).TransformBounds(new Rect(art.RenderSize))))continue;
            LoadPoster(art,film);
        }
    }

    private async void LoadPoster(Border art,BtBrowseItem film)
    {
        art.Tag=film;
        try
        {
            var image=await _poster(film.Film,384);
            if(image!=null && ReferenceEquals(art.Tag,film))
            {
                var brush=new ImageBrush(image){Stretch=Stretch.UniformToFill};
                if(brush.CanFreeze)brush.Freeze();
                art.Background=brush;
            }
        }
        catch(Exception error){App.Log("BT poster "+error.GetType().Name);}
    }

    internal void Submit(object sender,RoutedEventArgs e)
    {
        if(_filter.Query.Length==0){_query.Focus();return;}
        // A quick Enter may arrive before the debounced local search. Resolve
        // the current result once, without running a second scan on the UI thread.
        if(_search!=null && !BtDirectory.LooksLikeInput(_filter.Query)){_submitPending=true;return;}
        SubmitCurrent();
    }

    private void SubmitCurrent()
    {
        _submitPending=false;
        var unique=_items.Length==1 && !BtDirectory.LooksLikeInput(_filter.Query)?_items[0]:null;
        if(unique!=null)_selectedIndex=0;
        _select(unique?.Film,_filter);
    }

    internal void SearchKeys(object sender,KeyEventArgs e)
    {
        if(e.Key!=Key.Down || !Gallery.IsEnabled || Gallery.Items.Count==0)return;
        Gallery.ScrollIntoView(Gallery.Items[0]);
        Gallery.UpdateLayout();
        if(Gallery.ItemContainerGenerator.ContainerFromIndex(0) is {} first)
            Parts<Button>(first).FirstOrDefault()?.Focus();
        e.Handled=true;
    }

    private void PickPoster(object sender,RoutedEventArgs e)
    {
        if(sender is not Button {DataContext:BtBrowseItem row} || !Gallery.IsEnabled)return;
        _selectedIndex=Array.FindIndex(_items,item=>ReferenceEquals(item,row));
        if(_selectedIndex>=0)_select(row.Film,_filter);
    }

    internal StackPanel ShowVersions(string title)
    {
        CollapsePanel();
        _cancelRead();
        Side.Visibility=Visibility.Visible;
        _versionTitle=title;
        DisplayVersions();
        Versions.Children.Clear();
        VersionScroll.ScrollToTop();
        BrowseMotion.Reveal(Side,dx:20,milliseconds:215);
        return Versions;
    }

    private void DisplayVersions()
    {
        SideTitle.Text=_versionTitle;
        SideTitle.ToolTip=_versionTitle;
        BackButton.Content="收起";
        VersionScroll.Visibility=Visibility.Visible;
        ConfirmScroll.Visibility=Visibility.Collapsed;
        Confirmation.Children.Clear();
    }

    internal StackPanel ShowConfirmation()
    {
        SideTitle.Text="BT 播放";
        SideTitle.ToolTip=null;
        BackButton.Content="返回版本";
        VersionScroll.Visibility=Visibility.Hidden;
        ConfirmScroll.Visibility=Visibility.Visible;
        ConfirmScroll.ScrollToTop();
        Confirmation.Children.Clear();
        BrowseMotion.Reveal(ConfirmScroll,dx:12,milliseconds:185);
        if(!App.BackgroundCheck)BackButton.Focus();
        return Confirmation;
    }

    private void GoBack(object sender,RoutedEventArgs e)=>BackSide();
    internal bool Back()=>CollapsePanel() || BackSide();

    private bool BackSide()
    {
        if(Side.Visibility!=Visibility.Visible)return false;
        if(ConfirmScroll.Visibility==Visibility.Visible)
        {
            DisplayVersions();
            BrowseMotion.Reveal(VersionScroll,dx:-12,milliseconds:185);
        }
        else
        {
            CloseSide();
            if(!App.BackgroundCheck)
            {
                // Closing the side panel may rebuild the poster rows.
                _=Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Loaded,new Action(()=>
                {
                    if(!IsVisible || Side.Visibility==Visibility.Visible)return;
                    if(_selectedIndex>=0 && Parts<Button>(Gallery)
                        .FirstOrDefault(b=>ReferenceEquals(b.DataContext,_items[_selectedIndex])) is {} poster)
                        poster.Focus();
                    else _query.Focus();
                }));
            }
        }
        return true;
    }
    internal void CloseSide()
    {
        _submitPending=false;
        if(Side.Visibility!=Visibility.Visible)return;
        _cancelRead();
        Side.Visibility=Visibility.Collapsed;
        Versions.Children.Clear();
        Confirmation.Children.Clear();
    }
    internal void Stop()=>_search?.Cancel();
}
