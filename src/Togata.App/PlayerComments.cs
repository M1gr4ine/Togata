using System.Windows.Automation;
using System.Windows.Controls.Primitives;
using Microsoft.Win32;

namespace Togata.App;

public partial class PlayerPane
{
    private CancellationTokenSource? _commentLoad;
    private IReadOnlyList<TimedComment>? _commentRows;
    private string _commentLabel="";
    private double _commentDuration,_commentOffset,_captionOffset;
    private int _shownComments,_commentAdjustment;
    private bool _wantComments,_commentBusy;
    private double CommentDuration => _state.Duration>0?_state.Duration:_movie?.DurationSeconds??0;
    private CommentProvider Comments=>new(_desk.Http);

    private void CancelCommentLoad()
    {
        _commentLoad?.Cancel();
        _commentLoad?.Dispose();
        _commentLoad=null;
        _commentBusy=false;
    }

    private void ClearComments()
    {
        CancelCommentLoad();
        _commentRows=null;
        _commentLabel="";
        _commentDuration=0;
        _shownComments=0;
        _commentOffset=0;
        _captionOffset=0;
        _wantComments=false;
    }

    private void ResetComments()
    {
        ClearComments();
        _wantComments=P.ShowComments;
        UpdateCommentButton();
    }

    private IReadOnlyList<CommentReference> CommentChoices()
    {
        if (_movie==null) return [];
        return CommentProvider.Find(_desk.CommentIndex,_movie,CommentDuration);
    }

    private void StartComments(bool user=false)
    {
        if (!_wantComments || !_playing || _movie==null) return;
        if (!user) { _shownComments=0; UpdateCommentButton(); }
        if (_commentRows!=null && Math.Abs(CommentDuration-_commentDuration)<=Math.Clamp(CommentDuration*.01,5,60))
        {
            ApplyComments(user);
            return;
        }
        _commentRows=null;_shownComments=0;_commentLabel="";
        var match=CommentChoices().FirstOrDefault(r=>r.SameLength(CommentDuration));
        if (match!=null) LoadBili(match,user);
        else
        {
            _wantComments=false;
            UpdateCommentButton();
            if(user)
            {
                if(!App.BackgroundCheck) CommentMenu();
                else InfoMessage("未匹配到同版弹幕，可手动选择来源");
            }
        }
    }

    private void UpdateCommentButton()
    {
        bool on=_wantComments && _shownComments>0;
        IndicateComments(on,_commentBusy);
        string action=_commentBusy?"取消读取":on?"关闭弹幕":"开启弹幕";
        CommentButton.ToolTip=Display.Join(action+" (D)",on?$"{_shownComments:N0} 条":"");
        AutomationProperties.SetName(CommentButton,action);
    }
    private void ToggleCommentsClick(object sender,RoutedEventArgs e)=>ToggleComments();
    private void ToggleComments()
    {
        if (!_playing || _movie==null || _engine==null) { InfoMessage("开播后可选弹幕");return; }
        if (_commentBusy)
        {
            // A cancelled query or reflow must not disable the previous
            // track, or change the preference for the next film.
            CancelCommentLoad();
            _wantComments=_shownComments>0;
            UpdateCommentButton();
            return;
        }
        if (_wantComments && _shownComments>0)
        {
            CancelCommentLoad();
            _engine.SetTimedComments(null);
            _wantComments=false;
            _shownComments=0;
            P.ShowComments=false;
            _desk.Save();
            UpdateCommentButton();
            InfoMessage("弹幕已关闭");
            return;
        }
        _wantComments=true;
        StartComments(true);
    }

    private CancellationToken BeginCommentLoad()
    {
        CancelCommentLoad();
        _commentLoad=CancellationTokenSource.CreateLinkedTokenSource(_attempt?.Token??_lifetime.Token);
        _commentBusy=true;
        UpdateCommentButton();
        return _commentLoad.Token;
    }

    private void CommentProblem(Exception e,bool user)
    {
        App.Log("comments unavailable "+e.GetType().Name);
        _commentBusy=false;
        _wantComments=_shownComments>0;
        UpdateCommentButton();
        if (user) InfoMessage(e is InvalidDataException ? e.Message : "读取弹幕失败，可换来源或导入文件");
    }

