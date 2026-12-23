using Microsoft.Win32;
using System.Windows.Automation;

namespace Togata.App;

public partial class MainWindow
{
    private CancellationTokenSource? _btRead;
    private BtTitle[] BtTitles=>_desk.BtTitles;

    private void CancelBtRead()
    {
        _btRead?.Cancel();
        _btRead=null;
    }

    private Button BtRow(string heading,string detail,Action select)
    {
        var button=ActionButton("",select,"Flat");
        var panel=new StackPanel();
        var main=Label(heading,null,true);
        main.FontWeight=FontWeights.SemiBold;
        panel.Children.Add(main);
        var second=Label(detail,"Small");
        second.Margin=new Thickness(0,2,0,0);
        panel.Children.Add(second);
        button.Content=panel;
        button.Height=double.NaN;
        button.MinHeight=60;
        button.HorizontalContentAlignment=HorizontalAlignment.Stretch;
        button.ToolTip=detail;
        button.Padding=new Thickness(12,8,12,8);
        AutomationProperties.SetName(button,Display.Join(heading,detail));
        return button;
    }

    private void CloseBtBrowser()
    {
        CancelBtRead();
        if(BtWorkspace.Content is not BtBrowser browser)return;
        browser.Stop();
        BtWorkspace.Content=null;
        BtFilters.Children.Clear();
    }

    private void OrdinaryClick(object sender,RoutedEventArgs e)
    {
        if(BtWorkspace.Visibility!=Visibility.Visible)return;
        if(BtWorkspace.Content is BtBrowser browser){browser.CloseSide();browser.CollapsePanel();}
        ShowLibraryLayer(true,false);
        SetQuery(_ordinaryText);
        UpdateSearchScope();
        if(_ordinaryNeedsRefresh || _ordinaryText.Trim()!=_query && FilmSearch.IsSearchTerm(_ordinaryText.Trim()))
            RefreshAfterSelection();
        else if(!Searching && CinemaFilters.Visibility!=Visibility.Visible)CinemaPage();
    }

    private void BtClick(object sender,RoutedEventArgs e)=>BtLibrary();
    private void CheckBtClick(object sender,RoutedEventArgs e)=>OpenBtCheck();

    private void BtLibrary(string initial="",string? selectedGrade=null)
    {
        if(_leaving)return;
        if(InPlayer)LeaveMovie();
        bool fromLibrary=LibraryHeader;
        _delay.Stop();
        if(fromLibrary && !BtHeader) _ordinaryText=Search.Text;
        if(_page==Page.Library && _filterPanel!="")CollapseOrdinaryFilters();
        if(!fromLibrary)Navigate(Page.Library,openBt:true);
        else
        {
            AbortMatch();
            HideDrawer();
            ShowLibraryLayer(true,true);
        }
        if(initial.Length>0)CloseBtBrowser();
        if(BtWorkspace.Content is not BtBrowser active)
        {
            var filter=new BtBrowseFilter(initial.Trim(),selectedGrade);
            if(fromLibrary && initial.Length==0 && selectedGrade==null)
            {
                var grade=P.FilterGrade??(_channel=="典藏"?QualityPolicy.ShelfGrade(_filter):null);
                int order=Array.IndexOf(Orders,_order);
                filter=filter with {Genre=_group,Region=_area,Period=_era,Order=BtOrders[Math.Max(0,order)],
                    Quality=BtListing.Tiers.FirstOrDefault(q=>BtListing.Label(q)==grade?.Title())};
            }
            active=new BtBrowser(_desk.BrowseBt,Search,filter,BuildBtFilters,SelectBt,CancelBtRead,_desk.GetBtPoster);
            BtWorkspace.Content=active;
        }
        else if(selectedGrade!=null)active.SetFilters(active.Filter with {Quality=selectedGrade});
        SetQuery(active.Filter.Query);
        UpdateSearchScope();
    }

    private void SelectBt(BtTitle? film,BtBrowseFilter filter)
    {
        if(ActiveBt==null || _leaving || InPlayer)return;
        if(film!=null){BtVersions(film,filter);return;}
        string term=filter.Query;
        if(BtDirectory.LooksLikeInput(term)){OpenBt(term);return;}
        if(!FilmSearch.IsSearchTerm(term)){Toast("请输入片名、磁力链接或支持的站点页面");return;}
        var (title,year)=FilmSearch.SplitTitle(term);
        var key=Display.Key(title);
        var feature=_desk.Features.FirstOrDefault(f=>Display.Key(f.Title)==key &&
            (year==0 || f.Year==year) && FilmSearch.IsSearchTerm(f.OriginalTitle));
        BtVersions(null,filter,feature?.OriginalTitle??title,feature?.Year??year);
    }

