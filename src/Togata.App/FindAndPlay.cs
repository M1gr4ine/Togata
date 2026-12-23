using System.Diagnostics;
using System.Windows.Media.Animation;
using System.Windows.Automation;
using Microsoft.Win32;

namespace Togata.App;

public partial class MainWindow
{
    private void SearchFocused(object sender, KeyboardFocusChangedEventArgs e) => SearchBox.BorderBrush=BrushOf("Accent");
    private void SearchBlur(object sender, KeyboardFocusChangedEventArgs e) => SearchBox.BorderBrush=BrushOf("Line");

    private bool _previewing;
    private void OpenSearch()
    {
        if(!App.BackgroundCheck) {Search.Focus();Search.SelectAll();}
    }
    // A setting change may invalidate the hidden ordinary list. Never feed the
    // BT field to a movie provider, and never promote a draft to a submitted query.
    private void RefreshAfterSelection()
    {
        if(BtHeader)
        {
            _ordinaryNeedsRefresh=true;
            return;
        }
        var term=Search.Text.Trim();
        if(FilmSearch.IsSearchTerm(term))
        {
            bool preview=!Searching || _previewing || term!=_query;
            BeginSearch(term,false,preview);
        }
        else
        {
            Navigate(Searching?_searchOrigin:_page);
            if(term.Length>0) SetQuery(term);
        }
    }

    private void SetQuery(string value)
    {
        if(value.Length==0 && Search.Text.Length==0)return;
        _changing=true;
        Search.Text=value;
        Search.CaretIndex=value.Length;
        _changing=false;
    }
    private void TermChanged(object sender, TextChangedEventArgs e)
    {
        if (ClearSearch==null) return;
        bool clear=string.IsNullOrWhiteSpace(Search.Text);
        SearchHint.Visibility=SearchShortcut.Visibility=clear ? Visibility.Visible : Visibility.Collapsed;
        ClearSearch.Visibility=clear ? Visibility.Collapsed : Visibility.Visible;
        if (_changing || !_started) return;
        if (ActiveBt is {} bt){bt.SearchTerm(Search.Text);return;}
        _delay.Stop();
        StopSearch();
        if (clear)
        {
            if (Searching)
            {
                Navigate(_searchOrigin);
                if(!App.BackgroundCheck) Search.Focus();
            }
            return;
        }
        if (FilmSearch.LooksLikeAddress(Search.Text)) return;
        _delay.Start();
    }
    private void SearchKey(object sender, KeyEventArgs e)
    {
        if(e.IsRepeat && e.Key==Key.Enter){e.Handled=true;return;}
        if(e.Key==Key.Enter){e.Handled=true;SearchClick(sender,e);return;}
        if(ActiveBt is {} bt){bt.SearchKeys(sender,e);return;}
        if(e.Key==Key.Down && Searching && Movies.Children.OfType<FilmTile>().FirstOrDefault() is {} first)
        {
            first.FocusCard();e.Handled=true;return;
        }
    }
    private void SearchClick(object sender,RoutedEventArgs e)
    {
        if(string.IsNullOrWhiteSpace(Search.Text)) { OpenSearch(); return; }
        if(ActiveBt is {} bt) bt.Submit(sender,e);
        else Submit(Search.Text);
    }
    private void ClearQuery(object sender,RoutedEventArgs e)
    {
        if(Search.Text.Length>0) Search.Clear();
        if(!BtHeader && Searching) Navigate(_searchOrigin);
        if(!App.BackgroundCheck)Search.Focus();
    }
    private void Submit(string value)
    {
        _delay.Stop();
        var q=value.Trim();
        if (q.Length==0) { if (!App.BackgroundCheck) Search.Focus(); return; }
        if (FilmSearch.LooksLikeAddress(q))
        {
            OpenArgument(q.Trim('"','“','”'));
            return;
        }
        if (!FilmSearch.IsSearchTerm(q)) { Toast("请输入 1 到 120 字的片名。"); return; }
        SetQuery(q);
        P.AddQuery(q);
        _desk.Save();
        if (_query==q && Searching && _queryBusy) return;
        BeginSearch(q,true);
    }

