using System.Windows.Automation;
using System.Windows.Media.Imaging;

namespace Togata.App;

public partial class BtBrowser : UserControl
{
    private readonly Func<BtBrowseFilter,CancellationToken,Task<BtBrowseResults>> _browse;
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
    private double _rowHeight;
    private bool _postersPending,_submitPending;
    private bool Wall=>Gallery.Visibility==Visibility.Visible;

    internal BtBrowser(Func<BtBrowseFilter,CancellationToken,Task<BtBrowseResults>> browse,TextBox query,
        BtBrowseFilter initial,Action<BtBrowser> filters,Action<BtTitle?,BtBrowseFilter> select,
        Action cancelRead,Func<BtTitle,int,Task<BitmapSource?>> poster)
    {
        InitializeComponent();
        _poster=poster;
        _browse=browse;
        _select=select;
        _cancelRead=cancelRead;
        _filters=filters;
        _query=query;
        _filter=initial;
        SetView(true);
        SetFilters(initial);
    }

    internal void SetFilters(BtBrowseFilter filter)=>Refresh(filter);
    internal void SearchTerm(string term)
    {
        if(term.Trim()!=_filter.Query)Refresh(_filter with {Query=term.Trim()},term.Length>0);
    }
    internal bool CollapsePanel()
    {
        if(PanelName=="")return false;
        PanelName="";
        _filters(this);
        return true;
    }

