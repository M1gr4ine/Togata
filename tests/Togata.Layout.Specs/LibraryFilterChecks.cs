using System.Windows.Automation;

namespace Togata.App;

// Only the navigation and persistence dependencies are stubs. The controls
// under test come from the checked-in production LibraryFilters.cs.
public partial class MainWindow
{
    private string _channel="典藏",_group="全部类型",_area="不限地区",_era="不限年代";
    private string _order="默认顺序",_filter="全部",_filterPanel="";
    private string _externalKind="全部片目",_externalSite="全部外网站点",_externalSubs="不限字幕";
    private int _pageNumber=1;
    private readonly Dictionary<int,List<Film>> _onlinePages=[];
    private static readonly string[] FilterChannels=["精选","在线","片源目录","外网","典藏","已核实","本机"];

    private bool InFilters(Film f)=>CinemaIndex.InRegion(f.Region,_area) && CinemaIndex.InPeriod(f.Year,_era);
    private void CinemaPage()
    {
        CinemaFilters.Children.Clear();
        BuildLibraryFilters(FilterChannels);
    }
    private Button TextTab(string text,Action click,bool selected)
    {
        var b=ActionButton(text,click,"Flat");
        b.Padding=new Thickness(11,7,11,7);
        b.Margin=new Thickness(0,0,1,1);
        b.FontWeight=selected?FontWeights.SemiBold:FontWeights.Normal;
        b.FontSize=13;
        b.Foreground=BrushOf(selected?"Accent":"Subtle");
        if(selected && Material)b.Background=Paint("#FFDACA");
        return b;
    }

    private void RunLibraryFilterChecks(Dictionary<string,bool> checks)
    {
        var oldPage=ListPage.Visibility;
        var oldHero=HeroFrame.Visibility;
        var oldShelves=Shelves.Visibility;
        var oldQuality=P.Quality;
        bool oldPicked=P.QualityPicked;
        var oldPreference=_preference;
        try
        {
            ShowLibraryLayer(true,false);
            ListPage.Visibility=Visibility.Visible;
            CinemaFilters.Visibility=Visibility.Visible;
            HeroFrame.Visibility=Shelves.Visibility=Visibility.Collapsed;
            P.Quality=QualityMode.Hd;P.QualityPicked=false;
            _channel="典藏";_filter="全部";_group="全部类型";_area="不限地区";
            _era="不限年代";_order="默认顺序";_filterPanel="";
            CinemaPage();
            void Layout()
            {
                var size=new Size(1318,848);
                Measure(size);Arrange(new Rect(size));UpdateLayout();
            }
            WrapPanel Bar()=>(WrapPanel)CinemaFilters.Children[0];
            WrapPanel Choices()=>(WrapPanel)CinemaFilters.Children[1];
            Button Row(string name)=>Bar().Children.OfType<Button>()
                .Single(b=>AutomationProperties.GetName(b).StartsWith("筛选"+name+"，",StringComparison.Ordinal));
            Button Choice(string name)=>Choices().Children.OfType<Button>().Single(b=>Equals(b.Content,name));
            void Click(Button button)
            {
                try{button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));}
                catch(NotSupportedException) { /* Navigation intentionally stops at the detached fixture. */ }
            }
            Rect Box(FrameworkElement e)=>e.TransformToAncestor(CinemaFilters).TransformBounds(new Rect(e.RenderSize));
            Layout();
            var bar=Bar();
            var first=bar.Children.OfType<Button>().ToArray();
            checks["libraryFiltersClosed"]=Choices().Visibility==Visibility.Collapsed && first.Length==8 &&
                new[]{"范围","分类","类型","地区","年份","画质","排序"}.All(name=>Row(name).IsEnabled) &&
                first.Single(b=>Equals(b.Content,"清除筛选")).IsEnabled==false;
            checks["libraryFiltersLayout"]=CinemaFilters.ActualWidth>0 && first.All(b=>b.ActualWidth>0 &&
                Box(b).Left>=-4 && Box(b).Right<=CinemaFilters.ActualWidth+1 &&
                first.All(other=>other==b || !Box(b).IntersectsWith(Box(other))));
            var snapshot=new RenderTargetBitmap(Math.Max(1,(int)Math.Ceiling(CinemaFilters.ActualWidth)),
                Math.Max(1,(int)Math.Ceiling(CinemaFilters.ActualHeight)),96,96,PixelFormats.Pbgra32);
            snapshot.Render(CinemaFilters);
            checks["libraryFiltersDetached"]=snapshot.PixelWidth>0 && Application.Current.Windows.Count==0 &&
                PresentationSource.FromVisual(this)==null;

