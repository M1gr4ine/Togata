using System.Windows.Controls.Primitives;
using System.Windows.Automation;

namespace Togata.App;

public partial class MainWindow
{
    private sealed record Skin(string Key,string Canvas,string Panel,string Raised,string Hair,string Accent,
        string Text,string Quiet,string Muted,string Action,string OnAction,string Hover,string Veil)
    {
        public string Title=>AppearanceCatalog.TitleOf(Key);
        public bool Light=>Key=="editorial-light";
    }
    private static readonly Skin[] Styles =
    [
        new(AppearanceCatalog.KeyAt(0),"#111110","#1D1D1B","#2B2B28","#373735","#FF795C","#F5F2EC","#B8B6AE","#898881","#F4F1E9","#1A1917","#26FFFFFF","#F0111110"),
        new(AppearanceCatalog.KeyAt(1),"#F8F6F0","#FFFEFA","#EEEAE1","#D7D2C7","#C34429","#22211F","#59564F","#706C64","#22211F","#FFFEFA","#1F332C24","#F3F8F6F0")
    ];
    private static readonly FontFamily EditorialFace=new(
        new Uri(System.IO.Path.Combine(App.ContentPath,"fonts")+System.IO.Path.DirectorySeparatorChar),
        "./#Smiley Sans, Noto Sans SC, Microsoft YaHei UI");
    private Skin _skin=Styles[0];
    internal string Look=>_skin.Key;
    private static SolidColorBrush Paint(string hex)
    {
        var b=new SolidColorBrush((Color)ColorConverter.ConvertFromString(hex));
        b.Freeze();return b;
    }
    private static Visibility Visible(bool show)=>show?Visibility.Visible:Visibility.Collapsed;
    private void UseLook(string key,bool redraw)
    {
        var requested=Styles.FirstOrDefault(s=>s.Key==key)??Styles[0];
        if (redraw && requested==_skin) { HideDrawer(); return; }
        _skin=requested;
        var theme=Browse.Resources;
        var t=_skin;
        foreach (var pair in new Dictionary<string,string>
        {
            ["Base"]=t.Canvas,["Panel"]=t.Panel,["Raised"]=t.Raised,["Line"]=t.Hair,["Accent"]=t.Accent,
            ["Bright"]=t.Text,["Subtle"]=t.Quiet,["Muted"]=t.Muted,["Action"]=t.Action,["ActionText"]=t.OnAction,
            ["Hover"]=t.Hover,["Veil"]=t.Veil
        }) theme[pair.Key]=Paint(pair.Value);
        theme["PageFont"]=theme["Ink"]=EditorialFace;
        theme["Sans"]=new FontFamily("Segoe UI, Microsoft YaHei UI, Microsoft YaHei");
        P.Appearance=Look;
        Background=SideRail.Background=(Brush)theme["Base"];
        SearchBox.Background=Paint(t.Light?"#EFFFFEFA":"#DA202221");
        SearchBox.BorderBrush=(Brush)theme[Search.IsKeyboardFocusWithin?"Accent":"Line"];
        StyleHero();
        if(!redraw) return;
        _desk.Save();
        HideDrawer();
        BuildNavigation();
        if(LibraryHeader)SelectLibraryTab(BtHeader);
        if(_page==Page.Options)BuildSettings();
        if(CinemaFilters.Visibility==Visibility.Visible && _ordinaryChannels.Length>0)
            BuildLibraryFilters(_ordinaryChannels);
        if(BtWorkspace.Content is BtBrowser browser)BuildBtFilters(browser);
    }

    private Button GlyphButton(string icon,string name,Action click,double size=20,string? tip=null,double side=40)
    {
        var button=ActionButton("",click,"Flat");
        button.Width=button.Height=side;
        button.ToolTip=tip??name;
        AutomationProperties.SetName(button,name);
        button.Content=new LineIcon(icon,size);
        return button;
    }

