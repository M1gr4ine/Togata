using System.Windows.Controls.Primitives;
using System.Windows.Automation;
using System.Windows.Shapes;

namespace Togata.App;

public partial class MainWindow
{
    private sealed record Skin(string Key,string Canvas,string Panel,string Raised,string Hair,string Accent,
        string Text,string Quiet,string Muted,string Action,string OnAction,string Hover,string Veil,string PageFont,double Radius,double Art)
    {
        public string Title=>AppearanceCatalog.TitleOf(Key);
    }
    private static readonly Skin[] Styles =
    [
        new("editorial","#111110","#1D1D1B","#2B2B28","#373735","#FF795C","#F5F2EC","#B8B6AE","#898881","#F4F1E9","#1A1917","#26FFFFFF","#F0111110","./#Smiley Sans, Noto Sans SC, Microsoft YaHei UI",6,3),
        new("material","#FFF8F5","#F9EDE7","#F4E2DA","#E4CCC1","#904832","#261C17","#685049","#806C63","#904832","#FFFFFF","#2483432A","#F6FFF8F5","Segoe UI Variable Display, Microsoft YaHei UI",23,20),
        new("dusk","#0B1014","#151D23","#222C34","#34404A","#FF865B","#FFF9F2","#C3CDD0","#95A4AB","#FFF9F2","#141A1C","#36FFFFFF","#F00B1014","Segoe UI Variable Display, Microsoft YaHei UI",23,15),
        new("poster","#F6F3EB","#FFFDF7","#EAE6DD","#C9C5BA","#B43714","#171915","#514F49","#67645D","#171915","#FFFDF7","#22171714","#F4F6F3EB","Segoe UI Variable Display, Microsoft YaHei UI",2,1),
        new("weekend","#F6F5ED","#FFFFFF","#E5EFDF","#DADDD2","#275842","#203029","#50665A","#647669","#275842","#FFFFFF","#1B254C38","#F5F6F5ED","Segoe UI Variable Display, Microsoft YaHei UI",22,18)
    ];
    // Ship the original OFL typeface with the app. Only large display text
    // uses it. Body text and captions keep the system UI fonts.
    private static readonly FontFamily EditorialFace=new(
        new Uri(System.IO.Path.Combine(App.ContentPath,"fonts")+System.IO.Path.DirectorySeparatorChar),Styles[0].PageFont);
    private static FontFamily DisplayFace(Skin skin)=>skin.Key=="editorial"?EditorialFace:new FontFamily(skin.PageFont);
    private Skin _skin=Styles[0];
    internal string Look=>_skin.Key;
    private bool Material=>Look=="material";
    private bool Forma=>Look is "dusk" or "poster" or "weekend";
    private bool FullBleed=>Look is "editorial" or "dusk";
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
        theme["PageFont"]=DisplayFace(t);
        theme["Ink"]=Forma?DisplayFace(t):Material?FindResource("Ink"):EditorialFace;
        MatchTitle.FontWeight=Material||Forma?FontWeights.Bold:FontWeights.Normal;
        theme["Sans"]=new FontFamily("Segoe UI, Microsoft YaHei UI, Microsoft YaHei");
        theme["ControlRadius"]=new CornerRadius(t.Radius);
        theme["ArtRadius"]=new CornerRadius(t.Art);
        P.Appearance=Look;
        Spine.Width=new GridLength(Material?91:72);
        HeadHeight.Height=new GridLength(Material?84:70);
        SideRail.Background=Paint(Material?"#FBEEE7":t.Canvas);
        AvatarBack.Background=Paint(Material?"#FFE1D0":"#F3EEE5");
        Header.Margin=new Thickness(Material?24:22,0,14,0);
        SearchBox.CornerRadius=new CornerRadius(Material?25:9);
        SearchBox.Height=Material?51:44;
        SearchBox.Background=Material?Paint("#F4E6DE"):Paint("#DA202221");
        SearchBox.BorderThickness=new Thickness(1);
        SearchBox.BorderBrush=Paint(t.Hair);
        SearchBox.HorizontalAlignment=HorizontalAlignment.Stretch;
        SearchHint.Text=Material?"搜索电影、导演或视频链接":"片名、导演或视频链接";
        Drawer.CornerRadius=new CornerRadius(Material?26:0);
        Drawer.Margin=Material?new Thickness(15):new Thickness(0);
        Drawer.Background=Paint(t.Panel);
        DrawerTitle.FontSize=Material?25:22;
        DrawerTitle.FontWeight=Forma?FontWeights.Bold:Material?FontWeights.Medium:FontWeights.Normal;
        ListTitle.FontWeight=Forma?FontWeights.Bold:Material?FontWeights.Medium:FontWeights.Normal;
        ListTitle.FontSize=Material?34:32;
        Header.ColumnDefinitions[2].Width=new GridLength(1,GridUnitType.Star);
        SearchBox.MaxWidth=760;
        Drawer.BorderThickness=new Thickness(1,0,0,0);
        ResetHeader();
        StyleHero();
        if(!redraw) return;
        _desk.Save();
        if(Searching && ActiveBt==null)
        {
            // A theme change should never send the text in the search field to providers.
            HideDrawer();
            BuildNavigation();
            var visible=ListedMovies.ToList();
            Movies.Children.Clear();
            RenderMovies(Filtered(visible).ToList(),_queryBusy);
            if(_query.Length>0) UpdateCount();
        }
        else
        {
            var offset=CanvasScroll.VerticalOffset;
            if(ActiveBt is {} browser)
            {
                HideDrawer();
                BuildNavigation();
                SelectMovieSurface(_page,true);
                SelectLibraryTab(true);
                BuildBtFilters(browser);
                if(!_ordinaryNeedsRefresh)
                {
                    if(CinemaFilters.Visibility==Visibility.Visible)CinemaPage();
                    else if(Searching) RenderResults();
                }
            }
            else Navigate(_page);
            CanvasScroll.ScrollToVerticalOffset(offset);
        }
        LayoutPage();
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
        if (icon=="appearance") b.ToolTip="外观   Ctrl + 1 – 5";
        if (Material && icon=="open")
        {
            b.Width=b.Height=51;
            b.Background=Paint("#FFD9C8");
            b.Foreground=Paint("#592108");
            b.Margin=new Thickness(0,0,0,13);
        }
        panel.Children.Add(b);
    }

    // Keep the same buttons (including their keyboard focus and hover state)
    // until the theme or the responsive navigation layout actually changes.
    private readonly List<Action> _navUpdates=[];
    private void BuildNavigation()
    {
        SearchBox.Visibility=Visibility.Visible;
        UpdateSearchScope();
        if(_navUpdates.Count==0 || Forma && _headerTier!=HeaderTier)
        {
            _navUpdates.Clear();
            TopNav.Children.Clear();
            RailTabs.Children.Clear();
            RailLower.Children.Clear();
            if(Forma)BuildFormaNavigation();
            else BuildRailNavigation();
        }
        TopTrack.Select(null,Brushes.Transparent,default);
        RailTrack.Select(null,Brushes.Transparent,default);
        foreach(var update in _navUpdates)update();
        UpdateHomeScroll();
    }

    private void BuildRailNavigation()
    {
        foreach(var (page,caption,shape,click) in new (Page,string,string,Action)[]
        {
            (Page.Discover,"发现","discover",()=>Navigate(Page.Discover)),
            (Page.Library,"片库",Material?"grid":"library",()=>ChooseChannel(DefaultChannel)),
            (Page.Saved,"想看","saved",()=>Navigate(Page.Saved)),
            (Page.History,"历史","history",()=>Navigate(Page.History))
        })
        {
            var b=ActionButton("",click,"Flat");
            b.ToolTip=caption;
            AutomationProperties.SetName(b,caption);
            var glyph=new LineIcon(shape,22);
            var marker=new Border();
            TextBlock? text=null;
            if(Material)
            {
                var col=new StackPanel();
                marker.Width=57;marker.Height=34;
                marker.Child=glyph;
                col.Children.Add(marker);
                text=Label(caption);
                text.FontSize=12; text.HorizontalAlignment=HorizontalAlignment.Center;
                text.Margin=new Thickness(0,4,0,1); col.Children.Add(text);
                b.Content=col;b.Width=67;b.Height=64;b.Margin=new Thickness(0,0,0,5);
            }
            else
            {
                b.Width=b.Height=46;
                b.Margin=new Thickness(0,0,0,10);
                var icon=new Grid{Width=46,Height=46};
                marker.Width=marker.Height=6;
                marker.HorizontalAlignment=HorizontalAlignment.Left;
                icon.Children.Add(glyph);
                icon.Children.Add(marker);
                b.Content=icon;
            }
            _navUpdates.Add(()=>
            {
                bool selected=page==_page || page==Page.Library && LibraryHeader;
                AutomationProperties.SetItemStatus(b,selected?"已选中":"");
                glyph.Kind=selected && page==Page.Saved?"marked":shape;
                BrowseMotion.Ink(b,Paint(selected?(Material?"#672E19":_skin.Text):_skin.Quiet));
                if(text!=null)text.FontWeight=selected?FontWeights.Bold:FontWeights.Medium;
                if(selected)RailTrack.Select(marker,Paint(Material?"#FFD6C1":_skin.Accent),new(Material?18:3));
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
        double header=home && FullBleed?HeadHeight.Height.Value:0;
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
        HeroFrame.CornerRadius=new CornerRadius(Material?32:0);
        HeroFrame.SizeChanged-=ClipCover;
        HeroFrame.SizeChanged+=ClipCover;
        HeroMat.Background=Paint(Material?"#462A22":"#121410");
        HeroFrame.Background=Paint(_skin.Canvas);
        HeroSideFade.Background=Material?
            ShadeGradient(false,(0,"#EA2F1712"),(.3,"#BA351E16"),(.66,"#10000000"),(1,"#10000000")):
            ShadeGradient(false,(0,"#FC111110"),(.24,"#A5101010"),(.57,"#2010100E"),(.92,"#000D0E10"));
        HeroFloorFade.Background=Material?
            ShadeGradient(true,(0,"#170E0C0A"),(.65,"#100E0C0A"),(1,"#680E0C0A")):
            ShadeGradient(true,(0,"#BC111110"),(.28,"#00111110"),(.60,"#00111110"),(.81,"#74111110"),(1,"#FF111110"));
        HeroTitle.FontFamily=DisplayFace(_skin);
        HeroTitle.FontWeight=Material?FontWeights.SemiBold:FontWeights.Normal;
        HeroTitle.Padding=Material?new Thickness(0):new Thickness(1,0,12,0);
        TextOptions.SetTextRenderingMode(HeroTitle,Material?TextRenderingMode.Auto:TextRenderingMode.Grayscale);
        TextOptions.SetTextFormattingMode(HeroTitle,Material?TextFormattingMode.Display:TextFormattingMode.Ideal);
        HeroTitle.Foreground=Paint("#FFFFFB");
        HeroOriginal.FontFamily=new FontFamily(Material?_skin.PageFont:"Bahnschrift SemiCondensed, Segoe UI Variable Display, Microsoft YaHei UI");
        HeroOriginal.FontStyle=FontStyles.Normal;
        HeroOriginal.FontWeight=Material?FontWeights.Medium:FontWeights.Normal;
        HeroOriginal.FontSize=Material?13:14;
        HeroOriginal.Foreground=Paint(Material?"#FFD5BD":"#F1EDE7");
        HeroMeta.Foreground=Paint("#EDEBE6");
        HeroDescription.Foreground=Paint("#EAE8E4");
        HeroDescription.FontFamily=new FontFamily("Segoe UI Variable Text, Microsoft YaHei UI");
        HeroDescription.FontSize=14;
        HeroSave.Foreground=HeroInfo.Foreground=Paint("#F7F5F1");
        HeroSaveLabel.Visibility=HeroInfoLabel.Visibility=Visible(Material);
        HeroGo.Foreground=Paint(Material?"#401C0C":"#161615");
        GoButtonBack.Background=Paint(Material?"#FFDBC7":"#F5F2EC");
        GoButtonBack.CornerRadius=new CornerRadius(Material?26:5);
        HeroSave.Background=Material?Paint("#30FFFFFF"):Brushes.Transparent;
        HeroSave.Margin=Material?new Thickness(0,0,8,0):new Thickness(0);
        HeroSaveIcon.Width=HeroSaveIcon.Height=Material?18:21;
        HeroNo.Visibility=Visible(!Material);
        HeroNo.Foreground=Paint("#F3F0EA");
        HeroPrev.Foreground=HeroNext.Foreground=Brushes.White;
        if (Hero.ActualWidth>0) ClipCover(null,null);
    }
    private void ClipCover(object? sender,SizeChangedEventArgs? e)
    {
        Hero.Clip=Material?new RectangleGeometry(new Rect(new Point(),Hero.RenderSize),30,30):null;
    }
    private void ArrangeCover()
    {
        ResizeFormaNavigation();
        RefreshCoverAfterLayout();
        var w=Body.ActualWidth;
        var gutter=Gutter;
        // During navigation the viewer can still report the previous page's
        // viewport (including its filter bar). Use the destination geometry.
        var height=_page==Page.Discover && Browse.ActualHeight>100
            ?Browse.ActualHeight-(FullBleed?0:HeadHeight.Height.Value)
            :CanvasScroll.ViewportHeight>50?CanvasScroll.ViewportHeight:Math.Max(590,ActualHeight);
        if(Forma)
        {
            if(_page==Page.Discover)
            {
                var side=Look=="dusk"?0:gutter;
                FormaHome.Margin=new Thickness(side,0,side,0);
                if(Look=="weekend")ResizeWeekendHome(Math.Max(1,w-side*2),height);
                else ResizeFeatureHome(Math.Max(1,w-side*2),height);
            }
            return;
        }
        HeroFrame.Margin=Material?new Thickness(gutter,5,gutter,11):new Thickness(0);
        Hero.Height=Math.Round(Math.Clamp(Math.Min(w*(FullBleed ? .44:.388),height*(FullBleed ? .63:.61)),FullBleed?368:342,680));
        HeroTitle.FontSize=Material?(Hero.Height<422?44:Math.Clamp(w/20,48,72)):(Hero.Height<422?51:Math.Clamp(w/17.2,54,84));
        HeroText.Width=Math.Clamp(w*.376,359,496);
        HeroQuality.Margin=new Thickness(Material?33:gutter,Material?22:80,0,0);
        HeroText.Margin=new Thickness(Material?40:gutter,Material?12:Hero.Height<455?84:65,0,0);
        HeroDescription.Visibility=Visible(Hero.Height>=(Material?390:418));
        HeroDescription.MaxWidth=Math.Min(345,HeroText.Width-10);
        HeroButtons.Margin=new Thickness(0,Hero.Height<390?17:25,0,0);
        HeroControls.Margin=new Thickness(0,0,Material?17:gutter,Material?17:42);
        SearchBox.Width=double.NaN;
        ClipCover(null,null);
    }
    private Button CoverIndexButton(int index)
    {
        var film=_focus[index];
        bool active=index==_heroIndex;
        var button=ActionButton("",()=>{_heroIndex=index;UpdateHero();},"Flat");
        AutomationProperties.SetName(button,film.Title);
        button.ToolTip=film.Title;
        button.Height=36;
        var dot=new Border{Width=active?(Material?24:34):(Material?7:13),
            Height=Material?7:2,CornerRadius=new CornerRadius(Material?7:0),
            Background=Paint(active?(Material?"#FFE0C8":"#FFFFFFFF"):"#79FFFFFF")};
        button.Width=dot.Width+(Material?10:6);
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
            bool side=choice.Key is "editorial" or "material" or "weekend";
            int x=side?14:4;
            if(side) for(int j=0;j<4;j++) RectAt(4,8+j*13,5,5,Paint(j==0?choice.Accent:choice.Quiet),3);
            if(choice.Key=="weekend")
            {
                RectAt(x,12,54,30,image,5);RectAt(71,12,23,30,Paint("#FFDE7A"),5);
                RectAt(97,12,25,30,Paint("#E3DCF7"),5);
                RectAt(x,45,64,23,Frame(1),5);RectAt(81,45,41,23,Paint("#CCE7D0"),5);
            }
            else
            {
                bool film=choice.Key=="poster",dusk=choice.Key=="dusk";
                int radius=choice.Key=="material"?6:dusk?3:0;
                RectAt(x,10,122-x,34,image,radius);
                if(film) RectAt(x,10,46,34,Paint("#FF5021"));
                else RectAt(x,10,122-x,34,ShadeGradient(false,(0,"#E70A0F13"),(1,"#00000000")),radius);
                RectAt(x+5,21,30,4,Paint(film?"#171715":"#FFFFFF"));
                RectAt(x+5,32,14,5,Paint(choice.Action),radius);
                for(int j=0;j<5;j++) RectAt(x+j*(side?22:24),48,side?19:21,20,Frame(j),radius/2);
            }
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