            Click(Row("分类"));Layout();
            checks["libraryCategoryNoDuplicateGrades"]=Choices().Children.OfType<Button>()
                .All(b=>b.Content?.ToString() is not ("4K" or "2K" or "1080p" or "720p"));
            Click(Row("分类"));Layout();
            Click(Row("类型"));Layout();
            checks["libraryTypeExpanded"]=_filterPanel=="类型" && Choices().Visibility==Visibility.Visible &&
                Choices().Children.OfType<Button>().Any(b=>Equals(b.Content,"动画")) &&
                !Choices().Children.OfType<Button>().Any(b=>Equals(b.Content,"美国"));
            Click(Row("地区"));Layout();
            checks["libraryOnlyOneExpanded"]=_filterPanel=="地区" &&
                Choices().Children.OfType<Button>().Any(b=>Equals(b.Content,"美国")) &&
                !Choices().Children.OfType<Button>().Any(b=>Equals(b.Content,"动画"));
            Click(Choice("美国"));
            checks["libraryRegionClick"]=_area=="美国" && _pageNumber==1 && _filterPanel=="";
            CinemaPage();Layout();
            checks["librarySelectedLabel"]=AutomationProperties.GetName(Row("地区"))=="筛选地区，美国";
            _group="动画";
            Click(Row("地区"));Layout();Click(Choice("不限地区"));
            checks["librarySingleReset"]=_area=="不限地区" && _group=="动画" && _pageNumber==1;
            CinemaPage();Layout();
            Click(Row("画质"));Layout();
            checks["libraryQualityOptions"]=Choices().Children.OfType<Button>().Select(b=>b.Content?.ToString())
                .SequenceEqual(["不限画质","4K","2K","1080p","720p"]);
            _preference=null;Click(Choice("4K"));
            checks["libraryQualityClick"]=_preference==QualityMode.Uhd && _filterPanel=="";
            foreach(var (name,mode) in new[]{("2K",QualityMode.Qhd),("1080p",QualityMode.Hd),("720p",QualityMode.Economy)})
            {
                P.Quality=QualityMode.Hd;P.QualityPicked=false;_preference=null;
                CinemaPage();Layout();Click(Row("画质"));Layout();Click(Choice(name));
                checks["libraryQuality"+name]=_preference==mode && _filterPanel=="";
            }

            P.Quality=QualityMode.Hd;P.QualityPicked=false;
            _filter="4K";_group="喜剧";_area="美国";_era="近两年";_order="较新上映";_pageNumber=9;
            _onlinePages[9]=[];
            CinemaPage();Layout();
            checks["libraryShelfGrade"]=AutomationProperties.GetName(Row("画质"))=="筛选画质，4K" &&
                AutomationProperties.GetName(Row("分类"))=="筛选分类，全部";
            Click(Row("画质"));Layout();Click(Choice("不限画质"));
            checks["libraryShelfGradeClear"]=_filter=="全部" && _filterPanel=="" && !P.QualityLocked;

            _group="喜剧";_area="美国";_era="近两年";_order="较新上映";_pageNumber=9;
            _externalKind="近年长片";_externalSite="NASA";_externalSubs="英文字幕";
            CinemaPage();Layout();
            var clear=Bar().Children.OfType<Button>().Single(b=>Equals(b.Content,"清除筛选"));
            checks["libraryClearEnabled"]=clear.IsEnabled && LibraryFiltersActive;
            DescribeLibraryEmpty();
            checks["libraryEmptyReset"]=EmptyTitle.Text=="没有符合筛选条件的电影" &&
                Equals(EmptyAction.Content,"清除筛选") && EmptyAction.Visibility==Visibility.Visible;
            Click(clear);
            checks["libraryClearClick"]=_group=="全部类型" && _area=="不限地区" && _era=="不限年代" &&
                _order=="默认顺序" && _filter=="全部" && _externalKind=="全部片目" &&
                _externalSite=="全部外网站点" && _externalSubs=="不限字幕" && _pageNumber==1 &&
                _onlinePages.Count==0 && !LibraryFiltersActive;

            P.Quality=QualityMode.Uhd;P.QualityPicked=true;_preference=null;
            CinemaPage();Layout();
            checks["libraryLockedGradeLabel"]=AutomationProperties.GetName(Row("画质"))=="筛选画质，4K";
            Click(Bar().Children.OfType<Button>().Single(b=>Equals(b.Content,"清除筛选")));
            checks["libraryLockedClearRequestsDefault"]=_preference==QualityMode.Hd;
            P.QualityPicked=false;

            _channel="外网";_externalSite="全部外网站点";_externalSubs="不限字幕";
            CinemaPage();Layout();
            checks["libraryForeignRows"]=Row("站点").IsEnabled && Row("字幕").IsEnabled;
            _group="动画";_area="美国";_era="2020 年代";
            var film=new Film{Genres=["动画"],Region="美国",Year=2023};
            checks["libraryConditions"]=LibraryMatches(film) && !LibraryMatches(film with {Year=1990}) &&
                !LibraryMatches(film with {Region="日本"}) && !LibraryMatches(film with {Genres=["科幻"]});
        }
        finally
        {
            P.Quality=oldQuality;P.QualityPicked=oldPicked;_preference=oldPreference;
            _channel="典藏";_filter="全部";_group="全部类型";_area="不限地区";
            _era="不限年代";_order="默认顺序";_filterPanel="";_onlinePages.Clear();
            CinemaFilters.Children.Clear();CinemaFilters.Visibility=Visibility.Collapsed;
            ShowLibraryLayer(false,false);
            ListPage.Visibility=oldPage;HeroFrame.Visibility=oldHero;Shelves.Visibility=oldShelves;
        }
    }
}
