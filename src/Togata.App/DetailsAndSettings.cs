using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Windows.Automation;
using System.Windows.Media.Animation;
using Microsoft.Win32;

namespace Togata.App;

public partial class MainWindow
{
    private void ShowTools()
    {
        AbortMatch();
        ShowDrawer("更多");
        foreach(var (glyph,name,hint,action) in new (string,string,string,Action)[]
        {
            ("appearance","外观","Ctrl + 1 – 5",ShowLooks),
            ("open","打开影片","Ctrl + O",OpenPanel),
            ("layers","选择片源","",ChooseSources),
            ("settings","片源与设置","",()=>Navigate(Page.Options))
        })
        {
            var row=new DockPanel();
            row.Children.Add(new LineIcon(glyph,20){Margin=new Thickness(0,0,12,0)});
            var key=Label(hint,"Small");DockPanel.SetDock(key,Dock.Right);row.Children.Add(key);
            row.Children.Add(Label(name));
            var button=ActionButton("",action,"Flat");
            button.Content=row;button.Height=48;button.Padding=new Thickness(12,0,12,0);
            button.HorizontalContentAlignment=HorizontalAlignment.Stretch;
            AutomationProperties.SetName(button,name);
            DrawerBody.Children.Add(button);
        }
    }

    private UIElement? _drawerOrigin;

    private void ShowDrawer(string title)
    {
        CancelBtRead();
        if(BtWorkspace.Content is BtBrowser browser)browser.CloseSide();
        _detail=null;
        _delay.Stop();
        DrawerTitle.Text=title;
        DrawerBody.Children.Clear();
        DrawerActions.Content=null;
        DrawerScroll.ScrollToTop();
        bool opening=Shade.Visibility!=Visibility.Visible;
        if(opening) _drawerOrigin=Keyboard.FocusedElement as UIElement;
        CancelDrawerExit();
        bool top=title=="更多";
        bool center=title is "外观" or "随机放映" or "跳到哪一页？" or "清空观看历史";
        Drawer.HorizontalAlignment=top?HorizontalAlignment.Left:center?HorizontalAlignment.Center:HorizontalAlignment.Right;
        Drawer.VerticalAlignment=top?VerticalAlignment.Top:center?VerticalAlignment.Center:VerticalAlignment.Stretch;
        Drawer.Width=top?295:490;
        Drawer.Margin=top?new Thickness(Math.Clamp(TopNavHost.TranslatePoint(new Point(TopNavHost.ActualWidth,0),Browse).X-295,
            12,Math.Max(12,Browse.ActualWidth-310)),Math.Max(10,HeadHeight.ActualHeight-3),0,10):
            center?new Thickness(16):Material||Forma && Look!="poster"?new Thickness(12):new Thickness(0);
        Drawer.CornerRadius=new CornerRadius(top||center?Math.Clamp(_skin.Radius,6,22):Material?26:Forma&&Look!="poster"?18:0);
        Drawer.BorderThickness=top||center||Drawer.Margin.Left>0?new Thickness(1):new Thickness(1,0,0,0);
        Shade.Visibility=Visibility.Visible;
        Drawer.RenderTransform=Transform.Identity;
        Drawer.BeginAnimation(OpacityProperty,null);
        if(opening)
        {
            BrowseMotion.Reveal(Drawer,dx:top||center?0:36,dy:top?-14:0,milliseconds:245);
            if(BrowseMotion.Enabled(Shade))
                Shade.BeginAnimation(OpacityProperty,BrowseMotion.Ease(.25,1,160));
        }
        else BrowseMotion.Reveal(DrawerScroll,dx:top||center?0:14,dy:top?-7:0,milliseconds:175);
        LibraryModes.IsEnabled=BtWorkspace.IsEnabled=CanvasScroll.IsEnabled=false;
        if (!App.BackgroundCheck && IsActive && !Drawer.IsKeyboardFocusWithin) CloseDrawerButton.Focus();
    }
    private DoubleAnimation? _drawerExit;
    private void CancelDrawerExit()
    {
        _drawerExit=null;
        Shade.BeginAnimation(OpacityProperty,null);
        Drawer.IsHitTestVisible=true;
    }

