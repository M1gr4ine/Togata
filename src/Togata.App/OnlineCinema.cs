using System.Diagnostics;
using System.Windows.Automation;
using System.Windows.Media.Animation;

namespace Togata.App;

public partial class MainWindow
{
    private const int SheetSize=36;
    private string _channel="精选",_group="全部类型",_area="不限地区",_era="不限年代";
    private int _pageNumber=1;
    private string _order="默认顺序";
    private string _filterPanel="";
    private bool _browseBusy;
    private int _pages=1;
    private readonly Dictionary<int,List<Film>> _onlinePages=[];
    private CancellationTokenSource? _browsing;
    private List<Film> _catalogPage=[];
    private bool HasOnline => P.Online && _desk.ActiveRules.Length>0;
    private bool HasFeatures => HasOnline && _desk.Features.Count>0;
    private SourceRule[] LiveRules => _desk.ActiveRules.Where(r=>!r.DirectoryOnly).ToArray();
    private bool HasDirectory => _desk.DirectoryFilms.Count>0;
    private string DefaultChannel => P.QualityLocked ? "典藏" : LiveRules.Length==0 && HasDirectory ? "片源目录" :
        HasFeatures ? "精选" : LiveRules.Length>0 ? "在线" : "典藏";

    private void ChooseChannel(string channel,string genre="全部类型")
    {
        _channel=channel;
        _order="默认顺序";_filterPanel="";
        _group=genre;
        _area="不限地区";
        _era="不限年代";
        _pageNumber=1;
        _onlinePages.Clear();
        if (channel=="本机") _filter="本机与片单";
        else if (channel=="典藏") _filter="全部";
        else _filter="";
        Navigate(Page.Library);
    }
    private void SelectChannel(object sender,RoutedEventArgs e)=>ChooseChannel(DefaultChannel);