    private async void Refresh(BtBrowseFilter filter,bool typing=false)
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
        Films.IsEnabled=Gallery.IsEnabled=false;
        try
        {
            if(typing)await Task.Delay(130,token);
            var found=await _browse(filter,token);
            if(token.IsCancellationRequested)return;
            Count.Text=$"{found.Items.Length:N0} 部";
            Empty.Text=found.Items.Length>0?"":
                BtDirectory.LooksLikeInput(filter.Query)?"按回车解析链接":
                filter!=new BtBrowseFilter(filter.Query)?"没有符合筛选条件的电影，可清除筛选或更换范围。":
                "片单暂无匹配。可输入原名和年份，点击「查找版本」联网搜索。";
            Films.ItemsSource=found.Items;
            Gallery.ItemsSource=null;
            if(Wall)ArrangePosters(0);
            else if(found.Items.Length>0)Films.ScrollIntoView(found.Items[0]);
        }
        catch(OperationCanceledException) when(token.IsCancellationRequested){}
        catch(Exception error)
        {
            App.Log("BT browse "+error.GetType().Name);
            Films.ItemsSource=Gallery.ItemsSource=null;
            Count.Text="未能载入片单";
            Empty.Text="仍可输入片名或链接，点击「查找版本」。";
        }
        finally
        {
            if(_search==work)
            {
                _search=null;
                Films.IsEnabled=Gallery.IsEnabled=true;
                if(!token.IsCancellationRequested)
                {
                    QueuePosters();
                    if(_submitPending)SubmitCurrent();
                }
            }
        }
    }

    private void ResizeColumns(object sender,SizeChangedEventArgs e)
    {
        // A recycling panel may retain the widest row after the version pane
        // opens. Explicitly size each row to the new viewport, including the
        // space reserved by the vertical scrollbar in the WPF list template.
        double width=e.NewSize.Width;
        double gutter=SystemParameters.VerticalScrollBarWidth;
        Columns.Margin=new Thickness(13,0,13+gutter,0);
        ProviderColumn.Width=width>=980?206:width>=720?162:0;
        TimeColumn.Width=width>=980?106:width>=562?75:0;
        GradeColumn.Width=width>=980?222:width>=562?179:152;
        YearColumn.Width=width>=980?88:62;
        Films.DataContext=new {RowWidth=Math.Max(0,width-gutter),ProviderWidth=ProviderColumn.Width,
            TimeWidth=TimeColumn.Width,GradeWidth=GradeColumn.Width,YearWidth=YearColumn.Width};
        if(Wall && e.WidthChanged)ArrangePosters(Anchor());
    }

    private static void Mark(Button button,bool selected)
    {
        button.Tag=selected?"on":null;
        AutomationProperties.SetItemStatus(button,selected?"已选中":"");
    }

    private void SetView(bool wall)
    {
        Mark(WallMode,wall);
        Mark(ListMode,!wall);
        Gallery.Visibility=wall?Visibility.Visible:Visibility.Collapsed;
        Films.Visibility=TableHead.Visibility=wall?Visibility.Collapsed:Visibility.Visible;
    }

    private void ChangeView(object sender,RoutedEventArgs e)
    {
        bool wall=sender==WallMode;
        if(wall==Wall)return;
        int anchor=Anchor();
        SetView(wall);
        if(wall)ArrangePosters(anchor);
        else if(anchor<Films.Items.Count)Films.ScrollIntoView(Films.Items[anchor]);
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

    // Keep the same film in view while the versions panel changes the column count.
    private int Anchor()
    {
        var list=Wall?Gallery:Films;
        double height=Wall?_rowHeight:58;
        int columns=Wall?_columns:1;
        if(height<=0 || columns==0 || Parts<ScrollViewer>(list).FirstOrDefault() is not {} scroll)return 0;
        double y=Films.SelectedIndex<0?-height:Films.SelectedIndex/columns*height;
        if(y+height>scroll.VerticalOffset && y<scroll.VerticalOffset+scroll.ViewportHeight)return Films.SelectedIndex;
        return (int)(scroll.VerticalOffset/height)*columns;
    }

    private void ArrangePosters(int anchor)
    {
        double width=Table.ActualWidth-SystemParameters.VerticalScrollBarWidth;
        if(width<1 || Films.ItemsSource is not BtBrowseItem[] items)return;
        int columns=Math.Clamp((int)(width/174),2,10);
        double card=Math.Floor(width/columns);
        double cover=Math.Round((card-14)*1.44);
        _rowHeight=cover+66;
        Gallery.DataContext=new {CardWidth=card,CoverHeight=cover};
        // Only materialize lightweight groups. WPF recycles the visible rows of buttons.
        if(_columns!=columns || Gallery.ItemsSource==null)
        {
            _columns=columns;
            Gallery.ItemsSource=items.Chunk(columns).ToArray();
        }
        if(anchor<items.Length)Gallery.ScrollIntoView(Gallery.Items[anchor/columns]);
        QueuePosters();
    }

    private void RecyclePoster(object sender,DependencyPropertyChangedEventArgs e)
    {
        var art=(Border)sender;
        art.Background=null;
        art.Tag=null;
        QueuePosters();
    }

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
        foreach(var art in Parts<Border>(Gallery).Where(a=>a.Name=="Art"))
        {
            if(art.Tag!=null || art.DataContext is not BtBrowseItem film ||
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
                art.Background=new ImageBrush(image){Stretch=Stretch.UniformToFill};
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
        var unique=Films.Items.Count==1 && !BtDirectory.LooksLikeInput(_filter.Query)?(BtBrowseItem)Films.Items[0]:null;
        if(unique!=null)Films.SelectedItem=unique;
        _select(unique?.Film,_filter);
    }

    internal void SearchKeys(object sender,KeyEventArgs e)
    {
        if(e.Key==Key.Enter){Submit(sender,e);e.Handled=true;}
        if(e.Key==Key.Down && Films.Items.Count>0 && Films.IsEnabled)
        {
            if(Wall)
            {
                if(Gallery.Items.Count==0)return;
                Gallery.ScrollIntoView(Gallery.Items[0]);
                Gallery.UpdateLayout();
                if(Gallery.ItemContainerGenerator.ContainerFromIndex(0) is {} first)
                    Parts<Button>(first).FirstOrDefault()?.Focus();
                e.Handled=true;
                return;
            }
            Films.SelectedIndex=0;
            Films.ScrollIntoView(Films.SelectedItem);
            Films.UpdateLayout();
            (Films.ItemContainerGenerator.ContainerFromIndex(0) as ListBoxItem)?.Focus();
            e.Handled=true;
        }
    }

    private void ListKeys(object sender,KeyEventArgs e)
    {
        if(e.Key==Key.Enter && Films.SelectedItem is BtBrowseItem row)
        {
            _select(row.Film,_filter);
            e.Handled=true;
        }
    }

    private void PickRow(object sender,RoutedEventArgs e)
    {
        if(sender is not Button {DataContext:BtBrowseItem row} || !Films.IsEnabled)return;
        Films.SelectedItem=row;
        if(!Wall && !App.BackgroundCheck && Films.ItemContainerGenerator.ContainerFromItem(row) is ListBoxItem item)item.Focus();
        _select(row.Film,_filter);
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
        if(!App.BackgroundCheck)BackButton.Focus();
        return Confirmation;
    }

    private void GoBack(object sender,RoutedEventArgs e)=>BackSide();
    internal bool Back()=>CollapsePanel() || BackSide();

    private bool BackSide()
    {
        if(Side.Visibility!=Visibility.Visible)return false;
        if(ConfirmScroll.Visibility==Visibility.Visible)DisplayVersions();
        else
        {
            CloseSide();
            if(!App.BackgroundCheck)
            {
                // Closing the side panel may rebuild the poster rows.
                _=Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Loaded,new Action(()=>
                {
                    if(!IsVisible || Side.Visibility==Visibility.Visible)return;
                    if(Wall && Films.SelectedItem!=null &&
                        Parts<Button>(Gallery).FirstOrDefault(b=>ReferenceEquals(b.DataContext,Films.SelectedItem)) is {} poster)
                        poster.Focus();
                    else if(!Wall && Films.SelectedItem is {} item && Films.ItemContainerGenerator.ContainerFromItem(item) is ListBoxItem row)
                        row.Focus();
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