    // Only explicit dismissals animate out. Navigation, playback and commands
    // still close synchronously and invalidate any pending completion.
    private void DismissPanel()
    {
        if(_drawerExit!=null)return;
        if(!BrowseMotion.Enabled(Shade)){HideDrawer();return;}
        var exit=_drawerExit=new DoubleAnimation(Shade.Opacity,0,TimeSpan.FromMilliseconds(125));
        exit.Completed+=(_,_)=>{if(_drawerExit==exit)HideDrawer();};
        Drawer.IsHitTestVisible=false;
        if(Drawer.RenderTransform is TranslateTransform shift)
        {
            if(Drawer.HorizontalAlignment==HorizontalAlignment.Right)
                shift.BeginAnimation(TranslateTransform.XProperty,new DoubleAnimation(shift.X,18,exit.Duration));
            else if(Drawer.VerticalAlignment==VerticalAlignment.Top)
                shift.BeginAnimation(TranslateTransform.YProperty,new DoubleAnimation(shift.Y,-9,exit.Duration));
        }
        Shade.BeginAnimation(OpacityProperty,exit);
    }
    private void HideDrawer()
    {
        CancelDrawerExit();
        if (_detailsRequested && !_taking) AbortMatch();
        var visible=Shade.IsVisible;
        if(visible)CancelBtRead();
        _detail=null;
        Shade.Visibility=Visibility.Collapsed;
        LibraryModes.IsEnabled=BtWorkspace.IsEnabled=CanvasScroll.IsEnabled=true;
        DrawerBody.Children.Clear();
        DrawerActions.Content=null;
        if(visible)
        {
            if(!App.BackgroundCheck && IsActive && _drawerOrigin is {IsVisible:true,IsEnabled:true,Focusable:true} origin)
                origin.Focus();
            else FocusBrowse();
        }
        _drawerOrigin=null;
    }
    private void DismissDrawer(object sender,RoutedEventArgs e) => DismissPanel();
    private void CloseShade(object sender,MouseButtonEventArgs e)
    {
        if (e.OriginalSource==Shade) { DismissPanel(); e.Handled=true; }
    }

    private void Divider() => DrawerBody.Children.Add(new Border
        { Margin=new(0,22,0,15),Height=1,Background=BrushOf("Line") });
    private void AddHeading(string text)
    {
        var label=Label(text);
        label.FontWeight=FontWeights.SemiBold; label.FontSize=16; label.Margin=new(0,5,0,8);
        DrawerBody.Children.Add(label);
    }
    private static TextBlock Paragraph(string text)
    {
        var l=Label(text,"Small",true); l.Margin=new(0,1,0,14);
        return l;
    }
    private TextBox Input(string title,string hint)
    {
        var label=Label(hint,"Small",true); label.Margin=new(0,3,0,7);
        DrawerBody.Children.Add(label);
        var box=new TextBox { MaxLength=8192, Margin=new(0,0,0,14) };
        AutomationProperties.SetName(box,title);
        DrawerBody.Children.Add(box);
        return box;
    }

