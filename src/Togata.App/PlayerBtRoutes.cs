namespace Togata.App;

// Keep directory suggestions in the temporary playback session only. They
// must not enter MovieSource ranking, automatic retries or saved history.
internal sealed class BtRouteContext(BtTitle? title, Film? card=null)
{
    internal BtTitle? Title {get;}=title;
    internal Film? Card {get;set;}=card;
    internal List<(BtOption Option,BtListing? Listing)> Rows {get;}=[];

    internal void Remember(BtOption[] options,BtListing? listing)
    {
        if(listing!=null)Rows.RemoveAll(x=>x.Listing==listing);
        Rows.AddRange(options.Select(option=>(option,listing)));
    }
}

public partial class MainWindow
{
    internal void OtherBtInput()
    {
        if(_leaving || !InPlayer || App.BackgroundCheck)return;
        LeaveMovie();
        OpenPanel();
    }

    internal void SwitchToDirect(Film film,MovieSource route,double position,double duration)
    {
        if(_leaving || !InPlayer || App.BackgroundCheck || route.TorrentInput!=null || route.BtEdition!=null)return;
        film=_desk.Grades.Current(film);
        if(film.Indexed || !_desk.Sources(film).Any(s=>s.Url==route.Url))
        {
            Player.InfoMessage("线路已过期，请在「画质」重新检查。");
            return;
        }
        _btViewing=null;
        Play(film,route,startAt:position,markDuration:duration);
    }
}

public partial class PlayerPane
{
    private BtRouteContext? _btRoutes;
    private CancellationTokenSource? _btLookup;

    private void ConfirmBtRoute(BtRouteContext context,BtOption option,BtListing? listing)
    {
        _btLookup?.Cancel();
        SheetHeading.Text="切换 BT 线路";
        SheetList.Children.Clear();
        SheetScroll.ScrollToTop();
        Caption(option.Name);
        Caption(option.Description);
        Caption(MainWindow.BtNotice);
        Caption("新版本将从头播放。只取正片并检查分片，退出时清理临时文件。");
        Option("确认切换",()=>_owner.StartBt(option,context,listing,replace:true));
        Option("返回画质与线路",()=>RenderBtLines(),keepOpen:true);
        FocusMenuOption();
    }

    private async void RenderBtLines(bool refresh=false)
    {
        if(_source is not {TorrentInput:not null} source || _closing)return;
        _btLookup?.Cancel();
        using var lookup=_btLookup=CancellationTokenSource.CreateLinkedTokenSource(_lifetime.Token);
        var ct=lookup.Token;
        int version=_version;
        bool Current()=>!ct.IsCancellationRequested && version==_version && Sheet.IsOpen && _menuAnchor==LineButton;
        var context=_btRoutes??=new(null);
        var title=context.Title;
        SheetHeading.Text="画质与线路";
        SheetList.Children.Clear();
        SheetScroll.ScrollToTop();
        Caption(Display.Join(_failed?"未能播放":"当前线路",source.KnownSize?source.Quality:null,source.Label));
        var direct=new StackPanel();
        var peers=new StackPanel();
        SheetList.Children.Add(direct);
        SheetList.Children.Add(peers);
        HashSet<string> shown=[];
        int count=0,failed=0;

        void AppendOptions()
        {
            foreach(var (option,listing) in BtRouteMatch.Alternatives(source,context.Rows))
            {
                if(BtRouteMatch.Fingerprint(option.Magnet) is not {} key || !shown.Add(key))continue;
                ++count;
                if(peers.Children.Count==0)Caption(title==null?"同次查询结果，请核对片名和年份":"其他 BT 版本，画质由站点标注",peers);
                BtOptionButton(option,()=>ConfirmBtRoute(context,option,listing),peers);
            }
        }
        void AppendDirect(Film film)
        {
            foreach(var route in _desk.Sources(film).Where(s=>s.TorrentInput==null && s.BtEdition==null &&
                Catalog.SameCut(film.DurationSeconds,s.DurationSeconds)))
            {
                if(!shown.Add(route.Url))continue;
                if(direct.Children.Count==0)Caption("片库直连",direct);
                ++count;
                var size=route.KnownSize?route.Quality:"画质待核实";
                Option(Display.Join(size,route.Label),()=>
                {
                    double pos=_finished || !SameEdition(route)?0:_scrub.Pending?.Target??_resume;
                    _owner.SwitchToDirect(film,route,pos,_state.Duration);
                },detail:Display.Join(route.Format,Display.Runtime(route.DurationSeconds),
                    !SameEdition(route)?"从头播放":null),parent:direct);
            }
        }
        var progress=new TextBlock{FontSize=12,Margin=new Thickness(9,6,8,6),
            Foreground=(Brush)FindResource("Subtle"),Text="正在检查其他线路…",TextWrapping=TextWrapping.Wrap};
        SheetList.Children.Add(progress);
        var actions=new StackPanel();
        SheetList.Children.Add(actions);
        Option("打开其他磁力、种子或视频链接",_owner.OtherBtInput,parent:actions);
        try
        {
            if(refresh)context.Rows.RemoveAll(row=>row.Listing!=null);
            AppendOptions();
            if(title!=null)
            {
                var listings=title.Listings.Where(l=>refresh || !context.Rows.Any(r=>r.Listing==l)).ToArray();
                var directory=new BtDirectory(_desk.Http);
                async Task LoadDirectory(BtListing listing)
                {
                    try
                    {
                        var options=await directory.ResolveAsync(listing.Url,listing,ct);
                        if(!Current())return;
                        context.Remember(options,listing);
                        AppendOptions();
                    }
                    catch(Exception e) { if(!ct.IsCancellationRequested){failed++;App.Log("BT directory "+e.GetType().Name);} }
                }
                async Task LoadDirect()
                {
                    try
                    {
                        if(context.Card==null)
                        {
                            var films=_desk.PublicFilms.Concat(_desk.Features).Concat(_desk.DirectoryFilms).ToArray();
                            var match=await Task.Run(()=>BtRouteMatch.LibraryCard(title,films),ct);
                            if(!Current())return;
                            context.Card=match;
                        }
                        if(context.Card is not {} card)return;
                        AppendDirect(_desk.Grades.Resolve(card));
                        if(_desk.ActiveRules.Length==0 || (!refresh && direct.Children.Count>0))return;
                        await foreach(var film in _desk.Finder.ResolveAsync(card with {Indexed=true},_desk.ActiveRules,ct))
                        {
                            if(!Current())return;
                            AppendDirect(film);
                        }
                    }
                    catch(Exception e) { if(!ct.IsCancellationRequested){failed++;App.Log("BT alternate "+e.GetType().Name);} }
                }
                await Task.WhenAll(listings.Select(LoadDirectory).Append(LoadDirect()));
            }
            if(!Current())return;
            progress.Text=count==0 ? "暂未找到其他可选线路。":failed>0?"部分站点暂未响应。":"";
            if(progress.Text.Length==0)progress.Visibility=Visibility.Collapsed;
            if(title!=null)Option("重新检查线路",()=>RenderBtLines(true),keepOpen:true,parent:actions);
        }
        finally { if(_btLookup==lookup)_btLookup=null; }
    }
}