    private void LoadBili(CommentReference match,bool user) =>
        LoadComments(ct=>Comments.ReadBiliAsync(match.Cid,ct),"哔哩哔哩 · "+match.Bvid+(match.Page>1?"  P"+match.Page:""),user);
    private void ApplyComments(bool user)
    {
        if (_commentRows is {} rows) LoadComments(_=>Task.FromResult(rows),_commentLabel,user,true);
    }
    private async void LoadComments(Func<CancellationToken,Task<IReadOnlyList<TimedComment>>> read,string label,bool user,bool reuse=false)
    {
        if (_movie==null || !_playing || _engine==null || _attempt==null) return;
        var token=BeginCommentLoad();
        double duration=CommentDuration, aspect=_state.Width>0 && _state.Height>0 ? _state.Width/(double)_state.Height : 16d/9;
        var adjustment=_commentAdjustment;
        try
        {
            var rows=await Task.Run(()=>read(token),token);
            if (token.IsCancellationRequested) return;
            if (rows.Count==0) throw new InvalidDataException("这条来源暂时没有弹幕，可换一个版本");
            // Keep the fetched rows while density and opacity change. Coalesce
            // rapid edits, and do not let a stale composition win the race.
            (int density,int opacity,string blocked) Settings()=>(P.CommentDensity,P.CommentOpacity,P.CommentFilter);
            (int density,int opacity,string blocked) settings;
            int count;
            do
            {
                settings=Settings();
                var script=await Task.Run(()=>TimedComments.Compose(rows,duration,aspect,
                    settings.density,settings.opacity,settings.blocked,token),token);
                if(token.IsCancellationRequested) return;
                count=script.Count;
                if(settings!=Settings()) continue;
                if(count==0)
                {
                    if (reuse)
                    {
                        _engine.SetTimedComments(null);
                        _shownComments=0;
                    }
                    throw new InvalidDataException("当前片段没有可显示的弹幕，请检查屏蔽词和版本");
                }
                double offset=reuse||adjustment!=_commentAdjustment?_commentOffset:0;
                bool installed=await _engine.InstallTimedCommentsAsync(script.Content,offset,token);
                if (token.IsCancellationRequested) return;
                if(!installed)
                {
                    _shownComments=0;
                    throw new InvalidDataException("这条弹幕无法显示，请换一个版本");
                }
                if (adjustment!=_commentAdjustment) _engine.SetCommentDelay(_commentOffset);
                else _commentOffset=offset;
            } while(settings!=Settings());
            _commentRows=rows;
            _commentLabel=label;
            _commentDuration=duration;
            _wantComments=true;
            _shownComments=count;
            if(user && label!="本地弹幕" && !P.ShowComments) {P.ShowComments=true;_desk.Save();}
            App.Log($"comments ready received={rows.Count} scheduled={count} density={settings.density} offset={_commentOffset:F1}");
            _commentBusy=false;
            UpdateCommentButton();
            if(user) InfoMessage(Display.Join(label,$"{count:N0} 条弹幕"));
        }
        catch (Exception ex)
        {
            if(!token.IsCancellationRequested) CommentProblem(ex,user);
        }
    }

    private void CommentMenuClick(object sender,RoutedEventArgs e)=>CommentMenu();
    private void CommentMenu()
    {
        if (App.BackgroundCheck || !_playing || _movie==null || !Menu("弹幕",CommentsMore)) return;
        bool on=_shownComments>0 && _wantComments;
        var choices=CommentChoices();
        if (on || _commentBusy || _commentRows!=null || choices.Any(r=>r.SameLength(CommentDuration)))
            Option(_commentBusy?"取消读取":on?"关闭弹幕":"开启弹幕",ToggleComments,on,
                on?Display.Join(_commentLabel,$"{_shownComments:N0} 条"):"跟随影片进度，给下方字幕留出空间");
        else Caption("没有自动匹配的版本。可以指定 B 站视频或导入弹幕。");
        foreach(var link in choices.Take(5))
        {
            bool close=link.SameLength(CommentDuration);
            Option("哔哩哔哩  ·  "+link.Name,()=>LoadBili(link,true),on && _commentLabel.Contains(link.Bvid,StringComparison.Ordinal),
                Display.Join(link.Bvid,Display.Time(link.Duration),close?"片长相符":"与正在播放的片长有差异"));
        }
        Option("指定 B 站视频",InputVideo,false,"粘贴视频链接、BV 号或 ep 号");
        if(P.CommentService.Length>0)
            Option("从弹幕库搜索",()=>FindEpisode(_movie?.Origin==Core.Origin.Personal?"":_movie?.Title??""),
                false,new Uri(P.CommentService).IdnHost);
        Option("导入弹幕文件…",ImportComments,false,"B 站 XML 或弹弹play JSON");
        if (on) TimeAdjustment(true);
        CommentLevels("密度",["轻量","标准","丰富"],P.CommentDensity,i=>P.CommentDensity=i);
        CommentLevels("不透明度",["55%","82%","100%"],P.CommentOpacity<70?0:P.CommentOpacity<95?1:2,
            i=>P.CommentOpacity=i==0?55:i==1?82:100);
        Caption("屏蔽词与兼容弹幕库可在偏好设置中修改。");
    }