    internal async void Details(Film film,bool refresh=false,bool noMatch=false,QualityMode? shelfGrade=null)
    {
        if (InPlayer || _leaving) return;
        film=_desk.Grades.Current(film);
        bool pending=film.Indexed && !noMatch && HasOnline && !film.Id.StartsWith("bt-film:") &&
            !(shelfGrade is {} requestedGrade && _desk.Bt.For(film,DateTimeOffset.UtcNow).Any(s=>requestedGrade.Matches(s)));
        if (pending && shelfGrade==_matchGrade && _verified?.Identity==film.Identity && _matching!=null && Environment.TickCount64-_matchStart<52000)
        { film=_verified;pending=false; }
        double scroll=refresh?DrawerScroll.VerticalOffset:0;
        ShowDrawer("影片详情");
        _detail=film;
        var ordered=_desk.LibrarySources(film,shelfGrade);
        var oneTime=shelfGrade is { } grade ? QualityPolicy.CheckedRoute(film,grade,ordered) : null;
        bool variant=oneTime!=null && shelfGrade is { } requested && !requested.Matches(oneTime);
        string pickedLabel=variant?shelfGrade!.Value.Title():oneTime?.Quality??"";
        string pickedSize=variant?pickedLabel:oneTime!=null?$"{oneTime.Width} × {oneTime.Height}":"";
        if(shelfGrade==null || oneTime!=null && !variant) _desk.Warm(film,0,oneTime);
        var art=new Border { Height=205, Background=BrushOf("Raised"), CornerRadius=new(_skin.Art) };
        art.Child=CoverGrades(film,shelfGrade);
        RenderOptions.SetBitmapScalingMode(art,BitmapScalingMode.HighQuality);
        bool wide=film.Backdrop.Length>0 || film.Origin==Origin.Classics;
        var top=new Grid();
        var info=new StackPanel();
        var title=Label(film.Title,null,true);
        title.FontFamily=DisplayFace(_skin);
        title.FontSize=26; title.LineHeight=36; title.FontWeight=Material?FontWeights.SemiBold:FontWeights.Normal; title.Margin=new(0,0,0,5);
        info.Children.Add(title);
        if (film.OriginalTitle.Length!=0 && film.OriginalTitle!=film.Title)
        {
            var original=Label(film.OriginalTitle,"Small",true); original.MaxHeight=48;
            info.Children.Add(original);
        }
        if (film.Meta.Length>0) { var l=Label(film.Meta,"Small",true); l.Margin=new(0,10,0,3); info.Children.Add(l); }
        if (!string.IsNullOrWhiteSpace(film.Director)) info.Children.Add(Label("导演  "+film.Director,"Small",true));
        if (wide)
        {
            art.Margin=new(0,0,0,17);
            DrawerBody.Children.Add(art);
            DrawerBody.Children.Add(info);
        }
        else
        {
            if(film.Poster.Length!=0)
            {
                art.Width=104; art.Height=147; art.HorizontalAlignment=HorizontalAlignment.Left;
                top.Children.Add(art);
                info.Margin=new(123,0,0,0);
            }
            info.VerticalAlignment=VerticalAlignment.Center;
            top.Children.Add(info);
            DrawerBody.Children.Add(top);
        }
        if(film.Origin!=Origin.Personal)
        {
            var qualityBar=QualityBar(film,shelfGrade); qualityBar.Margin=new(0,16,0,6);
            DrawerBody.Children.Add(qualityBar);
            var note=Label(shelfGrade!=null
                ? pending ? "正在核对 "+shelfGrade.Value.Title()+" 线路…" : oneTime==null ? "此档暂不可用，请选择其他画质。" : $"本次播放 {pickedSize}，保留首选画质 {P.Quality.Title()}。"
                : pending?"正在核对各线路画质…":QualityNote(P,film,ordered),"Small",true);
            note.Margin=new(2,0,0,1); DrawerBody.Children.Add(note);
        }
        var actions=new WrapPanel { Margin=new(0,14,0,13) };
        var resume=P.Find(film)?.Resume ?? 0;
        var alternate=shelfGrade!=null ? oneTime : QualityPolicy.ManualAlternative(P,film,ordered);
        string actionText=oneTime!=null ? (resume>0?"继续 ":"播放 ")+pickedLabel :
            alternate!=null ? "改播 "+alternate.Quality :
            resume>0 ? "继续 "+Display.Time(resume) : "立即播放";
        var play=ActionButton(actionText,()=>Play(film,alternate,once:shelfGrade),"Strong");
        if (alternate!=null) play.ToolTip=$"仅本次播放 {(oneTime==null?alternate.Quality:pickedSize)}，保留首选画质 {P.Quality.Title()}";
        play.IsEnabled=shelfGrade!=null ? oneTime!=null : ordered.Count!=0 || pending;
        actions.Children.Add(play);
        if(film.Year>=1888 && film.Origin!=Origin.Personal && film.DurationSeconds is <=0 or >=3600)
            actions.Children.Add(ActionButton(ordered.Any(s=>s.KnownSize) && ordered.All(s=>s.Rank<=1080)
                ?"找更高清版":"查 BT",()=>BtLibrary(film.Title+" "+film.Year),"Link"));
        var save=ActionButton(P.IsSaved(film)?"移出想看":"加入想看",()=> { ToggleSaved(film); Details(film,true,noMatch,shelfGrade); },"Secondary");
        save.Margin=new(10,0,0,0); actions.Children.Add(save);
        if(resume>0 && play.IsEnabled) actions.Children.Add(ActionButton(alternate==null?"从头播放":"从头播 "+(oneTime==null?alternate.Quality:pickedLabel),()=>Play(film,alternate,true,once:shelfGrade),"Link"));
        DrawerBody.Children.Add(actions);
        if(film.Origin!=Origin.Personal && film.DurationSeconds>=3600)
            BtTrialButtons(film,ordered);
        if (film.Description.Length>0)
        {
            var synopsis=Paragraph(film.Description);
            synopsis.MaxHeight=117;
            synopsis.ToolTip=film.Description.Length>160 ? new TextBlock { Text=film.Description,MaxWidth=415,TextWrapping=TextWrapping.Wrap } : null;
            DrawerBody.Children.Add(synopsis);
        }
        if (pending)
        {
            AddHeading("正在查找播放线路");
            DrawerBody.Children.Add(Paragraph("核对片名、年份、片长和视频规格。"));
        }
        else if (noMatch && ordered.Count==0)
        {
            AddHeading("暂无匹配的正片");
            DrawerBody.Children.Add(ActionButton("搜索其他年份或版本",()=>Submit(film.Title),"Secondary"));
            DrawerBody.Children.Add(ActionButton("重新检查",()=>{_desk.Grades.Clear();_desk.Finder.Reset();Details(film,true);},"Link"));
        }
        else
        {
            AddHeading($"播放线路  ·  {ordered.Count}");
            if(ordered.Count==0) DrawerBody.Children.Add(Paragraph("对应的片源已停用。可在「片源与设置」里恢复。"));
        }
        foreach (var source in ordered)
        {
            var btn=ActionButton("",()=>Play(film,source));
            btn.Margin=new(0,0,0,7); btn.Padding=new(13,11,13,11);
            btn.Background=BrushOf("Raised");
            btn.HorizontalContentAlignment=HorizontalAlignment.Stretch;
            var line=new DockPanel();
            var q=Label(source.KnownSize?source.Quality:source.IsHls?"HLS":"原片");
            q.FontWeight=FontWeights.SemiBold;
            q.Foreground=BrushOf(source==ordered[0]?"Accent":"Bright");
            q.Margin=new(12,0,2,0); DockPanel.SetDock(q,Dock.Right);
            line.Children.Add(q);
            var text=new StackPanel();
            string label=source.Label;
            string cut=Catalog.SameCut(film.DurationSeconds,source.DurationSeconds)?"":"片长差异 · "+Display.Runtime(source.DurationSeconds);
            string sub=Display.Join(shelfGrade!=null ? source==oneTime?"本次播放":"" :
                source==ordered[0] && (!P.QualityLocked||P.Quality.Matches(source))?"首选":"",cut,source.Format,Display.Size(source.Bytes),
                source.RateLabel,source.TimelineLabel,
                source.StartupMs>0?"探测 "+Display.Elapsed(source.StartupMs):"",
                source.Width>0 && source.Height>0?$"{source.Width}×{source.Height}":"");
            text.Children.Add(Label(label));
            if (sub.Length>0)
            {
                var extra=Label(sub,"Small");
                extra.TextWrapping=TextWrapping.Wrap;
                extra.Margin=new(0,4,0,0); extra.FontSize=12; text.Children.Add(extra);
            }
            line.Children.Add(text);
            btn.Content=line;
            AutomationProperties.SetName(btn,label+" "+source.Quality);
            btn.MouseEnter+=(_,_)=>_desk.Warm(film,330,source);
            DrawerBody.Children.Add(btn);
        }
        if (film.Subtitles.Length>0) DrawerBody.Children.Add(Paragraph("字幕    "+string.Join(" / ",film.Subtitles.Select(s=>s.Label))));
        var feed=CommentProvider.Find(_desk.CommentIndex,film,film.DurationSeconds).FirstOrDefault();
        if (feed!=null) DrawerBody.Children.Add(Paragraph("弹幕    哔哩哔哩  ·  "+Display.Time(feed.Duration)+"  ·  开播后按 D 读取"));
        if (film.Credit.Length>0) { Divider(); DrawerBody.Children.Add(Paragraph(film.Credit)); }
        if (film.Website.Length>0 && Links.IsPublicWeb(film.Website))
        {
            var more=ActionButton("访问原片主页  ↗",()=>OpenWebsite(film.Website),"Link");
            more.HorizontalAlignment=HorizontalAlignment.Left;
            DrawerBody.Children.Add(more);
        }
        if (film.Origin==Origin.Community)
            DrawerBody.Children.Add(Paragraph("影片来自第三方索引。线路和画质可能随时变化，请只播放你有权观看的内容。"));
        if (P.Find(film)!=null || P.Imports.Exists(x=>x.Id==film.Id))
        {
            Divider();
            if (P.Find(film)!=null) DrawerBody.Children.Add(ActionButton("删除这条观看记录",()=>
            {
                P.History.RemoveAll(h=>h.Movie.Identity==film.Identity); _desk.Save();
                HideDrawer(); RefreshAfterChange(); Toast("已删除这条观看记录");
            },"Link"));
            if(P.Imports.Exists(x=>x.Id==film.Id))
                DrawerBody.Children.Add(ActionButton("从片库移除，保留原文件",()=>
                {
                    P.Imports.RemoveAll(x=>x.Id==film.Id); _desk.Save(); _results.RemoveAll(x=>x.Id==film.Id);
                    HideDrawer(); RefreshAfterChange(); Toast("已移出片库");
                },"Link"));
        }
        if (refresh) DrawerScroll.ScrollToVerticalOffset(scroll);
        if (pending) Resolve(film,0,false,true,false,once:shelfGrade);
        var picture=await _desk.Pictures.Get(film.Backdrop.Length>0?film.Backdrop:film.Poster,wide?980:324);
        if (picture!=null && _detail==film) art.Background=new ImageBrush(picture){ Stretch=Stretch.UniformToFill };
    }

