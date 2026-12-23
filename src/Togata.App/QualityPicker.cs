using System.Windows.Automation;
using System.Windows.Controls.Primitives;

namespace Togata.App;

public partial class MainWindow
{
    private void ShowQuality()
    {
        AbortMatch();
        ShowDrawer("播放画质");
        AddHeading("筛选与播放");
        DrawerBody.Children.Add(Paragraph("默认优先 1080p。选一档只看对应影片，点「自动」显示全部。"));
        foreach (var mode in QualityPolicy.Choices)
        {
            var active=P.Quality==mode;
            var row=ActionButton("",()=>SetQuality(mode),"Flat");
            row.HorizontalContentAlignment=HorizontalAlignment.Stretch;
            row.Margin=new(0,0,0,4);row.Padding=new(16,0,16,0);row.Height=64;
            var line=new DockPanel();
            var mark=new LineIcon("check",20){Visibility=Visible(active)};
            DockPanel.SetDock(mark,Dock.Right);
            line.Children.Add(mark);
            var title=Label(mode.Title());
            title.FontSize=17;title.Width=88;title.FontWeight=FontWeights.SemiBold;
            line.Children.Add(title);
            var sub=Label(mode switch
            {
                QualityMode.Uhd => "2160p   /   超高清",
                QualityMode.Qhd => "1440p   /   QHD",
                QualityMode.Hd when P.QualityLocked && active => "全高清   /   只看此档",
                QualityMode.Hd when active => "默认优先   /   点击只看 1080p",
                QualityMode.Hd => "全高清",
                QualityMode.Economy => "高清   /   节省流量",
                _ => "显示全部   /   优先最高画质"
            },"Small");
            line.Children.Add(sub); row.Content=line;
            if (active) {row.Foreground=BrushOf("Accent");row.Background=BrushOf("Raised");}
            AutomationProperties.SetName(row,mode.Hint()+(active?"，当前":""));
            DrawerBody.Children.Add(row);
        }
        Divider();
        if(P.QualityPicked)
        {
            var restore=ActionButton("恢复默认匹配",()=>SetQuality(QualityMode.Hd,false),"Link");
            restore.HorizontalAlignment=HorizontalAlignment.Left;
            DrawerBody.Children.Add(restore);
        }
        AddHeading("按画质找片");
        var shelves=new UniformGrid { Columns=2,Rows=2,Margin=new(0,2,0,8) };
        foreach(var grade in QualityPolicy.Choices.Where(q=>q!=QualityMode.Highest))
        {
            int count=GradeMovies(grade).Count;
            var browse=ActionButton($"{grade.Title()}   ·   {count} 部",()=>ShowCollection(grade.Title()),"Secondary");
            browse.Tag=grade;
            browse.IsEnabled=count>0;
            browse.Margin=new(2,2,6,6); browse.Height=44;
            AutomationProperties.SetName(browse,$"浏览 {grade.Title()} 片单，{count} 部");
            shelves.Children.Add(browse);
        }
        DrawerBody.Children.Add(shelves);
        _gradeButtons=shelves;
        _gradeStatus=Paragraph("");
        DrawerBody.Children.Add(_gradeStatus);
        if (HasOnline)
            DrawerBody.Children.Add(ActionButton("再核对一批影片",()=>StartGradeCheck(true),"Link"));
        UpdateGradeCounts();
        var bt=ActionButton("BT 待测  ·  "+BtTitles.Length+" 部",()=>BtLibrary(),"Secondary");
        AutomationProperties.SetName(bt,$"浏览 BT 大片，{BtTitles.Length} 部候选，站点标称画质");
        var verify=ActionButton("批量核验 BT",OpenBtCheck,"Secondary");
        AutomationProperties.SetName(verify,"批量核验 BT 片源");
        var btBar=new UniformGrid{Rows=1,Columns=2};
        bt.Margin=verify.Margin=new Thickness(2,2,6,6);
        bt.Height=verify.Height=44;
        btBar.Children.Add(bt);
        btBar.Children.Add(verify);
        DrawerBody.Children.Add(btBar);
        var candidates=new WrapPanel();
        foreach(string grade in BtListing.Tiers)
        {
            int total=BtTitles.Count(t=>t.Includes(grade));
            var select=ActionButton($"{BtListing.Label(grade)}  {total}",()=>BtLibrary(selectedGrade:grade),"Link");
            select.IsEnabled=total>0;
            AutomationProperties.SetName(select,$"浏览站点标称 {BtListing.Label(grade)}，{total} 部长片候选");
            candidates.Children.Add(select);
        }
        DrawerBody.Children.Add(candidates);
        DrawerBody.Children.Add(Paragraph((P.QualityLocked?"点片单同步切换筛选档位。":"片单内按所选画质播放，保留平时的偏好。")+
            "\n上方片单按实测画质计数，BT 待测区显示站点标称数量。同片同档只计一次。"));
    }

    private UniformGrid QualityBar(Film? film=null,QualityMode? shelfGrade=null)
    {
        var row=new UniformGrid { Rows=1,Columns=QualityPolicy.Choices.Count,Height=40,
            MaxWidth=410,HorizontalAlignment=HorizontalAlignment.Stretch };
        int current=-1;
        foreach (var mode in QualityPolicy.Choices)
        {
            int index=row.Children.Count;
            var selected=(shelfGrade??P.Quality)==mode;
            if(selected)current=index;
            var button=TextTab(mode.Title(),()=>
            {
                var direction=BrowseMotion.Between(row,current,index);
                if(film!=null)
                {
                    Details(film,true,shelfGrade:mode);
                    BrowseMotion.FollowTab(DrawerBody,direction,distance:10);
                }
                else
                {
                    SetQuality(mode);
                    BrowseMotion.FollowTab(_preferenceBody,direction,distance:10);
                }
            },selected);
            if (film!=null)
                button.IsEnabled=QualityPolicy.CheckedRoute(film,mode,_desk.LibrarySources(film,mode))!=null;
            button.Padding=new(5,4,5,4);
            button.Margin=new(1,0,1,1);
            if (selected) button.Background=BrushOf("Raised");
            button.ToolTip=mode.Hint();
            AutomationProperties.SetName(button,mode.Hint()+(selected?"，当前":""));
            row.Children.Add(button);
        }
        return row;
    }

    private void SetQuality(QualityMode mode,bool picked=true)
    {
        bool changed=P.Quality!=mode || P.QualityPicked!=picked;
        P.Quality=mode;
        P.QualityPicked=picked;
        HideDrawer();
        if(!changed) return;
        AbortMatch();
        _desk.CancelWarm();
        _desk.Save();
        _pageNumber=1;
        _onlinePages.Clear();
        if(QualityPolicy.ShelfGrade(_filter)!=null) _filter="全部";
        RefreshAfterSelection();
    }

    private static string QualityNote(Profile profile,Film film,IReadOnlyList<MovieSource> ordered)
    {
        string levels=string.Join(" / ",QualityPolicy.VerifiedGrades(film,ordered).Select(QualityPolicy.Name));
        if (levels.Length==0) return "待核实画质，播放后按 I 查看实际分辨率。";
        if(profile.QualityLocked && !QualityPolicy.HasGrade(film,profile.Quality,ordered))
            return "未匹配到 "+profile.Quality.Title()+"，可手动选择 "+levels+"。";
        return "已核对  "+levels;
    }
}