    private void CommentLevels(string caption,string[] levels,int selected,Action<int> set)
    {
        var line=new DockPanel{Margin=new(8,5,5,4),MinWidth=304};
        line.Children.Add(new TextBlock{Text=caption,Width=84});
        var options=new UniformGrid{Columns=3};
        for(int i=0;i<levels.Length;i++)
        {
            int index=i;
            var control=MiniButton(levels[i],caption+levels[i],()=>
            {
                if(index==selected) return;
                set(index);_desk.Save();
                if(_wantComments && _commentRows!=null && !_commentBusy) ApplyComments(false);
                for (int j=0;j<options.Children.Count;j++)
                    ((Button)options.Children[j]).Tag=index==j?"active":null;
                selected=index;
            });
            if(selected==i) control.Tag="active";
            options.Children.Add(control);
        }
        line.Children.Add(options);SheetList.Children.Add(line);
    }
    private Button MiniButton(string title,string hint,Action action)
    {
        var button=new Button {Style=(Style)FindResource("Tool"),Content=title,Height=34,MinWidth=42,ToolTip=hint};
        AutomationProperties.SetName(button,hint);
        button.Click+=(_,_)=>action();
        return button;
    }
    private void TimeAdjustment(bool comment)
    {
        string label=comment?"弹幕":"字幕";
        double Current()=>comment?_commentOffset:_captionOffset;
        var header=new TextBlock{Margin=new(9,12,6,4),Foreground=(Brush)FindResource("Subtle"),FontSize=12};
        void CaptionTime()=>header.Text=label+"时间    "+(Math.Abs(Current())<.01?"同步":(Current()>0?"延后 ":"提前 ")+Math.Abs(Current()).ToString("0.0")+" 秒");
        CaptionTime(); SheetList.Children.Add(header);
        var row=new UniformGrid{Columns=5,Margin=new(3,0,2,4),MinWidth=300};
        foreach(double delta in new[]{-5,-.5,0,.5,5})
            row.Children.Add(MiniButton(delta==0?"归零":delta.ToString("+0.#;-0.#")+" s",
                delta==0?label+"时间归零":label+(delta>0?"延后":"提前")+Math.Abs(delta)+" 秒",()=>
            {
                var value=delta==0?0:Math.Clamp(Current()+delta,-600,600);
                if(comment) { ++_commentAdjustment;_engine?.SetCommentDelay(_commentOffset=value); }
                else _engine?.SetCaptionDelay(_captionOffset=value);
                CaptionTime();
            }));
        SheetList.Children.Add(row);
    }

    private void InputBox(string caption,string initial,string action,Action<string> go)
    {
        Caption(caption);
        var row=new DockPanel{Margin=new(8,3,2,9),MinWidth=330};
        var field=new TextBox{Text=initial,MaxLength=2048,Padding=new(8,6,8,6),MinWidth=211,Height=36,
            Foreground=(Brush)FindResource("Bright"),Background=(Brush)FindResource("Deck"),
            BorderThickness=new(1),BorderBrush=(Brush)FindResource("Line"),CaretBrush=Brushes.White,
            VerticalContentAlignment=VerticalAlignment.Center};
        void Submit()
        {
            string input=field.Text.Trim();
            if(input.Length==0) {field.Focus();return;}
            Sheet.IsOpen=false;
            go(input);
        }
        field.PreviewKeyDown+=(_,e)=>
        {
            if (e.Key==Key.Enter) {e.Handled=true; Submit();}
            else if(e.Key==Key.Escape) {e.Handled=true; Sheet.IsOpen=false;}
        };
        AutomationProperties.SetName(field,caption);
        var button=MiniButton(action,action,Submit);
        button.Width=60;
        DockPanel.SetDock(button,Dock.Right);
        row.Children.Add(button);row.Children.Add(field);SheetList.Children.Add(row);
        _=Dispatcher.BeginInvoke(DispatcherPriority.Input,new Action(()=>
        {
            if(field.IsVisible && _owner.IsActive && !App.BackgroundCheck) { field.Focus();field.SelectAll(); }
        }));
    }
    private bool CanPresentComments(int request) =>
        request==_interaction && _owner.IsActive && _playing && !Sheet.IsOpen && !_scrub.Dragging &&
        !Volume.IsMouseCaptured && !App.BackgroundCheck;