    private void RefreshAfterChange()
    {
        switch(_page)
        {
            case Page.Discover: BuildShelves(); UpdateHeroActions(); break;
            case Page.Results: RenderResults(); break;
            case Page.Options: BuildSettings(); break;
            default: BuildList(); break;
        }
    }

    private void OpenWebsite(string url)
    {
        if (!Links.IsPublicWeb(url) || !url.StartsWith("https://",StringComparison.OrdinalIgnoreCase)) return;
        try { Process.Start(new ProcessStartInfo(url){UseShellExecute=true}); }
        catch(Exception) { Toast("无法打开默认浏览器。"); }
    }

    private void ConfirmClear()
    {
        ShowDrawer("清空观看历史");
        DrawerBody.Children.Add(Paragraph("继续后会删除本机的观看进度、留影时间标记和最近搜索。原始截图、想看、片单和电影文件都会保留。"));
        var row=new StackPanel { Orientation=Orientation.Horizontal };
        row.Children.Add(ActionButton("确认清空",()=>
        { P.History.Clear(); P.Queries.Clear(); P.Frames.Clear(); StopGradeCheck(); _desk.ResetSamples(); _desk.Grades.Clear(); _desk.Finder.Reset(); _desk.Save(); HideDrawer(); RefreshAfterChange(); Toast("观看记录已清空"); },"Strong"));
        row.Children.Add(ActionButton("取消",HideDrawer));
        DrawerBody.Children.Add(row);
    }

