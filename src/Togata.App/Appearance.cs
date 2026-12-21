using System.Windows.Controls.Primitives;
using System.Windows.Automation;
using System.Windows.Shapes;

namespace Togata.App;

public partial class MainWindow
{
    private sealed record Skin(string Key,string Title,string Canvas,string Panel,string Raised,string Hair,string Accent,
        string Text,string Quiet,string Muted,string Action,string OnAction,string Hover,string Veil,string PageFont,double Radius,double Art);
    private static readonly Skin[] Styles =
    [
        new("editorial","电影刊物","#111110","#1D1D1B","#2B2B28","#373735","#FF795C","#F5F2EC","#B8B6AE","#898881","#F4F1E9","#1A1917","#26FFFFFF","#F0111110","./#Smiley Sans, Noto Sans SC, Microsoft YaHei UI",6,3),
        new("material","Material 3","#FFF8F5","#F9EDE7","#F4E2DA","#E4CCC1","#904832","#261C17","#685049","#806C63","#904832","#FFFFFF","#2483432A","#F6FFF8F5","Segoe UI Variable Display, Microsoft YaHei UI",23,20)
    ];
    // Ship the original OFL typeface with the app. Only large display text
    // uses it. Body text and captions keep the system UI fonts.
    private static readonly FontFamily EditorialFace=new(
        new Uri(System.IO.Path.Combine(App.ContentPath,"fonts")+System.IO.Path.DirectorySeparatorChar),Styles[0].PageFont);
    private static FontFamily DisplayFace(Skin skin)=>skin.Key=="editorial"?EditorialFace:new FontFamily(skin.PageFont);
    private Skin _skin=Styles[0];
    internal string Look=>_skin.Key;
    private bool Material=>Look=="material";
    private bool FullBleed=>!Material;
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
        theme["Ink"]=Material?FindResource("Ink"):EditorialFace;
        MatchTitle.FontWeight=Material?FontWeights.Bold:FontWeights.Normal;
        theme["Sans"]=new FontFamily("Segoe UI, Microsoft YaHei UI, Microsoft YaHei");
        theme["ControlRadius"]=new CornerRadius(t.Radius);
        theme["ArtRadius"]=new CornerRadius(t.Art);
        P.Appearance=Look;
        Spine.Width=new GridLength(Material?91:72);
        HeadHeight.Height=new GridLength(Material?84:70);
        SideRail.Background=Paint(Material?"#FBEEE7":t.Canvas);
        AvatarBack.Background=Paint(Material?"#FFE1D0":"#F3EEE5");
        Header.Margin=new Thickness(Material?24:22,0,14,0);
        SearchBox.CornerRadius=new CornerRadius(Material?25:0);
        SearchBox.Height=Material?51:44;
        SearchBox.Background=Material?Paint("#F4E6DE"):Brushes.Transparent;
        SearchBox.BorderThickness=Material?new(0):new(0,0,0,1);
        SearchBox.BorderBrush=Paint(t.Hair);
        SearchBox.HorizontalAlignment=Material?HorizontalAlignment.Left:HorizontalAlignment.Stretch;
        SearchHint.Text=Material?"搜索电影、导演或视频链接":"片名、导演或视频链接";
        Drawer.CornerRadius=new CornerRadius(Material?26:0);
        Drawer.Margin=Material?new Thickness(15):new Thickness(0);
        Drawer.Background=Paint(t.Panel);
        DrawerTitle.FontSize=Material?25:22;
        DrawerTitle.FontWeight=Material?FontWeights.Medium:FontWeights.Normal;
        ListTitle.FontWeight=Material?FontWeights.Medium:FontWeights.Normal;
        ListTitle.FontSize=Material?34:32;
        StyleHero();
        if(!redraw) return;
        _desk.Save();
        if(Searching)
        {
            // A theme change should never send the text in the search field to providers.
            HideDrawer();
            BuildNavigation();
            var visible=Movies.Children.OfType<FilmTile>().Select(t=>t.Movie).ToList();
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
                BuildBtFilters(browser);
                if(CinemaFilters.Visibility==Visibility.Visible)CinemaPage();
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
        if (icon=="appearance") b.ToolTip="外观   Ctrl + 1 / Ctrl + 2";
        if (icon=="search")
        {
            var content=new StackPanel{Orientation=Orientation.Horizontal,Margin=new Thickness(11,0,12,0)};
            content.Children.Add(new LineIcon(icon,19));
            var text=Label("搜索");text.Margin=new Thickness(8,0,0,0);content.Children.Add(text);
            b.Width=double.NaN;
            b.Content=content;
        }
        if (Material && icon=="open")
        {
            b.Width=b.Height=51;
            b.Background=Paint("#FFD9C8");
            b.Foreground=Paint("#592108");
            b.Margin=new Thickness(0,0,0,13);
        }
        panel.Children.Add(b);
    }