    private void StopCatalog()
    {
        _browsing?.Cancel(); _browsing?.Dispose();
        _browsing=null;
        _browseBusy=false;
    }
    private void CinemaPage()
    {
        Suggestions.Children.Clear();
        ListActions.Children.Clear();
        CinemaFilters.Visibility=Visibility.Visible;
        CinemaFilters.Children.Clear();
        ListTitle.Text="片库";
        var channels=new[]{"精选","在线","片源目录","典藏","已核实","本机"}.Where(name=>name switch
        {
            "精选"=>HasFeatures && (!P.QualityLocked || Filtered(_desk.Features).Any()),
            "在线"=>!P.QualityLocked && LiveRules.Length>0,
            "片源目录"=>HasDirectory && (!P.QualityLocked || Filtered(_desk.DirectoryFilms).Any()),
            "已核实"=>P.QualityLocked && P.Remember && (HasOnline || P.SearchArchive), _=>true
        }).ToArray();
        if (!channels.Contains(_channel))
        {
            _channel=DefaultChannel; _group="全部类型"; _filter="全部"; _pageNumber=1;
            _area="不限地区"; _era="不限年代"; _order="默认顺序"; _filterPanel="";
        }
        foreach (var name in channels)
        {
            var tab=TextTab(name,()=>ChooseChannel(name),name==_channel);
            tab.FontSize=15;
            tab.Padding=new(14,6,14,6);
            ListActions.Children.Add(tab);
        }
        if (_channel=="本机")
        {
            ListActions.Children.Add(ActionButton("导入",OpenPanel,"Secondary"));
            var imports=Filtered(P.Imports).ToList();
            ListSubtitle.Text=P.QualityLocked?$"已核实 {P.Quality.Title()}    ·    {imports.Count} 部":"本机文件和导入片单";
            RenderMovies(imports,false);
            return;
        }
        if (_channel=="典藏")
        {
            foreach(string category in new[]{"全部","4K","2K","1080p","720p","海外","有声轨","长片","华语经典","短片","随片字幕","弹幕索引"})
                Suggestions.Children.Add(TextTab(category,()=>ShowCollection(category),category==_filter));
            if(_filter=="弹幕索引")
            {
                var indexed=Filtered(CommentProvider.IndexedMovies(_desk.CommentIndex,_desk.Films,HasFeatures?_desk.Features:[])).ToList();
                ListSubtitle.Text=$"{indexed.Count} 部有匹配记录。播放时按 D 读取，实际条数以平台返回为准。";
                RenderMovies(indexed,false);
                return;
            }
            var grade=QualityPolicy.ShelfGrade(_filter);
            var list=Filtered(_desk.Films).Where(f=>grade is { } target
                ? QualityPolicy.ShelfRoute(f,target,f.Sources)!=null : _filter switch
            {
                "有声轨"=>f.HasAudio,
                "海外"=>f.Origin==Origin.Classics && !ChineseTitles.Contains(f.Title),
                "长片"=>f.DurationSeconds>=2400,
                "华语经典"=>f.Origin==Origin.Classics && ChineseTitles.Contains(f.Title),
                "短片"=>f.DurationSeconds is >0 and <2400,
                "随片字幕"=>f.Subtitles.Length>0,
                _=>true
            }).ToList();
            if(grade!=null) list=list.OrderByDescending(f=>f.HasAudio).ThenByDescending(f=>f.Subtitles.Length>0).ToList();
            _pages=Math.Max(1,(list.Count+SheetSize-1)/SheetSize);
            _pageNumber=Math.Clamp(_pageNumber,1,_pages);
            _catalogPage=list.Skip((_pageNumber-1)*SheetSize).Take(SheetSize).ToList();
            ListSubtitle.Text=P.QualityLocked?$"只看 {P.Quality.Title()}    ·    {list.Count} 部":
                grade!=null?$"{list.Count} 部   ·   点海报以 {_filter} 播放，仅限本次":
                _filter=="有声轨"?$"{list.Count} 部标有音轨，部分默片仅有配乐":
                _filter=="随片字幕"?$"{list.Count} 部有字幕，含在线 CC":$"开放电影与银幕经典    {list.Count} 部";
            DrawPage();
            return;
        }
        void Changed()
        {
            _pageNumber=1;
            _onlinePages.Clear();
            Navigate(Page.Library);
        }
        var bar=new WrapPanel{Margin=new Thickness(-3,0,0,0)};
        var choices=new WrapPanel{Margin=new Thickness(-7,11,0,1)};
        CinemaFilters.Children.Add(bar);
        CinemaFilters.Children.Add(choices);
        void Row(string name,IEnumerable<string> source,string selected,Action<string> select)
        {
            var items=source.ToArray();
            var control=ActionButton("",()=>
            {
                _filterPanel=_filterPanel==name?"":name;
                CinemaPage();
            },"Flat");
            bool open=name==_filterPanel;
            bool changed=items[0]!=selected;
            var caption=new StackPanel {Orientation=Orientation.Horizontal};
            var label=Label(selected);
            label.FontWeight=changed||open?FontWeights.SemiBold:FontWeights.Normal;
            caption.Children.Add(label);
            var chevron=new LineIcon("down",14){Margin=new Thickness(9,3,0,0)};
            if(open) chevron.LayoutTransform=new RotateTransform(180);
            caption.Children.Add(chevron);
            control.Content=caption;
            control.Padding=Material?new Thickness(15,8,13,8):new Thickness(5,7,7,7);
            control.Margin=new Thickness(0,0,Material?10:21,0);
            control.Foreground=BrushOf(changed||open?"Accent":"Bright");
            control.Background=Material?Paint(open||changed?"#FFD9C8":"#F4E7DF"):Brushes.Transparent;
            control.ToolTip=name;
            AutomationProperties.SetName(control,"筛选"+name+"，"+selected);
            bar.Children.Add(control);
            if(!open) return;
            foreach(var item in items) choices.Children.Add(TextTab(item,()=>
            {
                _filterPanel="";
                if (item!=selected) select(item); else CinemaPage();
            },item==selected));
        }
        var groups=_channel=="精选"?new[]{"全部类型","剧情","科幻","动作","动画","喜剧","爱情","犯罪","悬疑","战争","奇幻","冒险","恐怖","纪录"}:
            new[]{"全部类型"}.Concat(CinemaIndex.Genres);
        if (_channel!="片源目录" || _desk.DirectoryFilms.Any(f=>f.Genres.Length>0))
            Row("类型",groups,_group,value=>{_group=value;Changed();});
        Row("地区",["不限地区","华语","香港","台湾","日本","韩国","美国","英国","法国","欧美","印度","其他"],_area,
            value=>{ _area=value; _pageNumber=1; Navigate(Page.Library); });
        Row("年代",["不限年代","近两年","2020 年代","2010 年代","2000 年代","90 年代","更早"],_era,
            value=>{ _era=value; _pageNumber=1; Navigate(Page.Library); });
        Row("排序",_channel=="片源目录"?["默认顺序","较新上映","较早上映"]:
            ["默认顺序","较新上映","较早上映","片长由短到长","片长由长到短"],_order,
            value=>{ _order=value; if(_channel!="在线") _pageNumber=1; Navigate(Page.Library); });
        choices.Visibility=Visible(choices.Children.Count>0);
        if (_channel is "精选" or "片源目录" or "已核实")
        {
            IEnumerable<Film> catalog=_channel switch { "精选"=>_desk.Features, "已核实"=>RecentGrades, _=>_desk.DirectoryFilms };
            var selection=ArrangeMovies(Filtered(catalog).Where(f=>(_group=="全部类型" || f.Genres.Any(g=>g.Contains(_group))) && InFilters(f))).ToList();
            _pages=Math.Max(1,(selection.Count+SheetSize-1)/SheetSize);
            _pageNumber=Math.Clamp(_pageNumber,1,_pages);
            _catalogPage=selection.Skip((_pageNumber-1)*SheetSize).Take(SheetSize).ToList();
            ListSubtitle.Text=P.QualityLocked?
                Display.Join($"只看 {P.Quality.Title()}    ·    {selection.Count:N0} 部",_channel=="已核实"?"近期核实的在线版本，可搜片名继续查找":""):
                _channel=="精选"?$"{selection.Count:N0} 部电影":$"{selection.Count:N0} 部    ·    点开匹配实际画质";
            DrawPage();
            return;
        }
        if (_browseBusy){DrawPage();return;}
        if (_onlinePages.TryGetValue(_pageNumber,out var loaded))
        {
            _catalogPage=loaded;
            DrawPage();
        }
        else FetchPage();
    }