    private async void BtVersions(BtTitle? film,BtBrowseFilter filter,string? term=null,int year=0,string? page=null,bool fromStart=false,BtRouteContext? original=null)
    {
        if(_leaving || BtWorkspace.Content is not BtBrowser browser)return;
        var body=browser.ShowVersions(film?.Title??term??"BT 版本");
        if(film!=null)body.Children.Add(Paragraph(Display.Join(film.OriginalTitle,film.Year.ToString(),
            film.Minutes>0?$"{film.Minutes} 分钟":null,film.UpgradeFrom>0?$"原片实测 {film.UpgradeFrom}p":null)));
        body.Children.Add(Paragraph("站点标称画质和做种数仅供参考。俄站版本可能含俄语配音。"));
        using var reading=_btRead=new CancellationTokenSource();
        var token=reading.Token;
        var directory=new BtDirectory(_desk.Http);
        var seen=new HashSet<string>();
        var context=new BtRouteContext(term==null?film:null);
        var lookups=new List<Task>();
        async Task Lookup(string name,Func<Task<BtOption[]>> read,BtListing? listing=null)
        {
            var result=new StackPanel();
            body.Children.Add(result);
            result.Children.Add(Paragraph("正在查询 "+name+"…"));
            try
            {
                var options=await read();
                if(token.IsCancellationRequested || _leaving)return;
                result.Children.Clear();
                context.Remember(options,listing);
                foreach(var option in options.Where(o=>filter.Allows(film,o.Quality) && seen.Add(o.Magnet))
                    .OrderByDescending(o=>BtListing.Bit(o.Quality)).ThenByDescending(o=>o.Seeds))
                {
                    var label=Display.Join(option.Quality==""?null:"标称 "+BtListing.Label(option.Quality),
                        option.Provider,option.Size,option.Seeds is {} n?$"做种 {n}":null);
                    var known=original?.KnownListing(option);
                    result.Children.Add(BtRow(label,option.Name,()=>BtConfirm(option,known!=null?original!:context,
                        ()=>browser.Back(),known??listing,browser,fromStart)));
                }
                if(result.Children.Count==0)result.Children.Add(Paragraph(name+" 暂无其他匹配的高清版本。"));
            }
            catch(Exception e)
            {
                if(token.IsCancellationRequested || _leaving)return;
                result.Children.Clear();
                string issue=e is InvalidDataException && e.Message.StartsWith("站点暂时限流")?e.Message:
                    e is OperationCanceledException?"查询超时。":"站点暂时不可用或页面已变更。";
                result.Children.Add(Paragraph(name+"  ·  "+issue));
            }
        }
        if(page!=null)
            lookups.Add(Lookup(BtDirectory.Host(page),()=>directory.ResolveAsync(page,null,token)));
        else if(term!=null)
        {
            lookups.Add(Lookup("Rutor",()=>directory.SearchAsync(term,year,true,token)));
            lookups.Add(Lookup("NNM-Club",()=>directory.SearchNnmAsync(term,year,token)));
            if(!filter.Russian && filter.Quality!="1440p")lookups.Add(Lookup("YTS",()=>directory.SearchAsync(term,year,false,token)));
        }
        else if(film!=null)
        {
            foreach(var item in film.Listings.Where(l=>filter.Includes(film,l)))
                lookups.Add(Lookup(item.Provider,()=>directory.BrowseVersionsAsync(item,token),item));
            body.Children.Add(ActionButton("搜索更多版本",()=>BtVersions(film,filter,film.OriginalTitle,film.Year,fromStart:fromStart,original:context),"Secondary"));
        }
        await Task.WhenAll(lookups);
        if(_btRead==reading)_btRead=null;
    }

    private void OpenSavedBt(Film movie,bool fromStart)
    {
        if(BtWatchlist.IsLocalFile(movie)){PickTorrent(fromStart);return;}
        if(BtWatchlist.Magnet(movie) is {} magnet){OpenBt(magnet,fromStart);return;}
        string query=movie.Title+" "+movie.Year;
        BtLibrary(query);
        var title=BtTitles.FirstOrDefault(t=>t.Year==movie.Year &&
            t.Listings.Any(l=>"bt-film:"+Links.Hash(l.Url)==movie.Id));
        if(title!=null)BtVersions(title,new(),fromStart:fromStart);
    }