    private int _preference=0;

    private readonly TabTrack _preferenceTrack=new();
    private readonly StackPanel _preferenceBody=new();

    private void BuildSettings()
    {
        SettingsPage.Children.Clear();
        var heading=Label("偏好设置");
        heading.FontFamily=DisplayFace(_skin);
        heading.FontSize=31;
        heading.FontWeight=Material?FontWeights.Medium:FontWeights.Normal;
        heading.Margin=new Thickness(0,0,0,22);
        SettingsPage.Children.Add(heading);
        var tabs=new WrapPanel{Margin=new Thickness(-6,0,0,22)};
        string[] sections=["放映","片源","存储与隐私","关于"];
        for(int i=0;i<sections.Length;i++)
        {
            int index=i;
            var tab=TextTab(sections[i],()=>
            {
                if(index==_preference)return;
                int direction=Math.Sign(index-_preference);
                _preference=index;
                BuildSettings();
                CanvasScroll.ScrollToTop();
                BrowseMotion.Reveal(_preferenceBody,dx:direction*22,milliseconds:240);
                if(_preferenceTrack.Children[1] is WrapPanel row)row.Children[index].Focus();
            },_preference==i);
            if(_preference==i)
            {
                tab.Background=Brushes.Transparent;
                _preferenceTrack.Select(tab,Material?Paint("#FFDACA"):BrushOf("Accent"),
                    new CornerRadius(Material?19:1),!Material);
            }
            tab.Margin=new Thickness(0,0,8,0);tab.Padding=new Thickness(13,8,13,8);tab.FontSize=15;
            tabs.Children.Add(tab);
        }
        if(_preferenceTrack.Children.Count>1)_preferenceTrack.Children.RemoveAt(1);
        _preferenceTrack.Children.Add(tabs);
        SettingsPage.Children.Add(_preferenceTrack);
        SettingsPage.Children.Add(_preferenceBody);
        var content=_preferenceBody.Children;
        content.Clear();

        void Note(string text)
        {
            var note=Paragraph(text);
            note.Margin=new Thickness(0,3,0,19);
            content.Add(note);
        }
        void Entry(string title,string description,FrameworkElement action,bool enabled=true)
        {
            var row=new Grid {Margin=new Thickness(0,16,0,16),IsEnabled=enabled,Opacity=enabled?1:.54};
            row.ColumnDefinitions.Add(new ColumnDefinition());
            row.ColumnDefinitions.Add(new ColumnDefinition{Width=GridLength.Auto});
            var words=new StackPanel {Margin=new Thickness(0,0,24,0)};
            var h=Label(title,null,true);
            h.FontWeight=FontWeights.Medium; h.FontSize=15.5;
            words.Children.Add(h);
            if(!string.IsNullOrWhiteSpace(description))
            {
                var d=Label(description,"Small",true);
                d.Margin=new Thickness(0,5,0,0);
                words.Children.Add(d);
            }
            action.VerticalAlignment=VerticalAlignment.Center;
            Grid.SetColumn(action,1);
            row.Children.Add(words);row.Children.Add(action);
            content.Add(new Border{BorderBrush=BrushOf("Line"),BorderThickness=new Thickness(0,1,0,0),Child=row});
        }
        CheckBox Toggle(string name,bool current,Action<bool> apply)
        {
            var box=new CheckBox{IsChecked=current,MinWidth=42};
            box.Click+=(_,_)=>{apply(box.IsChecked==true);_desk.Save();};
            AutomationProperties.SetName(box,name);
            return box;
        }
        if(_preference==0)
        {
            var choose=ActionButton(_skin.Title,ShowLooks,"Secondary");
            AutomationProperties.SetName(choose,"切换外观");
            Entry("外观","按 Ctrl + 1 至 Ctrl + 5 切换。",choose);
            var quality=QualityBar();
            quality.Width=316;
            Entry("首选画质","默认优先 1080p。选定一档只看有该画质的电影，选自动显示全部。",quality);
            Entry("按画质找片","查看各档位的影片数量和核验状态。",ActionButton("查看片单",ShowQuality,"Link"));
            Entry("提前准备片头","在发现页和停留的海报上查找片源。只预读一部影片的片头或前两个视频分片。",
                Toggle("提前准备片头",P.Warmup,v=>{P.Warmup=v;if(!v)_desk.CancelWarm();}));
            Entry("自动选择字幕","优先简体、其他中文，再选 CC。本机视频也会查找同名字幕。",
                Toggle("自动选择字幕",P.ShowChineseSubtitles,v=>P.ShowChineseSubtitles=v));
            Entry("英文 CC 自动翻译","没有中文时，在本机把英文 SRT 或 VTT 翻成简体中文。保留原字幕可供切换。",
                Toggle("英文 CC 自动翻译",P.TranslateCaptions,v=>P.TranslateCaptions=v));
            Entry("缺字幕时启用 Whisper","开启自动选择字幕后生效。只听取本播放器的声音，在本机生成中文字幕。静音时暂停，听译会有几秒延迟。",
                Toggle("缺字幕时启用 Whisper",P.AutoSpeech,v=>P.AutoSpeech=v));
            Entry("自动显示弹幕","有匹配版本时读取哔哩哔哩的公开弹幕。播放中按 D 开关。",
                Toggle("自动显示弹幕",P.ShowComments,v=>P.ShowComments=v));
            Entry("弹幕来源与屏蔽词",P.CommentService.Length>0 ? "已配置兼容弹幕库。可在播放器中按片名搜索。" : "指定 B 站视频、导入文件，或接入自己的弹幕库。",ActionButton("管理",CommentSettings,"Link"));
            Entry("随机放映","按 Ctrl + R 从想看里抽一部，可按剩余时长筛选。",ActionButton("抽一部",ShowDraw,"Link"));
            return;
        }
        if(_preference==1)
        {
            Entry("搜索片源",_desk.SiteCount==0 ? "只搜索随附片库和本机影片。" :
                $"已选 {_desk.SiteCount} 个来源。输入片名预览本地结果，按回车搜索所选片源。",SourcesButton());
            Note("实时站点按片名查找，已编目站点只接收匹配的影片编号。精选海报按需联网加载。第三方片源的可用性和授权请以提供方为准。");
            var buttons=new WrapPanel{Margin=new Thickness(0,5,0,22)};
            buttons.Children.Add(ActionButton("添加片源",AddRuleForm,"Secondary"));
            buttons.Children.Add(ActionButton("导入片源配置",()=>ImportJson(true),"Link"));
            content.Add(buttons);
            foreach(var rule in P.Custom.ToArray())
            {
                Entry(rule.Name,Display.Join(new Uri(rule.Url).IdnHost,_desk.Status.GetValueOrDefault(rule.Name)),
                    ActionButton("移除",()=>{
                        P.Custom.Remove(rule);
                        ApplySources(P.SelectedSites??[], P.SearchArchive);
                    },"Link"));
            }
            return;
        }
        if(_preference==2)
        {
            Entry("记住观看进度","同时记住最近搜索，以及按 S 留下的画面时刻。关闭后仍可手动保存截图。",
                Toggle("记住观看进度",P.Remember,on=>{P.Remember=on;if(!on){StopGradeCheck();_desk.ResetSamples();_desk.Grades.Clear();_desk.Finder.Reset();}}));
            Entry("观看与搜索记录","清空记录不会删除原始图片或电影文件。",ActionButton("清空记录",ConfirmClear,"Link"));
            Entry("我的留影","点一张图就能重看对应片段，最多保留 500 个时间标记。",ActionButton("查看留影",()=>ShowFrames(),"Link"));
            var clear=new Button {Content="清理缓存",Style=(Style)FindResource("Link")};
            clear.Click+=async (_,_)=>{
                clear.IsEnabled=false;
                try { bool ok=await _desk.Pictures.ClearAsync(); Toast(ok?"已清理封面缓存":"有部分缓存正在使用，请稍后再试。"); }
                catch(Exception ex) when(ex is IOException or UnauthorizedAccessException){Toast("无法清理全部封面缓存");}
                finally {clear.IsEnabled=true;}
            };
            Entry("精选封面",$"最多 {Artwork.DiskLimitMiB} MiB，保存 7 天。第三方搜索图片不写入磁盘缓存。",clear);
            Note("记录、想看和导入地址仅保存在当前 Windows 用户的数据目录。手动打开或导入的链接可能含访问参数。");
            return;
        }
        var version=typeof(App).Assembly.GetName().Version?.ToString(3);
        Entry("Togata",$"Windows x64    /    {version}    /    libmpv 与 D3D11",
            new Image{Source=TitleEmblem.Source,Width=38,Height=38});
        Entry("浏览","Ctrl + K 搜索，Ctrl + R 挑片，Ctrl + O 打开文件。右键海报查看影片详情和各条线路。",new LineIcon("search",21));
        Entry("放映","空格暂停，上下调音量，左右跳 10 秒，F 全屏，S 留影，D 弹幕，I 播放信息，Esc 返回。",new LineIcon("camera",21));
        var logo=System.IO.Path.Combine(App.ContentPath,"images","discover","tmdb.png");
        if(File.Exists(logo)) content.Add(new Image{Width=112,Margin=new Thickness(0,25,0,10),HorizontalAlignment=HorizontalAlignment.Left,
            Source=new System.Windows.Media.Imaging.BitmapImage(new Uri(logo))});
        Note("This product uses the TMDB API but is not endorsed or certified by TMDB.");
        Note("电影资料与图片来源见 content/CATALOG-CREDITS.md。影片授权与署名见影片详情和 content/CREDITS.md。应用图标是以《再见绘梨》中的绘梨为原型重新创作的同人图。");
    }

