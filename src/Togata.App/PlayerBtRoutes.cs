namespace Togata.App;

// Keep directory suggestions in the temporary playback session only. They
// must not enter MovieSource ranking, automatic retries or saved history.
internal sealed class BtRouteContext(BtTitle? title, Film? card=null)
{
    internal BtTitle? Title {get;}=title;
    internal Film? Card {get;set;}=card;
    internal List<(BtOption Option,BtListing? Listing)> Rows {get;}=[];
    internal (MovieSource Source,double Position,double Duration)? PreviousDirect {get;set;}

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

    internal void SwitchToVerified(BtRouteContext context,BtEdition edition,double position,double duration)
    {
        if(_leaving || !InPlayer || App.BackgroundCheck || context.Card is not {} card)return;
        if(!_desk.Bt.For(card,DateTimeOffset.UtcNow).Any(s=>s.BtEdition==edition))
        {
            Player.InfoMessage("核验记录已失效，请重新选择 BT 版本。");
            return;
        }
        var session=edition.PlaybackSession(card);
        _btViewing=null;
        Play(session,session.Sources[0],startAt:position,markDuration:duration,btRoutes:context);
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

    private sealed record RouteMenuSnapshot(UIElement[] Items,double Offset,IInputElement? Focus);
    private RouteMenuSnapshot? _directRouteMenu,_btRouteMenu;
    private bool _confirmingBt;

    private RouteMenuSnapshot CaptureRouteMenu() =>
        new(SheetList.Children.Cast<UIElement>().ToArray(),SheetScroll.VerticalOffset,Keyboard.FocusedElement);

    private void RestoreRouteMenu(RouteMenuSnapshot snapshot)
    {
        SheetList.Children.Clear();
        foreach(var item in snapshot.Items)SheetList.Children.Add(item);
        _=Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Loaded,new Action(()=>
        {
            if(!Sheet.IsOpen || _menuAnchor!=LineButton || snapshot.Items.Length==0 ||
                !SheetList.Children.Contains(snapshot.Items[0]))return;
            SheetScroll.ScrollToVerticalOffset(snapshot.Offset);
            if(snapshot.Focus is UIElement focus && focus.IsVisible && focus.IsEnabled)focus.Focus();
            else FocusMenuOption();
        }));
    }

    private void BackFromBtConfirmation()
    {
        _confirmingBt=false;
        if(_btRouteMenu is not {} saved){RenderBtLines();return;}
        _btRouteMenu=null;
        SheetHeading.Text=_source?.TorrentInput==null?"BT 片源":"画质与线路";
        RestoreRouteMenu(saved);
    }

    private void BackFromBtList()
    {
        _btLookup?.Cancel();
        _showingBt=false;
        if(_directRouteMenu is not {} saved){RenderLines();return;}
        _directRouteMenu=null;
        SheetHeading.Text="画质与线路";
        RestoreRouteMenu(saved);
    }

    private bool BackRouteMenu()
    {
        if(_menuAnchor!=LineButton)return false;
        if(_confirmingBt){BackFromBtConfirmation();return true;}
        if(_showingBt && _source?.TorrentInput==null){BackFromBtList();return true;}
        return false;
    }

    private void ClearRouteMenuHistory()
    {
        _directRouteMenu=null;
        _btRouteMenu=null;
        _confirmingBt=false;
    }

    // The first level uses only the bundled directory and measurements.
    // Resolve public listings only when the viewer asks to see BT versions.
    private async void AddBtChoice(Film movie,MovieSource source)
    {
        _btLookup?.Cancel();
        using var lookup=_btLookup=CancellationTokenSource.CreateLinkedTokenSource(_lifetime.Token);
        var ct=lookup.Token;
        int version=_version;
        var slot=new StackPanel();
        SheetList.Children.Add(slot);
        int seconds=_state.Duration>0?(int)Math.Round(_state.Duration):
            source.DurationSeconds>0?source.DurationSeconds:movie.DurationSeconds;
        var card=movie with {DurationSeconds=seconds};
        try
        {
            var titles=await _desk.BtTitlesAsync.WaitAsync(ct);
            var title=await Task.Run(()=>BtRouteMatch.DirectoryTitle(card,titles),ct);
            if(ct.IsCancellationRequested || version!=_version || !Sheet.IsOpen || _menuAnchor!=LineButton)return;
            var verified=_desk.Bt.For(card,DateTimeOffset.UtcNow).ToArray();
            BtChoiceButton(title,verified,()=>
            {
                _directRouteMenu=CaptureRouteMenu();
                _btRoutes=new(title,card);
                RenderBtLines();
            },slot);
        }
        catch(OperationCanceledException) when(ct.IsCancellationRequested){}
        catch(Exception e){App.Log("BT matching "+e.GetType().Name);}
        finally { if(_btLookup==lookup)_btLookup=null; }
    }

    private void RememberDirect(BtRouteContext context)
    {
        if(_source is not {TorrentInput:null} source || _movie==null)return;
        double duration=_state.Duration>0?_state.Duration:context.Card?.DurationSeconds??0;
        double position=_finished?0:_scrub.Pending?.Target??_resume;
        context.Card=_movie with {DurationSeconds=(int)Math.Round(duration)};
        context.PreviousDirect=(source,position,duration);
    }