    private IEnumerable<Film> ArrangeMovies(IEnumerable<Film> films) => _order switch
    {
        "较新上映"=>films.OrderByDescending(f=>f.Year),
        "较早上映"=>films.OrderBy(f=>f.Year),
        "片长由短到长"=>films.OrderBy(f=>f.DurationSeconds<=0?int.MaxValue:f.DurationSeconds),
        "片长由长到短"=>films.OrderByDescending(f=>f.DurationSeconds),
        _=>films
    };
    private bool InFilters(Film f) => CinemaIndex.InRegion(f.Region,_area) && CinemaIndex.InPeriod(f.Year,_era);
    private FrameworkElement Pager()
    {
        var line=new StackPanel {Orientation=Orientation.Horizontal};
        var prev=GlyphButton("left","上一页",()=>MovePage(-1),17,null,32);
        prev.IsEnabled=_pageNumber>1;
        line.Children.Add(prev);
        var indicator=ActionButton(_channel=="在线"&&_group=="全部类型"?$"第 {_pageNumber} 页":$"{_pageNumber}   /   {_pages}",JumpToPage,"Link");
        indicator.IsEnabled=!_browseBusy && _pages>1;
        indicator.ToolTip="跳转页码";
        AutomationProperties.SetName(indicator,$"跳转页码，当前第 {_pageNumber} 页");
        indicator.Margin=new(4,0,4,0);
        line.Children.Add(indicator);
        var next=GlyphButton("right","下一页",()=>MovePage(1),17,null,32);
        next.IsEnabled=!_browseBusy && _pageNumber<_pages;
        line.Children.Add(next);
        return line;
    }
    private void JumpToPage()
    {
        AbortMatch();
        ShowDrawer("跳到哪一页？");
        var edit=Input("页码",$"可输入 1 到 {_pages}，当前是第 {_pageNumber} 页");
        edit.MaxLength=6;
        edit.Text=_pageNumber.ToString();
        var hint=Paragraph("");
        hint.Foreground=BrushOf("Accent");
        void Go(int target)
        {
            if(target<1 || target>_pages){hint.Text=$"请输入 1 到 {_pages} 之间的页码。";return;}
            HideDrawer();MovePage(target-_pageNumber);
        }
        void SubmitPage()=>Go(int.TryParse(edit.Text,out var n)?n:0);
        edit.KeyDown+=(_,e)=>{if(e.Key==Key.Enter){e.Handled=true; SubmitPage();}};
        var row=new WrapPanel();
        row.Children.Add(ActionButton("跳转",SubmitPage,"Strong"));
        row.Children.Add(ActionButton("第一页",()=>Go(1),"Link"));
        if(_channel!="在线"||_group!="全部类型") row.Children.Add(ActionButton("最后一页",()=>Go(_pages),"Link"));
        DrawerBody.Children.Add(row);
        DrawerBody.Children.Add(hint);
        if(!App.BackgroundCheck) {edit.Focus();edit.SelectAll();}
    }
    private void MovePage(int delta)
    {
        int number=Math.Clamp(_pageNumber+delta,1,Math.Max(1,_pages));
        if (number==_pageNumber) return;
        _pageNumber=number;
        Navigate(Page.Library);
    }
    private void DrawPage()
    {
        var list=_channel=="在线"?ArrangeMovies(_catalogPage.Where(InFilters)).ToList():_catalogPage;
        if (_channel=="在线")
            ListSubtitle.Text=_browseBusy ? $"正在汇集 {Math.Min(12,LiveRules.Length)} 个片源    ·    {list.Count} 部" :
                list.Count==_catalogPage.Count ? $"本页 {list.Count} 部    ·    点开检查线路" :
                $"本页 {_catalogPage.Count} 部中有 {list.Count} 部符合筛选";
        TopPager.Child=Pager();
        EndPager.Child=list.Count>=12?Pager():null;
        RenderMovies(list,_browseBusy);
        if (list.Count==0 && !_browseBusy && !P.QualityLocked)
        {
            EmptyTitle.Text=_channel=="在线" && _catalogPage.Count==0?"这一页暂时没有片目":"没有匹配这些条件的电影";
            EmptyHint.Text=_channel=="在线"?"筛选只作用于当前页。可以换一页、选其他类型，或直接搜片名。":"可以换个年代，或直接搜片名。";
            EmptyAction.Content=_channel=="在线"?"重试本页":"清除筛选";
        }
    }
    private async void FetchPage()
    {
        StopCatalog();
        _browsing=new CancellationTokenSource();
        var token=_browsing.Token;
        var query=_group=="全部类型"?"综合":_group;
        _browseBusy=true;
        _catalogPage=[];
        _pages=_pageNumber;
        DrawPage();
        var pages=new List<FeedPage>();
        try
        {
            var now=Stopwatch.StartNew();
            await foreach(var part in _desk.Index.BrowseAsync(LiveRules,query,_pageNumber,token))
            {
                if(token.IsCancellationRequested) return;
                pages.Add(part);
                _pages=Math.Max(_pages,Math.Min(100000,part.Pages));
                if(part.Films.Count==0) continue;
                // Commit the first successful covers at once. Keep their positions when other providers finish.
                if (_catalogPage.Count==0)
                {
                    _catalogPage=part.Films.DistinctBy(f=>f.Identity).ToList();
                    if (!InPlayer) DrawPage();
                    App.Log($"catalog first rows={_catalogPage.Count} elapsed={now.ElapsedMilliseconds}");
                }
            }
            if(token.IsCancellationRequested) return;
            var byId=Catalog.Merge(pages.SelectMany(p=>p.Films)).ToDictionary(f=>f.Identity);
            var distinct=pages.SelectMany(p=>p.Films).DistinctBy(f=>f.Identity).Select(f=>byId[f.Identity]).ToList();
            _catalogPage=distinct;
            if(_catalogPage.Count>0)
            {
                _onlinePages[_pageNumber]=_catalogPage;
                if (_onlinePages.Count>6)
                    _onlinePages.Remove(_onlinePages.Keys.MaxBy(k=>Math.Abs(k-_pageNumber)));
            }
            App.Log($"catalog merged={distinct.Count} elapsed={now.ElapsedMilliseconds}");
        }
        catch(OperationCanceledException) when (token.IsCancellationRequested) {}
        catch(Exception e){ App.Log("catalog error "+e.GetType().Name); }
        finally
        {
            if(!token.IsCancellationRequested)
            {
                _browseBusy=false;
                if (!InPlayer) DrawPage();
            }
        }
    }
    private void ReloadPage()
    {
        _desk.Index.Reset();
        _onlinePages.Remove(_pageNumber);
        Navigate(Page.Library);
    }
    private Button TextTab(string text,Action click,bool selected)
    {
        var b=ActionButton(text,click,"Flat");
        b.Padding=new Thickness(11,7,11,7);
        b.Margin=new Thickness(0,0,1,1);
        b.FontWeight=selected?FontWeights.SemiBold:FontWeights.Normal;
        b.FontSize=13;
        b.Foreground=BrushOf(selected?"Accent":"Subtle");
        if(selected && Material) b.Background=Paint("#FFDACA");
        return b;
    }