    private void HeaderItem(Panel panel,string icon,string name,Action click,string? tip=null)
    {
        var b=GlyphButton(icon,name,click,20,tip,42);
        if(icon=="appearance")b.ToolTip="电影刊物外观   Ctrl + 1 / 2";
        panel.Children.Add(b);
    }

    private Button ToolAction(string icon,string caption,Action click,string tooltip,bool label)
    {
        var button=GlyphButton(icon,caption,click,19,tooltip,40);
        if(label)
        {
            var row=new StackPanel{Orientation=Orientation.Horizontal,Margin=new Thickness(12,0,12,0)};
            row.Children.Add(new LineIcon(icon,17));
            var text=Label(caption);
            text.FontWeight=FontWeights.SemiBold;
            text.Margin=new Thickness(8,0,0,0);
            row.Children.Add(text);
            button.Content=row;
            button.Width=double.NaN;
        }
        return button;
    }

    private Button DrawButton(bool label)
    {
        var draw=ToolAction("shuffle","随机放映",ShowDraw,"从想看抽一部    Ctrl + R",label);
        draw.HorizontalAlignment=HorizontalAlignment.Center;
        draw.Margin=new Thickness(label?4:0,0,label?4:0,0);
        draw.SetResourceReference(BackgroundProperty,"Raised");
        AutomationProperties.SetHelpText(draw,"只从想看里抽一部，可以按剩余片长筛选");
        AutomationProperties.SetAcceleratorKey(draw,"Ctrl+R");
        return draw;
    }

    // Retain the buttons and their focus across page and palette changes.
    private readonly List<Action> _navUpdates=[];
    private void BuildNavigation()
    {
        UpdateSearchScope();
        if(_navUpdates.Count==0)BuildRailNavigation();
        if(!LibraryHeader && _page is Page.Options or Page.Results)RailTrack.Reset();
        foreach(var update in _navUpdates)update();
    }

    private void BuildRailNavigation()
    {
        foreach(var (page,caption,shape,click) in new (Page,string,string,Action)[]
        {
            (Page.Discover,"发现","discover",()=>Navigate(Page.Discover)),
            (Page.Library,"片库","library",()=>ChooseChannel(DefaultChannel)),
            (Page.Saved,"想看","saved",()=>Navigate(Page.Saved)),
            (Page.History,"历史","history",()=>Navigate(Page.History))
        })
        {
            var b=ActionButton("",click,"Flat");
            b.ToolTip=caption;
            AutomationProperties.SetName(b,caption);
            var glyph=new LineIcon(shape,22);
            b.Width=b.Height=46;
            b.Margin=new Thickness(0,0,0,10);
            var marker=new Border {Width=6,Height=6,HorizontalAlignment=HorizontalAlignment.Left};
            b.Content=new Grid {Width=46,Height=46,Children={glyph,marker}};
            _navUpdates.Add(()=>
            {
                bool selected=page==_page || page==Page.Library && LibraryHeader;
                AutomationProperties.SetItemStatus(b,selected?"已选中":"");
                glyph.Kind=selected && page==Page.Saved?"marked":shape;
                BrowseMotion.Ink(b,(SolidColorBrush)Browse.Resources[selected?"Bright":"Subtle"]);
                if(selected)RailTrack.Select(marker,(Brush)Browse.Resources["Accent"],new(3));
            });
            RailTabs.Children.Add(b);
        }
        RailTabs.Children.Add(DrawButton(false));
        HeaderItem(RailLower,"appearance","外观",ShowLooks);
        HeaderItem(RailLower,"open","打开影片",OpenPanel,"文件、链接或片单   Ctrl + O");
        HeaderItem(RailLower,"settings","片源与设置",()=>Navigate(Page.Options));
    }

