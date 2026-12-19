using System.Windows.Automation;
using System.Windows.Controls.Primitives;

namespace Togata.App;

public partial class MainWindow
{
    private void ShowQuality()
    {
        AbortMatch();
        ShowDrawer("播放画质");
        AddHeading("自动匹配片源");
        DrawerBody.Children.Add(Paragraph("默认优先 1080p。固定画质后，缺档时会提示你另选版本。"));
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
                QualityMode.Hd when P.QualityLocked && active => "全高清   /   固定",
                QualityMode.Hd => "全高清   /   默认优先",
                QualityMode.Economy => "高清   /   节省流量",
                _ => "优先最高可用画质"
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
            int count=_desk.Films.Count(f=>QualityPolicy.ShelfRoute(f,grade,f.Sources)!=null);
            var browse=ActionButton($"{grade.Title()}   ·   {count} 部",()=>ShowCollection(grade.Title()),"Secondary");
            browse.IsEnabled=count>0;
            browse.Margin=new(2,2,6,6); browse.Height=44;
            AutomationProperties.SetName(browse,$"浏览 {grade.Title()} 片单，{count} 部");
            shelves.Children.Add(browse);
        }
        DrawerBody.Children.Add(shelves);
        DrawerBody.Children.Add(Paragraph("点海报仅本次按所选画质播放，保留平时的偏好。\n宽银幕 4K 可能低于 2160 行。放映时按 I 键查看实际尺寸。"));
    }

    private UniformGrid QualityBar(Film? film=null,QualityMode? shelfGrade=null)
    {
        var row=new UniformGrid { Rows=1,Columns=QualityPolicy.Choices.Count,Height=40,
            MaxWidth=410,HorizontalAlignment=HorizontalAlignment.Stretch };
        foreach (var mode in QualityPolicy.Choices)
        {
            var selected=(shelfGrade??P.Quality)==mode;
            var button=TextTab(mode.Title(),()=>
            {
                if (film!=null && shelfGrade!=null) Details(film,true,shelfGrade:mode);
                else SetQuality(mode,true,film);
            },selected);
            if (film!=null && shelfGrade!=null)
                button.IsEnabled=QualityPolicy.ShelfRoute(film,mode,_desk.Sources(film,mode))!=null;
            button.Padding=new(5,4,5,4);
            button.Margin=new(1,0,1,1);
            if (selected) button.Background=BrushOf("Raised");
            button.ToolTip=mode.Hint();
            AutomationProperties.SetName(button,mode.Hint()+(selected?"，当前":""));
            row.Children.Add(button);
        }
        return row;
    }

    private void SetQuality(QualityMode mode,bool picked=true,Film? detail=null)
    {
        bool changed=P.Quality!=mode;
        P.Quality=mode;
        P.QualityPicked=picked;
        AbortMatch();
        _desk.CancelWarm();
        _desk.Save();
        BuildNavigation();
        if(detail==null) HideDrawer();
        if (changed && Searching && _query.Length>0) BeginSearch(_query,false);
        else if (_page==Page.Discover)
        {
            UpdateHero();
            BuildShelves();
        }
        else if (_page==Page.Options) BuildSettings();
        else foreach (var tile in Movies.Children.OfType<FilmTile>()) tile.Refresh(tile.Movie);
        if (detail!=null)
        {
            bool recheck=changed && detail.Origin==Origin.Community && HasOnline;
            Details(recheck ? detail with { Indexed=true } : detail,true);
        }
    }

    private static string QualityNote(Profile profile,IReadOnlyList<MovieSource> ordered)
    {
        string levels=QualityPolicy.Available(ordered);
        if (levels.Length==0) return "待核实画质，播放后按 I 查看实际分辨率。";
        if(profile.QualityLocked && !ordered.Any(s=>profile.Quality.Matches(s)))
            return "未匹配到 "+profile.Quality.Title()+"，可手动选择 "+levels+"。";
        return "已核对  "+levels;
    }
}