    // Resolve on purposeful hover or click. Only a verified route can enter the player.
    private CancellationTokenSource? _matching;
    private Film? _seed,_verified;
    private long _matchStart;
    private double? _matchPosition, _matchDuration;
    private bool _taking, _detailsRequested, _startedHere, _restartHere;
    private readonly DispatcherTimer _choose = new(){Interval=TimeSpan.FromMilliseconds(530)};
    private string MatchId=>_seed?.Identity??"";
    private void AbortMatch()
    {
        _choose.Stop();
        _matching?.Cancel();
        _matching?.Dispose();
        _matching=null;
        _seed=_verified=null;
        _matchPosition=_matchDuration=null;
        _taking=_detailsRequested=_startedHere=_restartHere=false;
        if (Resolving!=null) Resolving.Visibility=Visibility.Collapsed;
    }
    private void CancelLookup(object sender,RoutedEventArgs e)=>AbortMatch();
    private void FocusIndex(Film f,int delay=430)
    {
        if (!HasOnline || !P.Warmup || _taking || _detailsRequested || _startedHere || InPlayer) return;
        Resolve(f,delay,false,false,false);
    }
    private void Resolve(Film f,int delay,bool play,bool details,bool restart,double? startAt=null,double? markDuration=null)
    {
        if (play||details) _delay.Stop();
        if (!HasOnline)
        {
            Toast("请先在片源与设置中启用在线片源。");
            return;
        }
        if (!f.Indexed || _leaving) return;
        bool resuming=MatchId==f.Identity && _matching!=null && Environment.TickCount64-_matchStart<52000;
        if (!resuming || (play||details) && _matchingDelay)
        {
            AbortMatch();
            _matching=new CancellationTokenSource();
            _matchStart=Environment.TickCount64;
            _seed=f;
            _matchingDelay=delay>0;
            _matchComplete=false;
            resuming=false;
        }
        if (play||details)
        {
            _matchClick=Stopwatch.GetTimestamp();
            _taking=play;
            _detailsRequested=details;
            _restartHere=restart;
            _matchPosition=startAt;
            _matchDuration=markDuration;
            if (play && (_verified==null || !_matchComplete))
            {
                MatchTitle.Text=f.Title;
                MatchCaption.Text=Display.Join(f.Year>0?f.Year.ToString():"", "正在匹配 "+(P.Quality==QualityMode.Highest?"最高可用画质":P.Quality.Title()));
                Resolving.Visibility=Visibility.Visible;
                if (!App.BackgroundCheck) CancelMatchButton.Focus();
            }
            if (_verified!=null) PresentVerified(_matchComplete);
        }
        if (!resuming) _=CollectAsync(f,delay,_matching!.Token);
    }
    private long _matchClick;
    private bool _matchingDelay, _matchComplete;
    private async Task CollectAsync(Film f,int delay,CancellationToken token)
    {
        try
        {
            if(delay>0) await Task.Delay(delay,token);
            if(token.IsCancellationRequested) return;
            _matchingDelay=false;
            await foreach(var item in _desk.Finder.ResolveAsync(f,_desk.ActiveRules,token,P.Quality.Target()))
            {
                if (token.IsCancellationRequested) return;
                _verified=item;
                _desk.Grades.Remember(item);
                UpdateCoverGrades(item);
                if (!_startedHere && !InPlayer && P.Warmup) _desk.Warm(item,0);
                PresentVerified(false);
            }
        }
        catch(OperationCanceledException) when(token.IsCancellationRequested) { return; }
        catch(Exception e){ App.Log("match "+e.GetType().Name); }
        if (token.IsCancellationRequested) return;
        _matchComplete=true;
        if (_verified!=null) PresentVerified(true);
        else
        {
            bool open=_taking||_detailsRequested;
            bool panel=_detailsRequested && !_taking && _detail?.Identity==f.Identity;
            AbortMatch();
            if (!open || _leaving) return;
            if(panel){Details(f,true,true);return;}
            ShowDrawer(f.Title);
            AddHeading("没找到这个版本的可播正片");
            DrawerBody.Children.Add(Paragraph("网站可能调整了片名或播放地址。可按片名查看其他年份和版本。"));
            DrawerBody.Children.Add(ActionButton("搜索全部版本",()=>Submit(f.Title),"Strong"));
            DrawerBody.Children.Add(ActionButton("重新检查",()=>{_desk.Grades.Clear(); _desk.Finder.Reset(); HideDrawer(); Resolve(f,0,true,false,false);}));
        }
    }
    private void PresentVerified(bool ready)
    {
        if (_verified==null || _leaving) return;
        if(_startedHere)
        {
            if (InPlayer) Player.MergeAvailable([_verified]);
            return;
        }
        if (_taking)
        {
            var routes=_desk.Sources(_verified);
            var first=P.QualityLocked?QualityPolicy.CheckedRoute(_verified,P.Quality,routes):
                routes.FirstOrDefault(s=>P.Quality.Matches(s) && Catalog.SameCut(_verified.DurationSeconds,s.DurationSeconds));
            if (P.QualityLocked && first==null)
            {
                _choose.Stop();
                string available=QualityPolicy.Available(routes);
                MatchCaption.Text=Display.Join(available.Length>0?"已找到 "+available:"","正在查找 "+P.Quality.Title());
                if (!_matchComplete) return;
                _taking=false;
                Resolving.Visibility=Visibility.Collapsed;
                Details(_verified);
                Toast("没有核实到 "+P.Quality.Title()+" 的同版正片，请手动选其他画质。");
                return;
            }
            first??=routes.FirstOrDefault();
            if (first==null)
            {
                if (_matchComplete) { AbortMatch();Toast("没有可用的线路"); }
                return;
            }
            if (!Catalog.SameCut(_verified.DurationSeconds,first.DurationSeconds))
            {
                if (!ready) return;
                _taking=false;
                _choose.Stop();
                Resolving.Visibility=Visibility.Collapsed;
                Details(_verified);
                Toast("片长有差异，请在详情中确认版本。");
                return;
            }
            if (!ready && (P.Quality==QualityMode.Highest ? first.Rank<2160 || !first.KnownSize : !P.Quality.Matches(first)))
            {
                if(!_choose.IsEnabled)
                {
                    _choose.Interval=TimeSpan.FromMilliseconds(first.Rank>=1080?420:810);
                    _choose.Start();
                }
                MatchCaption.Text=Display.Join(first.KnownSize?first.Quality:"",P.Quality==QualityMode.Highest?"正在比较画质":"正在匹配 "+P.Quality.Title());
                return;
            }
            _choose.Stop();
            _taking=false;
            _startedHere=true;
            Resolving.Visibility=Visibility.Collapsed;
            double wait=Stopwatch.GetElapsedTime(_matchClick).TotalMilliseconds;
            App.Log($"match selected after={wait:F0} width={first.Width} count={_verified.Sources.Length}");
            Play(_verified,first,_restartHere,_matchClick,_matchPosition,_matchDuration);
        }
        else if (_detailsRequested || _detail?.Identity==_verified.Identity && Shade.Visibility==Visibility.Visible)
        {
            _detailsRequested=false;
            Resolving.Visibility=Visibility.Collapsed;
            if (_detail==null || _detail.Indexed || _verified.Sources.Length>_detail.Sources.Length) Details(_verified,_detail!=null);
        }
    }
}