    private readonly HashSet<string> _dirtyFilms=[];
    private readonly DispatcherTimer _resultTick=new(DispatcherPriority.Background){Interval=TimeSpan.FromMilliseconds(40)};

    // Many providers can finish in the same dispatcher turn. Keep the first
    // useful hit immediate and coalesce the later list and count redraws.
    private void FlushResults()
    {
        _resultTick.Stop();
        if(!Searching || _leaving)return;
        if(_dirtyFilms.Count>0)RenderResults();
        else UpdateCount();
    }

    private void StopSearch(bool complete=false)
    {
        _resultTick.Stop();
        if(!complete)_dirtyFilms.Clear();
        _find?.Cancel();
        _find?.Dispose();
        _find=null;
        _queryBusy=false;
        if (ProgressLine==null) return;
        ProgressSlide.BeginAnimation(TranslateTransform.XProperty,null);
        ProgressLine.Visibility=Visibility.Collapsed;
    }

    private async void BeginSearch(string text, bool explicitSubmit,bool preview=false)
    {
        Navigate(Page.Results);
        _query=text;
        _previewing=preview;
        _results.Clear();
        var matches=FilmSearch.Matcher(text);
        _results.AddRange(BrowseMovies.Where(matches));
        if(HasOnline)
            _results.AddRange(FilmSearch.LocalCards(text,_desk.Features,_desk.DirectoryFilms));
        _searchCount=preview?0:_desk.ActiveRules.Length+(P.SearchArchive?1:0);
        _searchDone=0;
        _queryBusy=_searchCount>0;
        if(explicitSubmit && !App.BackgroundCheck)Search.Focus();
        ListTitle.Text="“"+text+"”";
        ListActions.Children.Add(ActionButton(preview?"搜索片源":"重新搜索",()=>{
            if(!preview){ _desk.Grades.Clear();_desk.Finder.Reset(); }
            Submit(text);
        },"Link"));
        ListActions.Children.Add(SourcesButton());
        ListActions.Children.Add(ActionButton("BT 大片",()=>BtLibrary(_query),"Link"));
        foreach(var q in P.Queries.Where(x=>x!=text).Take(5)) Suggestions.Children.Add(Chip(q,()=>Submit(q)));
        if (_queryBusy)
        {
            ProgressLine.Visibility=Visibility.Visible;
            ProgressSlide.BeginAnimation(TranslateTransform.XProperty, new DoubleAnimation(-230, UsableWidth,
                TimeSpan.FromSeconds(1.3)) {RepeatBehavior=RepeatBehavior.Forever});
        }
        RenderResults();
        if (!_queryBusy) return;
        var rules=_desk.ActiveRules;
        _find=new CancellationTokenSource();
        var token=_find.Token;
        var clock=Stopwatch.StartNew();
        var diagnostics = new List<string>();
        try
        {
            await foreach (var update in _desk.Finder.SearchAsync(text,rules,P.SearchArchive,token,targetHeight:P.Quality.Target()))
            {
                if (token.IsCancellationRequested || !Searching) return;
                if (update.Movie!=null)
                {
                    _results.Add(update.Movie);
                    App.Log($"search route={update.Name} size={update.Movie.Sources[0].Width}x{update.Movie.Sources[0].Height} after={clock.ElapsedMilliseconds}");
                    _dirtyFilms.Add(update.Movie.Identity);
                    if(_results.Count==1)FlushResults();
                    else if(!_resultTick.IsEnabled)_resultTick.Start();
                }
                if (update.Completed)
                {
                    _searchDone++;
                    _desk.Status[update.Name]=update.Issue ?? (update.Verified>0 ? $"可用 {update.Verified} 条" : "未匹配");
                    diagnostics.Add(update.Name+"    "+_desk.Status[update.Name]);
                    ListSubtitle.ToolTip=string.Join(Environment.NewLine,diagnostics);
                    if(!_resultTick.IsEnabled)_resultTick.Start();
                }
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception e)
        {
            App.Log("query error " + e.GetType().Name);
            if (!token.IsCancellationRequested) Toast("有片源暂时不可用，已保留查到的影片。");
        }
        finally
        {
            if (!token.IsCancellationRequested && Searching)
            {
                StopSearch(complete:true);
                RenderResults();
                if (explicitSubmit && _results.Count>0) P.AddQuery(text);
            }
        }
    }

    private void RenderResults()
    {
        var merged=Catalog.Merge(_results.Select(_desk.Grades.Current),_query);
        if(_dirtyFilms.Count!=0)
        {
            foreach(var film in merged.Where(f=>_dirtyFilms.Contains(f.Identity)))
            {
                _desk.Grades.Remember(film);
                if(P.Remember)_desk.Samples.Add(film,_desk.Eligible(film));
            }
            _dirtyFilms.Clear();
            UpdateGradeCounts();
        }
        var sorted=Filtered(merged.Where(Catalog.Browseable)).ToList();
        RenderMovies(sorted,_queryBusy);
        UpdateCount();
        if (InPlayer) { Player.MergeAvailable(merged); return; }
        if (sorted.Count==0 || BtHeader || _previewing) return;
        if (_detail!=null)
        {
            var replacement=sorted.FirstOrDefault(f=>f.Identity==_detail.Identity);
            if (replacement!=null && !replacement.Indexed && (_detail.Indexed || replacement.Sources.Length>_detail.Sources.Length)) Details(replacement,true);
        }
        else if (Environment.TickCount64-_lastHover>1500 && Shade.Visibility!=Visibility.Visible)
        {
            var best=sorted[0];
            if (!best.Indexed && Display.Key(best.Title)==Display.Key(FilmSearch.SplitTitle(_query).Title)) _desk.Warm(best,80);
        }
    }
    private void UpdateCount()
    {
        var movies=ListedMovies.ToArray();
        int count=movies.Where(f=>!f.Indexed).Sum(f=>_desk.Eligible(f).Count());
        var status=_previewing?"按回车搜索片源":_queryBusy ? $"正检查片源  {_searchDone}/{_searchCount}" : _searchCount>0 ? $"已查 {_searchCount} 个片源" : "当前仅搜索片库";
        int unverified=movies.Count(f=>f.Indexed);
        ListSubtitle.Text=Display.Join(P.QualityLocked?"只看 "+P.Quality.Title():"",$"{movies.Length} 部电影", count>0?$"{count} 条可选线路":"",
            !_queryBusy && unverified>0?$"{unverified} 部仅有资料，点开再查":"",status);
    }

    internal void OpenArgument(string source)
    {
        try
        {
            if(BtDirectory.LooksLikeInput(source)){OpenBt(source);return;}
            if (!Links.Web(source,out _) && !Path.IsPathRooted(source) && !source.Contains(':'))
                source=Path.GetFullPath(source);
            if (!Links.Web(source,out _) && !Links.IsMovieFile(source)) throw new InvalidDataException("请使用电影文件或 HTTP(S) 视频直链。");
            Play(Film.FromFileOrUrl(source));
        }
        catch (Exception e) when(e is IOException or InvalidDataException or ArgumentException or UnauthorizedAccessException)
        { Toast(e.Message); }
    }

    private void OpenPanel()
    {
        ShowDrawer("打开影片");
        AddHeading("本机电影");
        DrawerBody.Children.Add(Paragraph("把文件拖入窗口也能播放。添加到片库的文件保留在原位。"));
        var files=new WrapPanel();
        files.Children.Add(ActionButton("选择文件",()=>PickMovies(false),"Strong"));
        var add=ActionButton("添加到片库",()=>PickMovies(true),"Secondary");
        add.Margin=new(9,0,0,0);
        files.Children.Add(add);
        DrawerBody.Children.Add(files);
        Divider();
        AddHeading("BT 电影");
        var torrents=new WrapPanel();
        torrents.Children.Add(ActionButton("BT 大片",()=>BtLibrary(),"Secondary"));
        torrents.Children.Add(ActionButton("选择 .torrent 文件",()=>PickTorrent(),"Link"));
        DrawerBody.Children.Add(torrents);
        DrawerBody.Children.Add(Paragraph("支持磁力链接和本机种子。可拖入种子，按 Ctrl + B 浏览俄语和海外目录。"));
        AddHeading("网络直链或磁力链接");
        var field=Input("视频直链","https://…  或 magnet:?xt=urn:btih:…");
        var b=ActionButton("打开链接",()=>OpenArgument(field.Text.Trim()),"Strong");
        b.HorizontalAlignment=HorizontalAlignment.Left;
        DrawerBody.Children.Add(b);
        field.KeyDown+=(_,e)=>{if(e.Key==Key.Enter){ e.Handled=true; OpenArgument(field.Text.Trim()); }};
        DrawerBody.Children.Add(Paragraph("普通直链可保存历史。磁力链接与种子仅用于本次播放。"));
        Divider();
        AddHeading("片单");
        DrawerBody.Children.Add(Paragraph("可导入包含电影名称与视频地址的 M3U 或 JSON 片单。"));
        var import=ActionButton("导入片单文件",()=>ImportJson(false),"Secondary");
        import.HorizontalAlignment=HorizontalAlignment.Left;
        DrawerBody.Children.Add(import);
    }

    private void PickMovies(bool add)
    {
        var picker=new OpenFileDialog { Title=add?"选择加入片库的影片":"打开影片", Multiselect=add,
            Filter="视频文件|*.mkv;*.mp4;*.webm;*.mov;*.avi;*.m4v;*.ts;*.m2ts;*.flv;*.wmv;*.mpeg;*.mpg;*.ogv;*.vob;*.av1|所有文件|*.*" };
        if (picker.ShowDialog(this)!=true) return;
        if (!add) { OpenArgument(picker.FileName); return; }
        try { AddImports(picker.FileNames.Where(Links.IsMovieFile).Select(s=>Film.FromFileOrUrl(s)).ToList()); }
        catch(Exception e) { Toast("文件导入失败。"+e.Message); }
    }
    private void FilesDropped(object sender, DragEventArgs e)
    {
        if (e.Data.GetData(DataFormats.FileDrop) is not string[] list || list.Length==0) return;
        var value=list[0];
        if (InPlayer && Path.GetExtension(value).ToLowerInvariant() is ".srt" or ".ass" or ".ssa" or ".vtt")
        { Player.AddSubtitle(value); return; }
        if (list.Length>1)
        {
            try
            {
                var items=list.Where(s=>Links.IsMovieFile(s) && File.Exists(s)).Take(2000).Select(s=>Film.FromFileOrUrl(s)).ToList();
                if (InPlayer) LeaveMovie();
                AddImports(items);
            }
            catch(Exception ex) { Toast(ex.Message); }
        }
        else OpenArgument(value);
    }

    private void AddImports(IReadOnlyList<Film> list)
    {
        if(list.Count==0){ Toast("没有找到可导入的电影。"); return; }
        int count=P.Imports.Count;
        P.Imports=list.Concat(P.Imports).DistinctBy(f=>f.Id).ToList();
        _desk.Save();
        ShowCollection("本机与片单");
        Toast($"已新增 {P.Imports.Count-count} 部影片");
    }

    internal void Play(Film movie,MovieSource? selected=null,bool fromStart=false,long clickStart=0,double? startAt=null,double? markDuration=null,QualityMode? once=null,BtRouteContext? btRoutes=null)
    {
        if (_leaving) return;
        _delay.Stop();
        movie=_desk.Grades.Current(movie);
        if(movie.Origin!=Origin.Personal && TryVerifiedBt(movie,selected,once,fromStart,startAt,markDuration))return;
        if(BtWatchlist.IsBookmark(movie)){OpenSavedBt(movie,fromStart);return;}
        if (movie.Indexed) { Resolve(movie,0,true,false,fromStart,startAt,markDuration,once); return; }
        var available=_desk.Sources(movie);
        if(selected!=null && !available.Contains(selected) && available.FirstOrDefault(r=>r.Url==selected.Url &&
            r.Width==selected.Width && r.Height==selected.Height && r.Provider==selected.Provider) is { } refreshed)
            selected=refreshed;
        if (available.Count==0 || selected!=null && !available.Contains(selected))
        {
            Toast("这部影片的片源已停用，请重新搜索或到片源设置启用。");
            return;
        }
        bool manual=selected!=null && (clickStart==0 || once!=null);
        if (selected==null && movie.Origin!=Origin.Personal)
        {
            var exact=P.QualityLocked?QualityPolicy.CheckedRoute(movie,P.Quality,available):
                available.FirstOrDefault(s=>P.Quality.Matches(s) && Catalog.SameCut(movie.DurationSeconds,s.DurationSeconds));
            if (exact==null && movie.Origin==Origin.Community && HasOnline &&
                (_verified?.Identity!=movie.Identity || !_matchComplete))
            {
                Resolve(movie with {Indexed=true},0,true,false,fromStart,startAt,markDuration);
                return;
            }
            if (exact==null && P.QualityLocked)
            {
                Details(movie);
                Toast("未核实到 "+P.Quality.Title()+" 的同版片源，可以手动选择其他画质。");
                return;
            }
            selected=exact;
        }
        if (selected==null && !Catalog.SameCut(movie.DurationSeconds,available[0].DurationSeconds))
        {
            Details(movie);
            Toast("线路片长与影片不符，请在详情中手动选择版本。");
            return;
        }
        if (clickStart==0)
        {
            clickStart=Stopwatch.GetTimestamp();
            if (_verified?.Identity==movie.Identity && _matching!=null)
            {
                _choose.Stop();
                _startedHere=true;
                _taking=_detailsRequested=false;
                Resolving.Visibility=Visibility.Collapsed;
            }
            else AbortMatch();
        }
        if(BtWorkspace.Content is BtBrowser browser)browser.CloseSide();
        HideDrawer();
        Notice.Visibility=Visibility.Collapsed;
        _toast.Stop();
        StopGradeCheck();
        Browse.Visibility=Visibility.Hidden;
        Player.Visibility=Visibility.Visible;
        if (!App.BackgroundCheck) Keyboard.Focus(Player);
        Title=movie.Title+"   ·   Togata";
        Player.Open(movie,selected,fromStart,clickStart,startAt,manual,markDuration,once,btRoutes);
        _=Dispatcher.BeginInvoke(DispatcherPriority.Input,new Action(()=>
        {
            if (InPlayer && !_leaving && IsActive && !App.BackgroundCheck) Keyboard.Focus(Player);
        }));
    }

    private void LeaveMovie()
    {
        if (!InPlayer || _leaving) return;
        Fullscreen(false);
        Player.StopMovie();
        _btViewing=null;
        AbortMatch();
        Player.Visibility=Visibility.Hidden;
        Browse.Visibility=Visibility.Visible;
        Title="Togata";
        FocusBrowse();
        // A shortcut may have changed the player while this page was hidden.
        if(P.Appearance!=Look)UseLook(P.Appearance,true);
        switch(_page)
        {
            case Page.Discover:
                if(P.QualityLocked) { RefreshPicks();UpdateHero();BuildShelves();break; }
                UpdateHeroActions(); UpdateCoverGrades(HeroMovie); BuildShelves();
                if(HeroMovie.Indexed) FocusIndex(HeroMovie,1150); else _desk.Warm(HeroMovie,800);
                break;
            case Page.Results: RenderResults(); break;
            case Page.Library when ActiveBt!=null: break;
            case Page.Library: case Page.Saved: case Page.History: BuildList(); break;
        }
        LayoutPage();
    }
}
