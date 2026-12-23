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

    private static readonly string[] AllGenres=["全部类型",..CinemaIndex.Genres,"奇幻","冒险"];
    private static readonly string[] Regions=["不限地区","华语","香港","台湾","日本","韩国","美国","英国","法国","欧美","印度","其他"];
    private static readonly string[] Periods=["不限年代","近两年","2020 年代","2010 年代","2000 年代","90 年代","更早"];
    private static readonly string[] Grades=["不限画质","4K","2K","1080p","720p"];
    private static readonly string[] Orders=["默认顺序","较新上映","较早上映","片长由短到长","片长由长到短","片名排序"];
    private static readonly BtOrder[] BtOrders=[BtOrder.Recommended,BtOrder.Newest,BtOrder.Oldest,BtOrder.Shortest,BtOrder.Longest,BtOrder.Title];

    private string[] _ordinaryChannels=[];
    private void CollapseOrdinaryFilters()
    {
        _filterPanel="";
        BuildLibraryFilters(_ordinaryChannels);
    }

    private void BuildBtFilters(BtBrowser browser)=>BuildLibraryFilters([],browser);

    private void BuildLibraryFilters(string[] channels,BtBrowser? browser=null)
    {
        if(browser==null)_ordinaryChannels=channels;
        var host=browser==null?CinemaFilters:BtFilters;
        host.Children.Clear();
        string panel=browser?.PanelName??_filterPanel;
        var bar=new WrapPanel{Margin=new Thickness(-3,0,0,0)};
        var choices=new WrapPanel{Margin=new Thickness(-7,11,0,1)};
        host.Children.Add(bar);
        host.Children.Add(choices);
        Vector selection=default;
        var labels=new List<string>();
        void Expand(string name)
        {
            var direction=BrowseMotion.Between(bar,labels.IndexOf(panel),labels.IndexOf(name));
            if(browser!=null)browser.PanelName=name;
            else
            {
                _filterPanel=name;
                _lists.Remove(Page.Library);
            }
            BuildLibraryFilters(channels,browser);
            if(name!="")
            {
                var next=(FrameworkElement)host.Children[1];
                if(panel=="")BrowseMotion.Reveal(next,dy:-10,milliseconds:205);
                else BrowseMotion.FollowTab(next,direction);
            }
            if(!App.BackgroundCheck && host.IsVisible)
            {
                var button=((WrapPanel)host.Children[0]).Children.OfType<Button>()
                    .FirstOrDefault(b=>Equals(b.ToolTip,name==""?panel:name));
                button?.Focus();
            }
        }
        void Finish(bool active,Action reset)
        {
            var clear=ActionButton("清除筛选",reset,"Link");
            clear.IsEnabled=active;
            clear.Margin=new Thickness(3,0,0,4);
            bar.Children.Add(clear);
            choices.Visibility=Visible(choices.Children.Count>0);
        }
        void Changed(bool clearOnline=false)
        {
            _pageNumber=1;
            if(clearOnline)_onlinePages.Clear();
            Navigate(Page.Library);
        }
        void Row(string name,IEnumerable<string> source,string selected,Action<string> select,bool active=false)
        {
            labels.Add(name);
            var items=source.ToArray();
            bool open=name==panel;
            var control=ActionButton("",()=>Expand(open?"":name),"Flat");
            bool changed=active || items[0]!=selected;
            var caption=new StackPanel {Orientation=Orientation.Horizontal};
            var heading=Label(name,"Small");
            heading.Margin=new Thickness(0,1,8,0);
            caption.Children.Add(heading);
            var label=Label(selected);
            label.FontWeight=changed||open?FontWeights.SemiBold:FontWeights.Normal;
            caption.Children.Add(label);
            var chevron=new LineIcon("down",14){Margin=new Thickness(9,3,0,0)};
            chevron.RenderTransformOrigin=new Point(.5,.5);
            var spin=new RotateTransform(open?180:0);
            chevron.RenderTransform=spin;
            if(open && BrowseMotion.Enabled(host))
                spin.BeginAnimation(RotateTransform.AngleProperty,BrowseMotion.Ease(0,180,210));
            caption.Children.Add(chevron);
            control.Content=caption;
            control.Padding=new Thickness(6,7,8,7);
            control.Margin=new Thickness(0,0,16,4);
            control.Foreground=BrushOf(changed||open?"Accent":"Bright");
            control.Background=Brushes.Transparent;
            control.ToolTip=name;
            AutomationProperties.SetName(control,"筛选"+name+"，"+selected);
            bar.Children.Add(control);
            if(!open)return;
            int current=Array.IndexOf(items,selected);
            foreach(var item in items)
            {
                int index=choices.Children.Count;
                choices.Children.Add(TextTab(item,()=>
                {
                    if(item==selected){Expand("");return;}
                    selection=BrowseMotion.Between(choices,current,index);
                    if(browser==null)_filterPanel="";
                    else browser.PanelName="";
                    select(item);
                    if(browser==null)BrowseMotion.FollowTab(ListPage,selection);
                },item==selected));
            }
        }

        if(browser!=null)
        {
            var f=browser.Filter;
            void Apply(BtBrowseFilter next)=>browser.SetFilters(next with {Query=browser.Filter.Query},selection);
            string scope=(f.Russian,f.Upgrades) switch
            {
                (true,true)=>"俄站升级",(true,_)=>"只看俄站",(_,true)=>"原片升级",_=>"全部"
            };
            Row("范围",["全部","原片升级","只看俄站","俄站升级"],scope,value=>
                Apply(f with {Russian=value is "只看俄站" or "俄站升级",Upgrades=value is "原片升级" or "俄站升级"}));
            Row("类型",AllGenres,f.Genre,value=>Apply(f with {Genre=value}));
            Row("地区",Regions,f.Region,value=>Apply(f with {Region=value}));
            Row("年份",[..Periods,"2021 年起"],f.Recent?"2021 年起":f.Period,value=>
                Apply(f with {Period=value=="2021 年起"?Periods[0]:value,Recent=value=="2021 年起"}));
            Row("画质",Grades,f.Quality==null?Grades[0]:BtListing.Label(f.Quality),
                value=>Apply(f with {Quality=BtListing.Tiers.FirstOrDefault(g=>BtListing.Label(g)==value)}));
            Row("排序",Orders,Orders[Math.Max(0,Array.IndexOf(BtOrders,f.Order))],
                value=>Apply(f with {Order=BtOrders[Array.IndexOf(Orders,value)]}));
            Finish(f!=new BtBrowseFilter(f.Query),()=>Apply(new(f.Query)));
            return;
        }

        Row("范围",channels,_channel,value=>ChooseChannel(value),false);
        if(_channel=="典藏")
            Row("分类",["全部","海外","有声轨","长片","华语经典","中篇","随片字幕"],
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
        var groups=_channel=="在线"?new[]{"全部类型"}.Concat(CinemaIndex.Genres):AllGenres;
        if(_channel!="片源目录" || _desk.DirectoryFilms.Any(f=>f.Genres.Length>0))
            Row("类型",groups,_group,value=>{_group=value;Changed(true);});
        Row("地区",Regions,
            _area,value=>{_area=value;Changed();});
        Row("年份",Periods,
            _era,value=>{_era=value;Changed();});
        string grade=(P.FilterGrade??(_channel=="典藏"?QualityPolicy.ShelfGrade(_filter):null))?.Title()??"不限画质";
        Row("画质",Grades,grade,value=>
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
            Orders,_order,value=>{_order=value;Changed();});
        Finish(LibraryFiltersActive,ClearLibraryFilters);
    }
}
