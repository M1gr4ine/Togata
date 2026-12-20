using System.Windows.Automation;
using System.Windows.Media.Animation;

namespace Togata.App;

public partial class MainWindow
{
    private bool LibraryFiltersActive =>
        _group!="全部类型" || _area!="不限地区" || _era!="不限年代" || _order!="默认顺序" ||
        P.QualityLocked || _channel=="典藏" && _filter!="全部" ||
        _channel=="外网" && (_externalKind!="全部片目" || _externalSite!="全部外网站点" || _externalSubs!="不限字幕");

    private void ClearLibraryFilters()
    {
        _group="全部类型"; _area="不限地区"; _era="不限年代"; _order="默认顺序";
        _externalKind="全部片目"; _externalSite="全部外网站点"; _externalSubs="不限字幕";
        if(_channel=="典藏")_filter="全部";
        _filterPanel="";
        _pageNumber=1;
        _onlinePages.Clear();
        if(P.QualityLocked) SetQuality(QualityMode.Hd,false);
        else Navigate(Page.Library);
    }

    private bool LibraryMatches(Film film) =>
        (_group=="全部类型" || film.Genres.Any(g=>g.Contains(_group,StringComparison.Ordinal))) && InFilters(film);

    private void DescribeLibraryEmpty()
    {
        if(!LibraryFiltersActive)return;
        EmptyTitle.Text="没有符合筛选条件的电影";
        EmptyHint.Text=_channel=="在线"?"当前页没有匹配结果。可清除筛选或换一页查看。":"可以清除筛选，也可以更换范围或搜索片名。";
        EmptyAction.Content="清除筛选";
        EmptyAction.Visibility=Visibility.Visible;
    }

    private void BuildLibraryFilters(string[] channels)
    {
        var bar=new WrapPanel{Margin=new Thickness(-3,0,0,0)};
        var choices=new WrapPanel{Margin=new Thickness(-7,11,0,1)};
        CinemaFilters.Children.Add(bar);
        CinemaFilters.Children.Add(choices);
        void Changed(bool clearOnline=false)
        {
            _pageNumber=1;
            if(clearOnline)_onlinePages.Clear();
            Navigate(Page.Library);
        }
        void Row(string name,IEnumerable<string> source,string selected,Action<string> select,bool active=false)
        {
            var items=source.ToArray();
            var control=ActionButton("",()=>
            {
                _filterPanel=_filterPanel==name?"":name;
                CinemaPage();
            },"Flat");
            bool open=name==_filterPanel;
            bool changed=active || items[0]!=selected;
            var caption=new StackPanel {Orientation=Orientation.Horizontal};
            var heading=Label(name,"Small");
            heading.Margin=new Thickness(0,1,8,0);
            caption.Children.Add(heading);
            var label=Label(selected);
            label.FontWeight=changed||open?FontWeights.SemiBold:FontWeights.Normal;
            caption.Children.Add(label);
            var chevron=new LineIcon("down",14){Margin=new Thickness(9,3,0,0)};
            if(open)chevron.LayoutTransform=new RotateTransform(180);
            caption.Children.Add(chevron);
            control.Content=caption;
            control.Padding=Material?new Thickness(15,8,13,8):new Thickness(6,7,8,7);
            control.Margin=new Thickness(0,0,Material?10:16,4);
            control.Foreground=BrushOf(changed||open?"Accent":"Bright");
            control.Background=Material?Paint(open||changed?"#FFD9C8":"#F4E7DF"):Brushes.Transparent;
            control.ToolTip=name;
            AutomationProperties.SetName(control,"筛选"+name+"，"+selected);
            bar.Children.Add(control);
            if(!open)return;
            foreach(var item in items)choices.Children.Add(TextTab(item,()=>
            {
                _filterPanel="";
                if(item!=selected)select(item); else CinemaPage();
            },item==selected));
        }

        Row("范围",channels,_channel,value=>ChooseChannel(value),false);
        if(_channel=="典藏")
            Row("分类",["全部","海外","有声轨","长片","华语经典","中篇","随片字幕","弹幕索引"],
                QualityPolicy.ShelfGrade(_filter)!=null?"全部":_filter,value=>{_filter=value;Changed();});
        if(_channel=="外网")
        {
            var hosts=_desk.ForeignFilms.SelectMany(f=>f.Sources).Select(Catalog.ExternalHost)
                .Where(x=>x.Length>0).Prepend("全部外网站点").Distinct().ToArray();
            if(!hosts.Contains(_externalSite))_externalSite=hosts[0];
            if(!_desk.ForeignFilms.Any(f=>Catalog.Station(f)==Catalog.Recent))_externalKind="全部片目";
            else Row("片目",["全部片目","近年长片","近年纪录片","重制版","舞台实录"],_externalKind,value=>{_externalKind=value;Changed();});
            Row("站点",hosts,_externalSite,value=>{_externalSite=value;Changed();});
            Row("字幕",["不限字幕","英文字幕","有字幕"],_externalSubs,value=>{_externalSubs=value;Changed();});
        }
        var groups=_channel=="精选"?new[]{"全部类型","剧情","科幻","动作","动画","喜剧","爱情","犯罪","悬疑","战争","奇幻","冒险","恐怖","纪录"}:
            new[]{"全部类型"}.Concat(CinemaIndex.Genres);
        if(_channel!="片源目录" || _desk.DirectoryFilms.Any(f=>f.Genres.Length>0))
            Row("类型",groups,_group,value=>{_group=value;Changed(true);});
        Row("地区",["不限地区","华语","香港","台湾","日本","韩国","美国","英国","法国","欧美","印度","其他"],
            _area,value=>{_area=value;Changed();});
        Row("年份",["不限年代","近两年","2020 年代","2010 年代","2000 年代","90 年代","更早"],
            _era,value=>{_era=value;Changed();});
        string grade=(P.FilterGrade??(_channel=="典藏"?QualityPolicy.ShelfGrade(_filter):null))?.Title()??"不限画质";
        Row("画质",["不限画质","4K","2K","1080p","720p"],grade,value=>
        {
            if(_channel=="典藏" && QualityPolicy.ShelfGrade(_filter)!=null)_filter="全部";
            if(value=="不限画质")
            {
                if(P.QualityLocked)SetQuality(QualityMode.Hd,false);
                else Navigate(Page.Library);
            }
            else if(QualityPolicy.ShelfGrade(value) is {} mode)
            {
                if(P.QualityLocked && P.Quality==mode)Navigate(Page.Library);
                else SetQuality(mode);
            }
        });
        Row("排序",_channel=="片源目录"?["默认顺序","较新上映","较早上映"]:
            ["默认顺序","较新上映","较早上映","片长由短到长","片长由长到短"],_order,value=>{_order=value;Changed();});
        var clear=ActionButton("清除筛选",ClearLibraryFilters,"Link");
        clear.IsEnabled=LibraryFiltersActive;
        clear.Margin=new Thickness(3,0,0,4);
        bar.Children.Add(clear);
        choices.Visibility=Visible(choices.Children.Count>0);
    }
}