    private void BuildNavigation()
    {
        RailTabs.Children.Clear(); RailLower.Children.Clear();
        Utilities.Children.Clear();
        bool searching=_page==Page.Results;
        bool bt=ActiveBt!=null;
        SearchBox.Visibility=Visible(Material||searching||bt);
        SearchHint.Text=bt?"搜索 BT 片名、年份、IMDb 或链接":Material?"搜索电影、导演或视频链接":"片名、导演或视频链接";
        ClearSearch.ToolTip=bt?"清空关键词":"关闭搜索";
        AutomationProperties.SetName(ClearSearch,(string)ClearSearch.ToolTip);
        AutomationProperties.SetName(Search,bt?"搜索 BT 片库":"搜索电影");
        SearchShortcut.Visibility=Visible(Search.Text.Length==0);
        ClearSearch.Visibility=Visible(Search.Text.Length!=0);
        foreach(var (page,caption,shape,click) in new (Page,string,string,Action)[]
        {
            (Page.Discover,"发现","discover",()=>Navigate(Page.Discover)),
            (Page.Library,"片库",Material?"grid":"library",()=>ChooseChannel(DefaultChannel)),
            (Page.Saved,"想看","saved",()=>Navigate(Page.Saved)),
            (Page.History,"历史","history",()=>Navigate(Page.History))
        })
        {
            var selected=page==_page;
            var b=ActionButton("",click,"Flat");
            b.ToolTip=caption;
            AutomationProperties.SetName(b,caption);
            b.Foreground=Paint(selected?(Material?"#672E19":_skin.Text):_skin.Quiet);
            if (Material)
            {
                var col=new StackPanel();
                col.Children.Add(new Border{Width=57,Height=34,CornerRadius=new(18),Background=selected?Paint("#FFD6C1"):Brushes.Transparent,
                    Child=new LineIcon(selected&&page==Page.Saved?"marked":shape,22)});
                var text=Label(caption);
                text.FontSize=12; text.HorizontalAlignment=HorizontalAlignment.Center;
                text.FontWeight=selected?FontWeights.Bold:FontWeights.Medium;
                text.Margin=new Thickness(0,4,0,1); col.Children.Add(text);
                b.Content=col;b.Width=67;b.Height=68;b.Margin=new Thickness(0,0,0,7);
            }
            else
            {
                b.Width=b.Height=46;
                b.Margin=new Thickness(0,0,0,10);
                var icon=new Grid{Width=46,Height=46};
                icon.Children.Add(new LineIcon(selected&&page==Page.Saved?"marked":shape,22));
                if (selected) icon.Children.Add(new Ellipse{Width=5,Height=5,Fill=Paint(_skin.Accent),HorizontalAlignment=HorizontalAlignment.Left,Margin=new Thickness(0,0,0,0)});
                b.Content=icon;
            }
            RailTabs.Children.Add(b);
        }
        var quality=ActionButton("",ShowQuality,"Flat");
        quality.Height=40;
        quality.Margin=new Thickness(0,0,6,0);
        var qualityLine=new StackPanel{Orientation=Orientation.Horizontal,Margin=new Thickness(12,0,11,0)};
        var gradeLabel=Label(P.QualityLocked?"只看":"画质");
        gradeLabel.FontSize=12; gradeLabel.Opacity=0.8;gradeLabel.Margin=new Thickness(0,0,8,0);
        var tier=Label(P.Quality.Title());
        tier.FontSize=14; tier.FontWeight=FontWeights.SemiBold;
        qualityLine.Children.Add(gradeLabel);
        qualityLine.Children.Add(tier);
        qualityLine.Children.Add(new LineIcon("down",13){Margin=new Thickness(7,0,0,0)});
        quality.Content=qualityLine;
        if(Material)quality.Background=Paint("#F4E2DA");
        quality.ToolTip=P.QualityLocked?$"只看有 {P.Quality.Title()} 的电影，点此切换或取消筛选":P.Quality.Hint()+"   ·   更改播放画质";
        AutomationProperties.SetName(quality,(P.QualityLocked?"只看，":"播放画质，")+P.Quality.Title());
        if(!bt)Utilities.Children.Add(quality);
        if(!bt && !searching && !Material) HeaderItem(Utilities,"search","搜索",OpenSearch,"搜索电影   Ctrl + K");
        if(searching) HeaderItem(Utilities,"back","退出搜索",()=>Navigate(Page.Discover));
        HeaderItem(Utilities,"dice","帮我挑一部",ShowDraw,"按时间挑一部   Ctrl + R");
        HeaderItem(Utilities,"appearance","外观",ShowLooks);
        HeaderItem(RailLower,"open","打开影片",OpenPanel,"文件、链接或片单   Ctrl + O");
        HeaderItem(RailLower,"settings","片源与设置",()=>Navigate(Page.Options));
        UpdateHeader();
    }
    private void UpdateHeader()
    {
        bool overArt=_page==Page.Discover && FullBleed && CanvasScroll.VerticalOffset<10;
        Masthead.Background=overArt?Brushes.Transparent:Paint(_skin.Canvas);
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
        var w=Body.ActualWidth;
        var gutter=Gutter;
        var height=CanvasScroll.ViewportHeight>50?CanvasScroll.ViewportHeight:Math.Max(590,ActualHeight);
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
        SearchBox.Width=Material?Math.Clamp(w*.37,235,495):double.NaN;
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
        // Use poster bitmaps already visible in the window. Opening appearance
        // must not start a catalogue search or request images from a server.
        var posters=_shelves.Where(row=>!row.Wide).SelectMany(row=>row.Panel.Children.OfType<FilmTile>())
            .Concat(Movies.Children.OfType<FilmTile>()).Select(tile=>tile.Preview).OfType<ImageSource>()
            .Distinct().Take(6).ToArray();
        bool showRow=posters.Length>=4;
        for(int i=0;i<Styles.Length;i++)
        {
            var choice=Styles[i];
            bool active=choice.Key==Look, light=choice.Key=="material";
            var line=new Grid{Margin=new Thickness(0,12,0,13)};
            line.RowDefinitions.Add(new(){Height=GridLength.Auto});
            line.RowDefinitions.Add(new(){Height=GridLength.Auto});
            var preview=new Grid{Height=showRow?162:111,ClipToBounds=true};
            var surface=new Border{Child=preview,Background=Paint(choice.Canvas),BorderThickness=new Thickness(1),
                CornerRadius=new CornerRadius(light?15:4),BorderBrush=Paint(active?_skin.Accent:_skin.Hair)};
            line.Children.Add(surface);
            var still=new Border { Margin=light?new Thickness(33,15,12,showRow?60:9):new Thickness(22,0,0,showRow?57:6),
                CornerRadius=new CornerRadius(light?11:0),Background=HeroImage.Source is {} shot?
                    new ImageBrush(shot){Stretch=Stretch.UniformToFill}:Paint(light?"#92533C":"#3D3834") };
            preview.Children.Add(still);
            preview.Children.Add(new Border{Margin=still.Margin,CornerRadius=still.CornerRadius,
                Background=ShadeGradient(false,(0,"#F2181818"),(.65,"#12181818"),(1,"#00181818"))});
            var title=Label(HeroMovie.Title);
            title.FontFamily=DisplayFace(choice);title.FontWeight=light?FontWeights.Bold:FontWeights.Normal;
            title.Foreground=Brushes.White;title.FontSize=light?16:21;
            title.VerticalAlignment=VerticalAlignment.Top;title.Margin=new Thickness(light?47:35,42,0,0);
            preview.Children.Add(title);
            var action=new Border{Width=33,Height=11,Background=Paint(light?"#FFDBC7":"#F4F1E9"),
                CornerRadius=new CornerRadius(light?6:1),Margin=new Thickness(light?47:36,71,0,0),
                VerticalAlignment=VerticalAlignment.Top,HorizontalAlignment=HorizontalAlignment.Left,
                Child=new LineIcon("play",8){Foreground=Paint("#27221E")}};
            preview.Children.Add(action);
            var rail=new StackPanel{Width=light?25:22,HorizontalAlignment=HorizontalAlignment.Left,Margin=new Thickness(0,7,0,0)};
            foreach(string glyph in new[]{"discover","library","saved","history"})
                rail.Children.Add(new LineIcon(glyph,10){Foreground=Paint(choice.Text),Margin=new Thickness(0,2,0,10)});
            preview.Children.Add(rail);
            if (showRow)
            {
                var deck=new UniformGrid{Rows=1,Columns=posters.Length,Margin=new Thickness(light?32:29,112,9,6)};
                foreach (var poster in posters)
                    deck.Children.Add(new Border{CornerRadius=new CornerRadius(light?5:1),
                        Background=new ImageBrush(poster){Stretch=Stretch.UniformToFill,AlignmentY=AlignmentY.Top},
                        Margin=new Thickness(2,0,2,0)});
                RenderOptions.SetBitmapScalingMode(deck,BitmapScalingMode.HighQuality);
                preview.Children.Add(deck);
            }
            var caption=new DockPanel{Margin=new Thickness(0,10,1,0)};
            var shortcut=Label("Ctrl + "+(i+1),"Small");
            DockPanel.SetDock(shortcut,Dock.Right); caption.Children.Add(shortcut);
            if(active) caption.Children.Add(new LineIcon("check",17){Foreground=Paint(_skin.Accent),Margin=new Thickness(0,0,8,0)});
            var name=Label(choice.Title);name.FontSize=16; name.FontWeight=active?FontWeights.SemiBold:FontWeights.Normal;
            caption.Children.Add(name);
            Grid.SetRow(caption,1);line.Children.Add(caption);
            var b=ActionButton("",()=>UseLook(choice.Key,true),"Flat");
            b.Content=line;
            b.HorizontalContentAlignment=HorizontalAlignment.Stretch;
            b.Padding=new Thickness(10,0,10,0);b.Margin=new Thickness(-10,0,-10,4);
            AutomationProperties.SetName(b,choice.Title);
            AutomationProperties.SetHelpText(b,active?"当前外观":"按 "+shortcut.Text+" 切换");
            DrawerBody.Children.Add(b);
        }
    }
}