    private void CommentSettings()
    {
        ShowDrawer("弹幕来源与屏蔽词");
        DrawerBody.Children.Add(Paragraph("开启后，匹配的影片会按视频编号读取哔哩哔哩公开弹幕。播放器内可指定 BV、av 或 ep 号，也能拖入 XML 和 JSON。"));
        var filter=Input("屏蔽词","屏蔽词用逗号隔开，包含任一词的弹幕都会隐藏。");
        filter.MaxLength=512;
        filter.Text=P.CommentFilter;
        Divider();
        AddHeading("兼容弹弹play 的弹幕库");
        DrawerBody.Children.Add(Paragraph("可选。填写有权使用的公开 HTTPS 服务地址。只有主动在弹幕库里搜索时才发送片名，选中后按剧集编号读取关联弹幕。"));
        var url=Input("弹幕库地址","服务根地址或 /api/v2 地址。请勿填写账号或密钥。");
        url.MaxLength=1024;
        url.Text=P.CommentService;
        var err=Paragraph("");err.Foreground=BrushOf("Accent");DrawerBody.Children.Add(err);
        DrawerBody.Children.Add(ActionButton("保存",()=>
        {
            string address=url.Text.Trim();
            if (address.Length!=0)
            {
                try { address=CommentProvider.ApiRoot(address).AbsoluteUri; }
                catch (InvalidDataException e) { err.Text=e.Message;return; }
            }
            P.CommentFilter=filter.Text.Trim();
            P.CommentService=address;
            _desk.Save();HideDrawer();BuildSettings();Toast("已保存弹幕设置");
        },"Strong"));
        if (!App.BackgroundCheck) filter.Focus();
    }