    private void OpenBt(string input,bool fromStart=false)
    {
        if(InPlayer)LeaveMovie();
        AbortMatch();
        if(BtDirectory.Host(input)!="")
        {
            if(BtWorkspace.Visibility!=Visibility.Visible || BtWorkspace.Content==null)BtLibrary();
            else if(Shade.Visibility==Visibility.Visible)HideDrawer();
            BtVersions(null,new(),page:input,fromStart:fromStart);
            return;
        }
        if(input.StartsWith("magnet:",StringComparison.OrdinalIgnoreCase))
        {
            if(BtDirectory.HashMagnet(input) is not {} magnet)
            {Toast("磁力链接缺少有效的 BTIH 标识。请换一个版本或打开 .torrent 文件。");return;}
            BtConfirm(new BtOption("磁力链接  ·  "+magnet[^8..],"BT","",input),new(null),OpenPanel,fromStart:fromStart);
            return;
        }
        if(!Path.IsPathFullyQualified(input) || input.Length<4 || !char.IsAsciiLetter(input[0]) ||
            input[1]!=':' || input.AsSpan(2).Contains(':') || !input.EndsWith(".torrent",StringComparison.OrdinalIgnoreCase) ||
            !File.Exists(input)){Toast("请选择本机磁盘上的 .torrent 文件");return;}
        BtConfirm(new BtOption(Path.GetFileNameWithoutExtension(input),"本机种子","",input),new(null),OpenPanel,fromStart:fromStart);
    }

    private void PickTorrent(bool fromStart=false)
    {
        var picker=new OpenFileDialog{Title="打开 BT 种子",Filter="BT 种子|*.torrent",Multiselect=false};
        if(picker.ShowDialog(this)==true)OpenBt(picker.FileName,fromStart);
    }

    private void BtConfirm(BtOption option,BtRouteContext context,Action back,BtListing? listing=null,BtBrowser? browser=null,bool fromStart=false)
    {
        if(browser==null)ShowDrawer("BT 播放");
        var body=browser?.ShowConfirmation()??DrawerBody;
        var film=context.Title;
        body.Children.Add(Label(film?.Title??option.Name,"Heading",true));
        if(film!=null)body.Children.Add(Paragraph(option.Name));
        body.Children.Add(Paragraph(option.Description));
        body.Children.Add(Paragraph("点「开始 BT 播放」后会连接公开 P2P 网络，目录资源还会使用公共 Tracker。其他节点可见你的 IP，播放时可能上传已收到的分片。只播放有权分享的内容。"));
        body.Children.Add(Paragraph("只选正片，跳过样片和附件。安全检查通过后才会缓存和播放视频分片。临时文件可能占用整片大小的磁盘空间，退出播放时清理。开启「记住观看进度」后可续播。点右上角的「想看」才会收藏。"));
        var actions=new WrapPanel();
        actions.Children.Add(ActionButton("开始 BT 播放",()=>StartBt(option,context,listing,fromStart:fromStart),"Strong"));
        if(browser==null)actions.Children.Add(ActionButton("返回",()=>ReturnToDrawer(back),"Link"));
        body.Children.Add(actions);
    }

    internal void StartBt(BtOption option,BtRouteContext context,BtListing? listing,bool replace=false,bool fromStart=false)
    {
        if(_leaving || InPlayer!=replace || App.BackgroundCheck)return;
        var film=context.Title;
        string id="bt:"+Guid.NewGuid().ToString("N");
        string input=option.Provider is "Rutor" or "NNM-Club" or "YTS"
            ?Togata.Torrent.TorrentPlayback.DirectoryMagnet(option.Magnet):option.Magnet;
        var source=new MovieSource {Url=id,Label=option.Description,TorrentInput=input,TorrentOption=option.Provider is "Rutor" or "NNM-Club" or "YTS"?option:null};
        var movie=new Film {Title=film?.Title??Display.Limit(option.Name,120),Id=id,OriginalTitle=film?.OriginalTitle??"",
            Year=film?.Year??0,Origin=Origin.Personal,Sources=[source]};
        if(source.TorrentOption!=null)context.Retain(option,listing);
        _btViewing=listing==null?null:(id,listing,option);
        Play(movie,source,fromStart:fromStart || replace,btRoutes:context);
    }
}