    private void UpdateSearchScope()
    {
        var bt=BtHeader;
        SearchHint.Text=bt?"搜索 BT 片名、年份、IMDb 或链接":"搜索电影、导演或视频链接";
        ClearSearch.ToolTip="清空关键词";
        Search.ToolTip=bt?"输入预览 BT 片单，回车查找版本，Esc 清空":"输入预览片库，回车搜索片源，Esc 清空";
        AutomationProperties.SetName(ClearSearch,(string)ClearSearch.ToolTip);
        AutomationProperties.SetName(Search,bt?"搜索 BT 片库":LibraryHeader?"搜索普通片库":"搜索电影");
        SearchHint.Visibility=SearchShortcut.Visibility=Visible(string.IsNullOrWhiteSpace(Search.Text));
        ClearSearch.Visibility=Visible(!string.IsNullOrWhiteSpace(Search.Text));
    }

    // Scroll the text a little slower than the artwork while there is space
    // below it. Once that space runs out, let each whole row fade before it
    // reaches the toolbar. Never crop a glyph or move the cover itself.
    private readonly TranslateTransform _coverShift=new();
    private StackPanel? _coverCopy;
    private readonly List<FrameworkElement> _homeRows=[];

    private void SetCoverCopy(StackPanel? copy)
    {
        if(_coverCopy==copy)return;
        _coverCopy?.ClearValue(RenderTransformProperty);
        _coverCopy=copy;
        if(copy!=null)copy.RenderTransform=_coverShift;
    }

    // A carousel or grade change can move text without changing the viewer's
    // scroll offset or extent. Remeasure positions once, after the new layout.
    private void RefreshCoverAfterLayout()
    {
        if(_page!=Page.Discover || CanvasScroll.VerticalOffset<=0)return;
        Body.LayoutUpdated-=CoverLayoutReady;
        Body.LayoutUpdated+=CoverLayoutReady;
    }

    private void CoverLayoutReady(object? sender,EventArgs e)
    {
        Body.LayoutUpdated-=CoverLayoutReady;
        if(_page==Page.Discover)UpdateHomeScroll();
    }

    // Layout offsets exclude our own render translation, so reversing direction
    // or jumping straight to an offset produces exactly the same positions.
    private double HomeTop(FrameworkElement row)
    {
        double y=0;
        for(Visual? v=row;v!=null && v!=Body;v=VisualTreeHelper.GetParent(v) as Visual)
            y+=VisualTreeHelper.GetOffset(v).Y;
        return y;
    }

    private static void FadeHomeRow(FrameworkElement row,double clearance,double scroll)
    {
        if(row.Visibility==Visibility.Collapsed)return;
        double span=Math.Clamp(clearance-2,1,14);
        double amount=scroll<=0?1:Math.Clamp((clearance-scroll-2)/span,0,1);
        double opacity=amount*amount*(3-2*amount);
        if(row.Opacity!=opacity)row.Opacity=opacity;
        // Hidden keeps the layout slot and removes the invisible action from
        // both keyboard navigation and pointer hit testing.
        var state=opacity==0?Visibility.Hidden:Visibility.Visible;
        if(row.Visibility!=state)row.Visibility=state;
    }

    private void UpdateHomeScroll()
    {
        bool home=_page==Page.Discover;
        double scroll=home?CanvasScroll.VerticalOffset:0;
        double header=home?HeadHeight.Height.Value:0;
        if(_coverCopy is {} copy && VisualTreeHelper.GetParent(copy) is FrameworkElement frame)
        {
            double room=frame.ActualHeight-VisualTreeHelper.GetOffset(copy).Y-copy.ActualHeight-18;
            double shift=Math.Min(scroll*.5,Math.Max(0,room));
            if(_coverShift.Y!=shift)_coverShift.Y=shift;
            double top=HomeTop(copy)+shift-header;
            foreach(FrameworkElement row in copy.Children)
                FadeHomeRow(row,top+VisualTreeHelper.GetOffset(row).Y,scroll);
        }
        foreach(var row in _homeRows)FadeHomeRow(row,HomeTop(row)-header,scroll);
        // Only the card wall needs clipping behind a transparent masthead.
        ClipTop(Shelves,header>0?scroll+header-VisualTreeHelper.GetOffset(Shelves).Y:0);
    }