    private void AddRuleForm()
    {
        ShowDrawer("添加在线片源");
        DrawerBody.Children.Add(Paragraph("填写有权使用的公开 HTTPS 接口。支持 MacCMS V10 电影检索，不加载外部脚本或网页播放器。"));
        var name=Input("名称","片源名称");
        var url=Input("接口地址","接口地址，例如 https://example.org/api.php/provide/vod");
        var err=Paragraph(""); err.Foreground=BrushOf("Accent"); DrawerBody.Children.Add(err);
        DrawerBody.Children.Add(ActionButton("保存并启用",()=>
        {
            if(name.Text.Trim().Length is 0 or >50 || !Imports.IsEndpoint(url.Text.Trim())) { err.Text="请填写名称和公开 HTTPS 接口。";return; }
            var rule=new SourceRule(name.Text.Trim(),url.Text.Trim());
            if(_desk.AllRules.Any(x=>x.Id==rule.Id)){err.Text="这个接口已经存在。";return;}
            if(P.Custom.Count+_desk.DefaultRules.Count>=40){err.Text="片源已达到 40 个，请先移除不使用的片源。";return;}
            P.Custom.Add(rule); ApplySources((P.SelectedSites??[]).Append(rule.Id),P.SearchArchive); Toast("已添加片源");
        },"Strong"));
        if (!App.BackgroundCheck) name.Focus();
    }