    private void ConfirmBtRoute(string name,string detail,string timeline,Action start)
    {
        _btRouteMenu=CaptureRouteMenu();
        _confirmingBt=true;
        SheetHeading.Text="切换 BT 线路";
        SheetList.Children.Clear();
        SheetScroll.ScrollToTop();
        Caption(name);
        Caption(detail);
        Caption(MainWindow.BtNotice);
        Caption(timeline+" 只取正片并检查分片，退出时清理临时文件。");
        Option("确认切换",start);
        Option(_source?.TorrentInput==null?"返回 BT 片源":"返回画质与线路",BackFromBtConfirmation,keepOpen:true);
        FocusMenuOption();
    }

    private void PickVerified(BtRouteContext context,BtEdition edition)
    {
        void Switch()
        {
            RememberDirect(context);
            if(context.PreviousDirect is {} prior)
                _owner.SwitchToVerified(context,edition,prior.Position,prior.Duration);
        }
        if(P.DirectVerifiedBt){Sheet.IsOpen=false;Switch();return;}
        var route=edition.Route;
        ConfirmBtRoute(context.Card!.Title,Display.Join("已核验 BT",route.Quality,edition.Listing.Provider),
            SameEdition(route)?"同版可继续当前进度。":"片长不同，将从头播放。",Switch);
    }

    private async void RenderBtLines(bool refresh=false)
    {
        if(_source is not {} source || _closing)return;
        _showingBt=true;
        bool fromDirect=source.TorrentInput==null;
        _btLookup?.Cancel();
        using var lookup=_btLookup=CancellationTokenSource.CreateLinkedTokenSource(_lifetime.Token);
        var ct=lookup.Token;
        int version=_version;
        bool Current()=>!ct.IsCancellationRequested && version==_version && Sheet.IsOpen && _menuAnchor==LineButton;
        var context=_btRoutes??=new(null);
        var title=context.Title;
        SheetHeading.Text=fromDirect?"BT 片源":"画质与线路";
        SheetList.Children.Clear();
        SheetScroll.ScrollToTop();
        if(fromDirect)
        {
            Option("← 返回画质与线路",BackFromBtList,keepOpen:true);
            Caption(Display.Join(context.Card?.Title,context.Card?.Year.ToString(),"选择版本后再切换"));
            if(!App.BackgroundCheck)FocusMenuOption();
        }
        else Caption(Display.Join(_failed?"未能播放":"当前线路",source.KnownSize?source.Quality:null,source.Label));
        var direct=new StackPanel();
        var peers=new StackPanel();
        SheetList.Children.Add(direct);
        SheetList.Children.Add(peers);
        HashSet<string> shown=[];
        int count=0,failed=0;
        if(fromDirect && context.Card is {} card)
        {
            foreach(var route in _desk.Bt.For(card,DateTimeOffset.UtcNow).OrderByDescending(s=>s.Rank))
            {
                if(route.BtEdition is not {} edition || !shown.Add(edition.Measurement.Fingerprint))continue;
                ++count;
                Option(Display.Join("已核验 BT",route.Quality,edition.Listing.Provider),
                    ()=>PickVerified(context,edition),detail:Display.Join($"{route.Width} × {route.Height}",
                        Display.Runtime(route.DurationSeconds),SameEdition(route)?"可继续播放":"从头播放"),
                    keepOpen:true,parent:direct);
            }
        }
        if(!fromDirect && !_playing && context.Card is {} original && context.PreviousDirect is {} previous)
        {
            shown.Add(previous.Source.Url);
            ++count;
            Option("返回原直连",()=>_owner.SwitchToDirect(original,previous.Source,previous.Position,previous.Duration),
                detail:Display.Join(previous.Source.Label,Display.Time(previous.Position)),parent:direct);
        }

        void AppendOptions()
        {
            foreach(var (option,listing) in BtRouteMatch.Alternatives(source,context.Rows))
            {
                if(BtRouteMatch.Fingerprint(option.Magnet) is not {} key || !shown.Add(key))continue;
                ++count;
                if(peers.Children.Count==0)Caption(title==null?"同次查询结果，请核对片名和年份":"其他 BT 版本，画质由站点标注",peers);
                BtOptionButton(option,()=>ConfirmBtRoute(option.Name,option.Description,"新版本将从头播放。",()=>
                {
                    RememberDirect(context);
                    _owner.StartBt(option,context,listing,replace:true);
                }),peers);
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
        if(!fromDirect)Option("打开其他磁力、种子或视频链接",_owner.OtherBtInput,parent:actions);
        try
        {
            if(refresh)context.Rows.RemoveAll(row=>row.Listing!=null);
            AppendOptions();
            if(title!=null || !fromDirect && context.Card!=null)
            {
                var listings=title?.Listings.Where(l=>refresh || !context.Rows.Any(r=>r.Listing==l)).ToArray()??[];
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
                        if(context.Card==null && title!=null)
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
                var queries=listings.Select(LoadDirectory);
                await Task.WhenAll(fromDirect?queries:queries.Append(LoadDirect()));
            }
            if(!Current())return;
            progress.Text=failed>0 && count==0 && fromDirect?"站点暂未响应，原线路未变，可重新检查。":
                failed>0 && count==0?"站点暂未响应，可重新检查。":
                count==0 && fromDirect?"暂未查到可切换的 BT 版本，原线路未变。":
                count==0?"暂未找到其他可选线路。":failed>0?"部分站点暂未响应。":"";
            if(progress.Text.Length==0)progress.Visibility=Visibility.Collapsed;
            if(title!=null || !fromDirect && context.Card!=null)Option("重新检查线路",()=>RenderBtLines(true),keepOpen:true,parent:actions);
        }
        finally { if(_btLookup==lookup)_btLookup=null; }
    }
}