    private static void ClipTop(FrameworkElement layer,double top)
    {
        if(top<=0 || layer.ActualHeight<=0)
        {
            if(layer.Clip!=null)layer.Clip=null;
            return;
        }
        var region=top>=layer.ActualHeight?Rect.Empty:
            new Rect(0,top,layer.ActualWidth,layer.ActualHeight-top);
        if(layer.Clip is RectangleGeometry clip)
        {
            if(clip.Rect!=region)clip.Rect=region;
        }
        else layer.Clip=new RectangleGeometry(region);
    }

    private static LinearGradientBrush ShadeGradient(bool vertical,params (double At,string Hex)[] stops)
    {
        var brush=new LinearGradientBrush {StartPoint=new Point(0,0),EndPoint=vertical?new Point(0,1):new Point(1,0)};
        foreach (var (at,hex) in stops) brush.GradientStops.Add(new GradientStop(Paint(hex).Color,at));
        brush.Freeze();
        return brush;
    }

    private void StyleHero()
    {
        // Fade into the page colour at the left edge and below the still.
        // The masthead and pager also need contrast on bright or dark artwork.
        bool light=_skin.Light;
        HeroMat.Background=Paint(light?"#F8F6F0":"#121410");
        HeroSideFade.Background=light?
            ShadeGradient(false,(0,"#FEF8F6F0"),(.23,"#DDF8F6F0"),(.47,"#42F8F6F0"),(.77,"#00F8F6F0")):
            ShadeGradient(false,(0,"#FC111110"),(.24,"#A5101010"),(.57,"#2010100E"),(.92,"#000D0E10"));
        HeroFloorFade.Background=light?
            ShadeGradient(true,(0,"#F5F8F6F0"),(.24,"#00F8F6F0"),(.61,"#00F8F6F0"),(.82,"#BFF8F6F0"),(1,"#FFF8F6F0")):
            ShadeGradient(true,(0,"#BC111110"),(.28,"#00111110"),(.60,"#00111110"),(.81,"#74111110"),(1,"#FF111110"));
        HeroTitle.Foreground=Paint(light?_skin.Text:"#FFFFFB");
        HeroOriginal.Foreground=Paint(light?"#403B35":"#F1EDE7");
        HeroMeta.Foreground=Paint(light?"#36332D":"#EDEBE6");
        HeroDescription.Foreground=Paint(light?"#39362F":"#EAE8E4");
        HeroSave.Foreground=HeroInfo.Foreground=Paint(light?_skin.Text:"#F7F5F1");
        HeroNo.Foreground=HeroPrev.Foreground=HeroNext.Foreground=Paint(light?_skin.Text:"#FFFEFA");
    }