    private void ImportJson(bool sourceList)
    {
        var picker=new OpenFileDialog
        {
            Title=sourceList?"导入片源配置":"导入电影片单",
            Filter=sourceList?"JSON 片源列表|*.json":"M3U 或 JSON 片单|*.m3u;*.m3u8;*.json;*.txt"
        };
        if(picker.ShowDialog(this)!=true) return;
        try
        {
            if(new FileInfo(picker.FileName).Length>4_000_000) throw new InvalidDataException("文件超过 4 MB。");
            string data=File.ReadAllText(picker.FileName,Encoding.UTF8);
            if(!sourceList){ AddImports(Imports.Playlist(data)); return; }
            var existing=_desk.AllRules.Select(x=>x.Id).ToHashSet();
            var rules=Imports.Rules(data).Where(x=>!existing.Contains(x.Id)).Take(Math.Max(0,40-existing.Count)).ToList();
            if(rules.Count==0) {Toast("未找到可新增的 HTTPS 片源。");return;}
            ShowDrawer("确认导入片源");
            DrawerBody.Children.Add(Paragraph("启用后，搜索时会向以下接口发送片名。"));
            foreach(var r in rules) DrawerBody.Children.Add(Paragraph(Display.Join(r.Name,new Uri(r.Url).IdnHost)));
            DrawerBody.Children.Add(ActionButton($"启用 {rules.Count} 个片源",()=>
            { P.Custom.AddRange(rules); ApplySources((P.SelectedSites??[]).Concat(rules.Select(r=>r.Id)),P.SearchArchive); Toast("导入完成"); },"Strong"));
        }
        catch(Exception e) when(e is IOException or InvalidDataException or UnauthorizedAccessException or ArgumentException or JsonException or InvalidOperationException)
        { Toast("无法导入，请检查文件格式。"+e.Message); }
    }
}