    private void InputVideo()
    {
        if(App.BackgroundCheck || !Menu("B 站弹幕",CommentsMore)) return;
        InputBox("BV 号、ep 号或完整链接，分 P 链接可保留 ?p=2。","","查找",ResolveCommentLink);
        Caption("只读取公开的时长和弹幕。不会登录、发送评论或更换播放线路。");
    }
    private async void ResolveCommentLink(string input)
    {
        int request=_interaction;
        var token=BeginCommentLoad();
        try
        {
            var video=await Comments.ResolveVideoAsync(input,token);
            if(token.IsCancellationRequested) return;
            _commentBusy=false; UpdateCommentButton();
            if(!CanPresentComments(request) || !Menu("确认视频",CommentsMore)) return;
            Caption(Display.Join(video.Name,video.Bvid,Display.Time(video.Duration)));
            if(!video.SameLength(CommentDuration))
                Caption("当前电影长 "+Display.Time(CommentDuration)+"。剪辑可能不同，可在弹幕设置里调整时间。");
            Option("读取这条视频的弹幕",()=>LoadBili(video,true));
            Option("换一个视频",InputVideo);
        }
        catch(Exception ex){if(!token.IsCancellationRequested) CommentProblem(ex,true);}
    }
    private async void FindEpisode(string term)
    {
        if(App.BackgroundCheck || !_playing || P.CommentService.Length==0) return;
        if(!FilmSearch.IsSearchTerm(term))
        {
            if(Menu("搜索弹幕",CommentsMore)) InputBox("只发送输入的片名，不发送本地文件路径。","","搜索",FindEpisode);
            return;
        }
        int request=_interaction;
        var token=BeginCommentLoad();
        string endpoint=P.CommentService;
        try
        {
            var hits=await Comments.SearchAsync(endpoint,term,token);
            if(token.IsCancellationRequested) return;
            _commentBusy=false; UpdateCommentButton();
            if(!CanPresentComments(request) || !Menu("选择版本",CommentsMore)) return;
            InputBox("在 "+new Uri(endpoint).IdnHost+" 搜索电影",term,"搜索",FindEpisode);
            if(hits.Count==0) Caption("没有找到结果，请试试原名。");
            foreach(var episode in hits)
                Option(episode.Title,()=>LoadComments(ct=>Comments.ReadEpisodeAsync(endpoint,episode.Number,ct),episode.Title,true),false,episode.Episode);
        }
        catch(Exception ex){if(!token.IsCancellationRequested) CommentProblem(ex,true);}
    }
    private void ImportComments()
    {
        if(App.BackgroundCheck || !_playing) return;
        var picker=new OpenFileDialog{Title="打开弹幕文件",Filter="弹幕文件|*.xml;*.json",Multiselect=false};
        if(picker.ShowDialog(_owner)==true) ReadCommentFile(picker.FileName);
    }

    internal void ReadCommentFile(string path)
    {
        if (!_playing || _movie==null || App.BackgroundCheck) return;
        if(!Path.IsPathFullyQualified(path) || path.StartsWith(@"\\",StringComparison.Ordinal) ||
            Path.GetExtension(path).ToLowerInvariant() is not (".json" or ".xml"))
        { InfoMessage("请打开本机 XML 或 JSON 弹幕文件");return; }
        LoadComments(async token=>
        {
            await using var stream=new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.Read,16384,true);
            if(stream.Length is <=0 or > TimedComments.MaxBytes) throw new InvalidDataException("弹幕文件须小于 6 MiB");
            var bytes=new byte[(int)stream.Length];
            await stream.ReadExactlyAsync(bytes,token);
            return TimedComments.Parse(bytes,token);
        },"本地弹幕",true);
    }
}