    private void ArrangeCover()
    {
        RefreshCoverAfterLayout();
        var w=Body.ActualWidth;
        var gutter=Gutter;
        // The viewport may still include the previous tab's filter bar.
        var height=Browse.ActualHeight>100?Browse.ActualHeight:Math.Max(590,ActualHeight);
        Hero.Height=Math.Round(Math.Clamp(Math.Min(w*.44,height*.63),368,680));
        HeroTitle.FontSize=Hero.Height<422?51:Math.Clamp(w/17.2,54,84);
        HeroText.Width=Math.Clamp(w*.376,359,496);
        HeroQuality.Margin=new Thickness(gutter,80,0,0);
        HeroText.Margin=new Thickness(gutter,Hero.Height<455?84:65,0,0);
        HeroDescription.Visibility=Visible(Hero.Height>=418);
        HeroDescription.MaxWidth=Math.Min(345,HeroText.Width-10);
        HeroButtons.Margin=new Thickness(0,Hero.Height<390?17:25,0,0);
        HeroControls.Margin=new Thickness(0,0,gutter,42);
    }
    private Button CoverIndexButton(int index)
    {
        var film=_focus[index];
        bool active=index==_heroIndex;
        var button=ActionButton("",()=>SelectCover(index,index.CompareTo(_heroIndex)),"Flat");
        AutomationProperties.SetName(button,film.Title);
        button.ToolTip=film.Title;
        button.Height=36;
        var dot=new Border{Width=active?34:13,Height=2,Opacity=active?1:.48};
        dot.SetResourceReference(Border.BackgroundProperty,"Bright");
        button.Width=dot.Width+6;
        button.Content=dot;
        return button;
    }
    private void ShowLooks()
    {
        AbortMatch();
        ShowDrawer("外观");
        // One screen of choices. Use only already decoded art, including when offline.
        var posters=_shelves.SelectMany(row=>row.Panel.Children.OfType<FilmTile>())
            .Concat(Movies.Children.OfType<FilmTile>()).Select(tile=>tile.Preview).OfType<ImageSource>()
            .Distinct().Take(5).ToArray();
        for(int i=0;i<Styles.Length;i++)
        {
            var choice=Styles[i];
            bool active=choice.Key==Look;
            var preview=new Canvas{Width=126,Height=72,Background=Paint(choice.Canvas),ClipToBounds=true};
            void RectAt(int x,int y,int w,int h,Brush brush,int r=0)
            {
                var box=new Border{Width=w,Height=h,Background=brush,CornerRadius=new CornerRadius(r)};
                Canvas.SetLeft(box,x);Canvas.SetTop(box,y);preview.Children.Add(box);
            }
            Brush Frame(int index)=>posters.Length>index?new ImageBrush(posters[index]){Stretch=Stretch.UniformToFill}
                :Paint(choice.Raised);
            var image=HeroImage.Source is {} art?new ImageBrush(art){Stretch=Stretch.UniformToFill}:Frame(0);
            const int x=14;
            for(int j=0;j<4;j++) RectAt(4,8+j*13,5,5,Paint(j==0?choice.Accent:choice.Quiet),3);
            RectAt(x,10,122-x,34,image);
            RectAt(x,10,122-x,34,ShadeGradient(false,(0,"#F0"+choice.Canvas[1..]),(1,"#00"+choice.Canvas[1..])));
            RectAt(x+5,21,30,4,Paint(choice.Text));
            RectAt(x+5,32,14,5,Paint(choice.Action),1);
            for(int j=0;j<5;j++) RectAt(x+j*22,48,19,20,Frame(j),1);
            RectAt(x,4,29,3,Paint(choice.Text),2);
            RectAt(76,4,41,3,Paint(choice.Quiet),2);
            RenderOptions.SetBitmapScalingMode(preview,BitmapScalingMode.HighQuality);
            var line=new DockPanel{Margin=new Thickness(9,7,12,7)};
            var surface=new Border{Background=Paint(choice.Canvas),Child=preview,BorderThickness=new Thickness(1),
                BorderBrush=Paint(active?_skin.Accent:_skin.Hair)};
            line.Children.Add(surface);
            if(active)
            {
                var check=new LineIcon("check",20){Foreground=Paint(_skin.Accent)};
                DockPanel.SetDock(check,Dock.Right);line.Children.Add(check);
            }
            var caption=new StackPanel{VerticalAlignment=VerticalAlignment.Center,Margin=new Thickness(18,0,0,0)};
            var name=Label(choice.Title);name.FontSize=17;name.FontWeight=FontWeights.SemiBold;
            var key=Label("Ctrl + "+(i+1),"Small");key.Margin=new Thickness(0,6,0,0);
            caption.Children.Add(name);caption.Children.Add(key);line.Children.Add(caption);
            var b=ActionButton("",()=>UseLook(choice.Key,true),"Flat");
            b.Content=line;
            if(active)b.Background=Paint(_skin.Raised);
            b.HorizontalContentAlignment=HorizontalAlignment.Stretch;
            b.Margin=new Thickness(0,1,0,1);
            AutomationProperties.SetName(b,choice.Title);
            AutomationProperties.SetHelpText(b,active?"当前外观":"按 "+key.Text+" 切换");
            DrawerBody.Children.Add(b);
        }
    }
}
