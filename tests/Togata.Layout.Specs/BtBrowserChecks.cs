namespace Togata.App;

public partial class MainWindow
{
    // The production gallery and details share a finite viewport. Exercise the
    // real templates without starting a Window, player, indexer or network.
    private void RunBtBrowserChecks(Dictionary<string,bool> checks,string output,string look,Film[] classics)
    {
        var films=Enumerable.Range(0,32647).Select(i=>
        {
            if(i<classics.Length)
            {
                var f=classics[i];
                return new BtTitle(f.Title,f.OriginalTitle,f.Year,
                    [new(f.Title,f.OriginalTitle,f.Year,"","","2160p","YTS",DurationSeconds:(int)f.DurationSeconds,GradeMask:i%2==0?11:3)]);
            }
            var (name,original)=(i%5) switch
            {
                0=>("谜中谜","Charade"),
                1=>("小城之春","Spring in a Small Town"),
                2=>("大都会","Metropolis"),
                3=>("A very long original title with no translation","A very long original title with no translation"),
                _=>("公路电影 · 很长很长的片名也应该只占一行","A Film About Travel")
            };
            if(i==32646)name="唯一片名";
            int year=2025-i%32;
            return new BtTitle(name,original,year,
                [new(name,original,year,"","","2160p","YTS",DurationSeconds:7200,GradeMask:i%2==0?11:3,
                    UpgradeFrom:i%7==0?720:0)]);
        }).ToArray();
        int cancelled=0;
        BtTitle? picked=null;
        int loaded=0;
        var browser=new BtBrowser((filter,token)=>Task.FromResult(filter.Search(films,token)),
            Search,new(),BuildBtFilters,(title,_)=>picked=title,()=>cancelled++,(title,width)=>
            {
                loaded++;
                int index=Array.IndexOf(films,title);
                return index<classics.Length?_desk.Pictures.Get(classics[index].Poster,width):Task.FromResult<BitmapSource?>(null);
            });
        checks["btAbsentOnHome"]=LibraryModes.Visibility==Visibility.Collapsed && BtWorkspace.Visibility==Visibility.Collapsed;
        _page=Page.Library;
        Shade.Visibility=Visibility.Collapsed;
        Grid.SetRow(CanvasScroll,2);
        Grid.SetRowSpan(CanvasScroll,1);
        ShowLibraryLayer(true,true);
        BtWorkspace.Content=browser;
        BuildNavigation();
        void Layout(int width,int height)
        {
            var size=new Size(width,height);
            for(int pass=0;pass<3;pass++){Measure(size);Arrange(new Rect(size));UpdateLayout();ResizeFormaNavigation();}
        }
        void Save(string name)
        {
            var image=new RenderTargetBitmap((int)ActualWidth,(int)ActualHeight,96,96,PixelFormats.Pbgra32);
            image.Render(this);
            var png=new PngBitmapEncoder();
            png.Frames.Add(BitmapFrame.Create(image));
            using var file=File.Create(Path.Combine(output,look+"-bt-"+name+".png"));
            png.Save(file);
        }
        void Click(Button button)=>button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Layout(1318,848);
        browser.LoadVisiblePosters();
        Layout(1318,848);
        Save("wall");
        var gallery=browser.Gallery;
        IEnumerable<BtBrowseItem> Items()=>gallery.Items.Cast<BtBrowseItem[]>().SelectMany(group=>group);
        bool GalleryVisible() => Shown(gallery) && gallery.ActualWidth > 0 && gallery.ActualHeight > 0;
        checks["btPosterWallLoads"]=loaded is >3 and <32;
        checks["btPosterWallRecycles"]=gallery.ItemContainerGenerator.ContainerFromIndex(1000)==null;
        checks["btPosterWallTab"]=BtTab.ActualWidth>=85 && AutomationProperties.GetItemStatus(BtTab)=="已选中";
        var first=FindVisuals<Button>(gallery.ItemContainerGenerator.ContainerFromIndex(0)).First();
        checks["btPosterWallView"] = GalleryVisible() && first.DataContext is BtBrowseItem item &&
            ReferenceEquals(item.Film, films[0]) && AutomationProperties.GetName(first) == item.Description;
        Click(first);
        checks["btPosterClick"]=ReferenceEquals(picked,films[0]) && first.ActualWidth>=165 && first.ActualHeight>=270;
        ShowLibraryLayer(true,false);
        Layout(1318,848);
        checks["btSwitch"]=CanvasScroll.Visibility==Visibility.Visible && BtWorkspace.Visibility==Visibility.Collapsed &&
            AutomationProperties.GetItemStatus(OrdinaryTab)=="已选中";
        ShowLibraryLayer(true,true);
        Layout(1318,848);
        checks["btVirtual"]=GalleryVisible() && Items().Count()==films.Length &&
            gallery.ItemContainerGenerator.ContainerFromIndex(0)!=null &&
            gallery.ItemContainerGenerator.ContainerFromIndex(1000)==null && gallery.ActualHeight>300;
        WrapPanel Bar()=>(WrapPanel)BtFilters.Children[0];
        WrapPanel Choices()=>(WrapPanel)BtFilters.Children[1];
        Button Row(string name)=>Bar().Children.OfType<Button>().Single(b=>Equals(b.ToolTip,name));
        Button Choice(string name)=>Choices().Children.OfType<Button>().Single(b=>Equals(b.Content,name));
        Button Reset()=>Bar().Children.OfType<Button>().Single(b=>Equals(b.Content,"清除筛选"));
        checks["btSameFilterBar"]=Bar().Children.OfType<Button>().Take(6).Select(b=>b.ToolTip)
            .SequenceEqual(new[]{"范围","类型","地区","年份","画质","排序"}) && !Reset().IsEnabled;
        Click(Row("类型"));Layout(1318,848);
        checks["btGenreChoices"]=Choices().Visibility==Visibility.Visible && Choice("科幻")!=null;
        Click(Row("地区"));Layout(1318,848);
        checks["btOneExpanded"]=Choice("美国")!=null && !Choices().Children.OfType<Button>().Any(b=>Equals(b.Content,"科幻"));
        checks["btCloseFilter"]=browser.Back() && Choices().Visibility==Visibility.Collapsed;
        Click(Row("画质"));Click(Choice("4K"));
        Click(Row("年份"));Click(Choice("2020 年代"));
        Layout(1318,848);
        checks["btCombined"]=Items().Count()==films.Count(f=>f.Year>=2020 && f.Includes("2160p")) &&
            Items().All(i=>i.Grades=="4K" && i.TopGrade=="标称 4K") &&
            Choices().Visibility==Visibility.Collapsed && Reset().IsEnabled;
        Click(Reset());
        Layout(1318,848);
        checks["btCleared"]=!Reset().IsEnabled && GalleryVisible() && Items().Count()==films.Length;
        var selected=Items().ElementAt(150);
        var group=gallery.Items.Cast<BtBrowseItem[]>().First(g=>g.Any(item=>ReferenceEquals(item,selected)));
        gallery.ScrollIntoView(group);
        Layout(1318,848);
        Button? SelectedPoster()=>FindVisuals<Button>(gallery).FirstOrDefault(b=>ReferenceEquals(b.DataContext,selected));
        Rect Bounds(FrameworkElement item)=>item.TransformToAncestor(browser).TransformBounds(new Rect(item.RenderSize));
        bool InView()=>SelectedPoster() is {} button && Bounds(button).IntersectsWith(Bounds(gallery));
        Click(SelectedPoster()!);
        checks["btDeepPosterClick"]=InView() && ReferenceEquals(picked,films[150]);
        Layout(905,590);
        checks["btResizeAnchor"]=InView();
        var panel=browser.ShowVersions("谜中谜");
        panel.Children.Add(Paragraph("Charade  ·  "+picked?.Year+"  ·  120 分钟"));
        panel.Children.Add(Paragraph("站点标称画质和做种数仅供参考。俄站版本可能含俄语配音。"));
        panel.Children.Add(ActionButton("标称 4K   ·   4.2 GB",()=>{},"Secondary"));
        Layout(905,590);
        Save("split");
        checks["btCompact"]=GalleryVisible() && InView() && browser.Side.ActualWidth>=320 &&
            gallery.ActualWidth>=350 && gallery.ActualHeight>=170 && Bounds(gallery).Right<=Bounds(browser.Side).Left &&
            Reset().ActualWidth>55 && SearchBox.Visibility==Visibility.Visible;
        browser.ShowConfirmation().Children.Add(Paragraph("确认播放"));
        Layout(905,590);
        checks["btConfirmBack"]=browser.Back() && browser.Versions==panel && panel.Children.Count==3;
        checks["btCloseSide"]=browser.Back() && !browser.Back() && cancelled==2;
        Layout(905,590);
        checks["btWallPosition"]=InView() && gallery.ItemContainerGenerator.ContainerFromIndex(0)==null;
        ShowLibraryLayer(true,false);Layout(905,590);
        ShowLibraryLayer(true,true);Layout(905,590);
        checks["btReturnToPoster"]=GalleryVisible() && InView();
        browser.ShowVersions("谜中谜").Children.Add(Paragraph("Charade  ·  "+picked?.Year+"  ·  120 分钟"));
        Layout(905,590);
        browser.LoadVisiblePosters();
        Layout(905,590);
        Save("compact");
        browser.CloseSide();
        browser.SetFilters(new());
        Layout(905,590);
        browser.LoadVisiblePosters();
        Click(Row("类型"));
        Layout(905,590);
        Save("tags");
        checks["btWallCompact"]=gallery.ActualWidth>=350 && gallery.ActualHeight>=170 &&
            Choice("动画").ActualWidth>40 && GalleryVisible();
        browser.SetFilters(new("唯一片名"));
        Layout(905,590);
        browser.Submit(browser.Lookup,new RoutedEventArgs());
        checks["btSingleResult"]=GalleryVisible() && Items().Count()==1 && ReferenceEquals(picked,films[^1]);
        browser.SetFilters(new("无匹配结果示例"));
        Layout(905,590);
        checks["btEmpty"]=GalleryVisible() && !Items().Any() && browser.Empty.Text.Length>0;
        browser.Stop();
        BtWorkspace.Content=null;
    }
}
