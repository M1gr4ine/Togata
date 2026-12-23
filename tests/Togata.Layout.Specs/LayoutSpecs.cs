using System.Text.Json;
using System.Globalization;

namespace Togata.App;

internal static class LayoutSpecs
{
    [STAThread]
    public static int Main(string[] args)
    {
        string? output = null;
        try
        {
            // Use a new directory beside this isolated build. No configuration,
            // player, OS window, Dispatcher loop or screen capture is involved.
            if (args is not ["--output-name", var name] || name.Length is < 1 or > 60 ||
                name.Any(c => !char.IsAsciiLetterOrDigit(c) && c != '-')) return 2;
            var path = Path.Combine(AppContext.BaseDirectory, name);
            if (Directory.Exists(path) || File.Exists(path)) return 3;
            Directory.CreateDirectory(path);
            output = path;
            CultureInfo.CurrentCulture = CultureInfo.CurrentUICulture = CultureInfo.GetCultureInfo("zh-CN");
            var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            app.Resources = (ResourceDictionary)Application.LoadComponent(
                new Uri("/Togata.Layout.Specs;component/Styles.xaml", UriKind.Relative));
            bool pass = true;
            foreach (var look in new[] { "editorial", "editorial-light" })
            {
                var home = new MainWindow();
                pass &= home.WriteLayout(look, output);
                if (app.Windows.Count != 0 || PresentationSource.FromVisual(home) != null)
                    throw new InvalidOperationException("Visual is attached to a presentation source");
                pass &= new MainWindow().WriteLibraryHeaderChecks(look, output);
                pass &= new MainWindow().CheckPageChanges(look, output);
                pass &= new MainWindow().CheckUpdateSection(look, output);
            }
            return pass ? 0 : 1;
        }
        catch (Exception e)
        {
            if (output != null)
            {
                try { File.WriteAllText(Path.Combine(output, "error.txt"), e.ToString()); }
                catch (IOException) { }
            }
            return 4;
        }
    }
}

public partial class MainWindow
{
    private static IEnumerable<GlyphRun> Runs(Drawing? drawing)
    {
        if (drawing is GlyphRunDrawing { GlyphRun: { } glyph }) yield return glyph;
        if (drawing is DrawingGroup group)
            foreach (var child in group.Children)
                foreach (var run in Runs(child)) yield return run;
    }

    private static IEnumerable<GlyphRun> TextRuns(Visual element)
    {
        foreach (var run in Runs(VisualTreeHelper.GetDrawing(element))) yield return run;
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(element); i++)
            if (VisualTreeHelper.GetChild(element,i) is Visual child)
                foreach (var run in TextRuns(child)) yield return run;
    }

    internal bool WriteLayout(string look, string output)
    {
        const int width = 1318, height = 848;
        var size = new Size(width, height);
        void Layout()
        {
            Measure(size);
            Arrange(new Rect(size));
            UpdateLayout();
        }
        Rect Bounds(FrameworkElement element) =>
            element.TransformToAncestor(this).TransformBounds(new Rect(element.RenderSize));

        InitializeComponent();
        UseLook(look, false);
        Grid.SetRow(CanvasScroll, 0);
        Grid.SetRowSpan(CanvasScroll, 3);
        RefreshPicks();
        BuildNavigation();
        UpdateHero();
        Layout();
        BuildShelves();
        // Account for the scrollbar and the adjusted viewport on the second pass.
        for (int pass = 0; pass < 3; pass++)
        {
            Layout();
            ArrangeCover();
            Shelves.Margin = new Thickness(Gutter, 0, Gutter, 0);
            foreach (var (panel, wide, films) in _shelves) FillShelf(panel, wide, films);
        }
        foreach (var (panel, _, _) in _shelves)
            foreach (var tile in panel.Children.OfType<FilmTile>()) tile.BindOfflinePicture();
        Layout();
        const int exportHeight=826;
        var bitmap = new RenderTargetBitmap(width, exportHeight, 96, 96, PixelFormats.Pbgra32);
        bitmap.Render(this);
        var png = new PngBitmapEncoder();
        png.Frames.Add(BitmapFrame.Create(bitmap));
        using (var file = File.Open(Path.Combine(output, look + ".png"), FileMode.CreateNew, FileAccess.Write))
            png.Save(file);

        var runs = TextRuns(HeroTitle).ToArray();
        var fonts = runs.Select(r => new
        {
            file = Path.GetFileName(r.GlyphTypeface.FontUri.LocalPath),
            family = r.GlyphTypeface.FamilyNames.Values.Distinct().ToArray(),
            glyphs = r.GlyphIndices.Count,
            advance = r.AdvanceWidths.Sum()
        }).ToArray();
        double titleWidth = fonts.Sum(f => f.advance);
        var first = _shelves.First().Panel.Children.OfType<FilmTile>().Select(t =>
        {
            var r = Bounds(t.Still);
            return new
            {
                t.Movie.Id, t.Movie.Title, t.Movie.Credit, r.X, r.Y, r.Width, r.Height,
                loaded = t.Preview is BitmapSource { PixelWidth: > 0, PixelHeight: > 0 },
                inside = r.Width > 0 && r.Height > 0 && new Rect(0,0,width,exportHeight).Contains(r)
            };
        }).ToArray();
        var checks = new Dictionary<string,bool>
        {
            ["noHeaderQuality"] = P.Quality==QualityMode.Hd && !FindVisuals<Button>(Masthead).Any(b=>Shown(b) &&
                (AutomationProperties.GetName(b).StartsWith("播放画质",StringComparison.Ordinal) ||
                 AutomationProperties.GetName(b).StartsWith("只看，",StringComparison.Ordinal))),
            ["offline"] = !HasFeatures && !P.Online && !P.Warmup && P.History.Count == 0,
            ["noWindow"] = Application.Current.Windows.Count == 0 && PresentationSource.FromVisual(this) == null,
            ["theme"] = Look == look && SearchBox.Visibility == Visibility.Visible,
            ["logo"] = AvatarBack.Child is Image { Source: BitmapSource { PixelWidth: > 0 } },
            ["hero"] = HeroMovie.Id == "archive:charade_202604" && HeroTitle.Text == "谜中谜" && HeroQuality.Text == "4K / 480p" &&
                HeroImage.Source is BitmapSource { PixelWidth: > 0 } && HeroDots.Children.Count == 5,
            ["title"] = titleWidth > 0 && titleWidth <= HeroTitle.ActualWidth + 1 &&
                new Rect(size).Contains(Bounds(HeroTitle)) && runs.All(r => !r.GlyphIndices.Contains((ushort)0)),
            ["font"] = fonts.Length > 0 && fonts.Any(f => f.family.Any(n =>
                n.Contains("Smiley Sans", StringComparison.OrdinalIgnoreCase) || n.Contains("得意黑")) ||
                f.file.Equals("SmileySans-Oblique.ttf", StringComparison.OrdinalIgnoreCase)),
            ["firstRow"] = first.Length == 4 && first.All(f => f.loaded && f.inside) &&
                first.Zip(first.Skip(1)).All(pair => pair.First.X + pair.First.Width <= pair.Second.X + 1 &&
                    Math.Abs(pair.First.Y - pair.Second.Y) <= 1),
            ["allLocal"] = _shelves.All(s => s.Panel.Children.OfType<FilmTile>().All(t => t.Preview != null))
        };
        var bar=FindVisuals<System.Windows.Controls.Primitives.ScrollBar>(CanvasScroll).Single();
        checks["overlayScroll"]=Math.Abs(Body.ActualWidth-CanvasScroll.ActualWidth)<.5 &&
            Math.Abs(Bounds(Hero).Right-width)<.5 && Bounds(Hero).Contains(Bounds(bar).TopLeft) &&
            Bounds(bar).Right<=width && bar.Maximum>0 && bar.ViewportSize==CanvasScroll.ViewportHeight;
        checks["inkContrast"]=HeroTitle.Foreground is SolidColorBrush titleBrush &&
            (titleBrush.Color.R<100)==(look=="editorial-light") && HeroGo.Foreground is SolidColorBrush playBrush &&
            (playBrush.Color.R>200)==(look=="editorial-light");
        ShowLooks();
        Layout();
        var looks=DrawerBody.Children.OfType<Button>().Select(AutomationProperties.GetName).ToArray();
        checks["onlyEditorial"]=looks.SequenceEqual(new[]{"电影刊物 · 深色","电影刊物 · 浅色"}) &&
            AppearanceCatalog.KeyAt(0)=="editorial" && AppearanceCatalog.KeyAt(1)=="editorial-light";
        Shade.Visibility=Visibility.Collapsed;
        DrawerBody.Children.Clear();
        RunLibraryFilterChecks(checks);
        // URL-free fixture. Carry a single card across shelves, just like a
        // reused library tile, with all four resolutions available on it.
        var film=HeroMovie with { Sources=[
            new(){Width=3840,Height=1608,Measured=true},
            new(){Width=2560,Height=1440,Measured=true},
            new(){Width=1920,Height=1080,Measured=true},
            new(){Width=1280,Height=720,Measured=true}] };
        film=MovieDesk.WithKeys(film);
        var classics=_desk.Films.ToArray();
        var tiers=JsonSerializer.Deserialize<Film[]>(File.ReadAllBytes(Path.Combine(App.ContentPath,"tiers.json")),
            JsonSerializerOptions.Web) ?? [];
        if(tiers.Any(f=>!f.Id.StartsWith("fixture-") || f.Sources.Any(s=>s.Url.Length!=0)))
            throw new InvalidDataException("Unexpected anonymous tier data");
        tiers=tiers.Select(MovieDesk.WithKeys).ToArray();
        _desk.Films.Clear();
        _desk.Films.AddRange(tiers);
        ShowQuality();
        Layout();
        var rows=DrawerBody.Children.OfType<Button>().ToList();
        var buttons=DrawerBody.Children.OfType<System.Windows.Controls.Primitives.UniformGrid>()
            .Single(g=>g.Children.Count==4).Children.OfType<Button>().ToList();
        var btActions=DrawerBody.Children.OfType<System.Windows.Controls.Primitives.UniformGrid>()
            .Single(g=>g.Children.Count==2).Children.OfType<Button>().ToArray();
        var actions=rows.Concat(buttons).Concat(btActions).ToList();
        var area=Bounds(DrawerScroll);
        checks["pickerCounts"]=buttons.Select(b=>b.Content as string).SequenceEqual(
            QualityPolicy.Choices.Where(q=>q!=QualityMode.Highest).Select(q=>
            {
                int n=tiers.Where(f=>f.DurationSeconds is <=0 or >=900 && f.Sources.Any(s=>s.Width>0 && s.Height>0 &&
                    s.Rank==q.Target() && Catalog.SameCut(f.DurationSeconds,s.DurationSeconds))).DistinctBy(f=>f.Id).Count();
                return $"{q.Title()}   ·   {n} 部";
            }));
        var bt=btActions.Single(b=>AutomationProperties.GetName(b).StartsWith("浏览 BT 大片"));
        var checkBt=btActions.Single(b=>AutomationProperties.GetName(b)=="批量核验 BT 片源");
        Press(checkBt);
        checks["btCheckAction"]=_btChecks==1 && _btVisits==0 && _preference==null;
        Press(bt);
        checks["btPicker"]=_btVisits==1 && bt.Content.ToString()!.Contains("待测") && AutomationProperties.GetName(bt).Contains("站点标称") && _preference==null;
        var nominal=DrawerBody.Children.OfType<WrapPanel>().SelectMany(p=>p.Children.OfType<Button>()).ToArray();
        checks["btGrades"]=nominal.Length==4;
        foreach(var grade in BtListing.Tiers)
        {
            var button=nominal.Single(b=>AutomationProperties.GetName(b).Contains($"标称 {BtListing.Label(grade)}，1 部"));
            Press(button);
            checks["bt"+grade]=button.IsEnabled && Bounds(button).Right<=Bounds(Drawer).Right &&
                _btPicked==grade && _preference==null;
        }
        checks["pickerButtons"]=rows.Count==5 && btActions.Length==2 && buttons.Count==4 && actions.All(b=>
            b.ActualHeight>=40 && b.ActualWidth>=100 && area.Contains(Bounds(b)) &&
            actions.All(other=>other==b || !Bounds(b).IntersectsWith(Bounds(other))));
        var card=new FilmTile(this,_desk,film,true);
        foreach(var mode in QualityPolicy.Choices)
        {
            _preference=null;
            rows[QualityPolicy.Choices.ToList().IndexOf(mode)].RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            checks["select"+mode]=_preference==mode;
            if(mode==QualityMode.Highest) continue;
            _collection=null;
            _preference=null;
            var button=buttons.Single(b=>AutomationProperties.GetName(b).StartsWith("浏览 "+mode.Title()+" "));
            button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            card.ShelfGrade=QualityPolicy.ShelfGrade(_collection??"");
            card.Refresh(film);
            _chosen=null; _detailsGrade=null;
            card.SelectPoster();
            card.SelectInfo();
            checks["play"+mode]=button.IsEnabled && _collection==mode.Title() && _preference==null &&
                card.Badge=="4K / 2K / 1080p / 720p" && card.Marked==mode.Target() && _chosen?.Rank==mode.Target() && _detailsGrade==mode &&
                P.Quality==QualityMode.Hd && !P.QualityPicked;
        }
        card.ShelfGrade=null;
        card.Refresh(film);
        card.SelectPoster();
        card.SelectInfo();
        checks["clearShelf"]=card.Badge=="4K / 2K / 1080p / 720p" && card.Marked==0 && _chosen==null && _detailsGrade==null;
        var picker=new RenderTargetBitmap(width,exportHeight,96,96,PixelFormats.Pbgra32);
        picker.Render(this);
        var pickerPng=new PngBitmapEncoder();
        pickerPng.Frames.Add(BitmapFrame.Create(picker));
        using(var file=File.Open(Path.Combine(output,look+"-picker.png"),FileMode.CreateNew,FileAccess.Write))
            pickerPng.Save(file);
        var pickerButtons=actions.Select(b=>new { name=AutomationProperties.GetName(b), bounds=Bounds(b).ToString() }).ToArray();
        checks["shortFilter"]=tiers.Any(f=>f.DurationSeconds is >0 and <900) &&
            _desk.PublicFilms.All(f=>f.DurationSeconds is <=0 or >=900) &&
            BrowseMovies.Count()==tiers.Count(f=>f.DurationSeconds is <=0 or >=900);
        var example=new Film {Id="fixture-probe",Title="离线样片",Year=2023,DurationSeconds=5000,
            Origin=Origin.Community,Sources=[new(){Url="fixture-only",Width=3840,Height=1608,DurationSeconds=5000,
                Measured=true,Verified=true}]};
        int before=GradeMovies(QualityMode.Uhd).Count;
        _desk.Samples.Add(example,example.Sources);
        _desk.Samples.Add(example,example.Sources);
        _scanNote="已检查 2 个样本，核实 1 部";
        UpdateGradeCounts();Layout();
        var sample=_desk.Samples.Cards.Single();
        var indexed=new FilmTile(this,_desk,sample,true,QualityMode.Uhd);
        indexed.SelectPoster();
        checks["sampleCount"]=sample.Indexed && sample.Sources.Length==0 && _chosen==null &&
            _once==QualityMode.Uhd && indexed.Badge=="4K" && indexed.Marked==2160 &&
            _gradeStatus?.Text==_scanNote && _gradeStatus.Visibility==Visibility.Visible &&
            GradeMovies(QualityMode.Uhd).Count==before+1 &&
            buttons.Any(b=>AutomationProperties.GetName(b)==$"浏览 4K 片单，{before+1} 部");
        _desk.Samples.Reset([],[],[]);_scanNote="";UpdateGradeCounts();
        checks["sampleCleared"]=_gradeStatus?.Visibility==Visibility.Collapsed &&
            buttons.Any(b=>AutomationProperties.GetName(b)==$"浏览 4K 片单，{before} 部");
        ChooseSources();
        Layout();
        var choices=DrawerBody.Children.OfType<Button>().Where(b=>b.Content is DockPanel).ToArray();
        var links=DrawerBody.Children.OfType<Button>().Where(b=>b.Content is string).ToArray();
        var presets=DrawerBody.Children.OfType<StackPanel>().Single().Children.OfType<Button>().ToArray();
        Button Preset(string text)=>presets.Single(b=>Equals(b.Content,text));
        var apply=((StackPanel)DrawerActions.Content).Children.OfType<Button>().Single();
        static void Press(Button button)=>button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        var recommended=_desk.DefaultRules.Where(r=>r.Recommended && (!r.DirectoryOnly||_desk.Count(r)>0)).ToArray();
        var foreign=_desk.ForeignRules.ToArray();
        checks["firstPick"]=choices.Length==_desk.AllRules.Count()+1 && P.SelectedSites==null &&
            recommended.Length==6 && choices.Where(b=>AutomationProperties.GetName(b).EndsWith("已选"))
                .Select(AutomationProperties.GetName).SequenceEqual(recommended.Select(r=>r.Name+"，已选"));
        checks["foreign"]=foreign.SequenceEqual(new[]{Catalog.Recent,Catalog.Documentaries,Catalog.World,Catalog.Nasa}) &&
            foreign.All(r=>choices.Any(b=>AutomationProperties.GetName(b)==r.Name+"，未选" &&
            b.ToolTip?.ToString()?.Contains($"{_desk.Count(r)} 部")==true)) &&
            presets.Length==4 && presets.All(b=>Bounds(b).Right<=Bounds(Drawer).Right) &&
            DrawerBody.Children.OfType<TextBlock>().Any(t=>t.Text=="外网");
        checks["fixedAction"]=apply.ActualHeight>=44 && Bounds(apply).Bottom<=height && Bounds(apply).Top>=Bounds(DrawerScroll).Bottom &&
            choices.All(b=>b.ActualHeight>=48 && b.ActualWidth>=260 && Bounds(b).Right<=Bounds(Drawer).Right);
        void SaveStations(string suffix)
        {
            var preview=new RenderTargetBitmap(width,exportHeight,96,96,PixelFormats.Pbgra32);
            preview.Render(this);
            var encoder=new PngBitmapEncoder();
            encoder.Frames.Add(BitmapFrame.Create(preview));
            using var file=File.Open(Path.Combine(output,look+suffix+".png"),FileMode.CreateNew,FileAccess.Write);
            encoder.Save(file);
        }
        var actionBox=Bounds(apply);
        SaveStations("-sites");
        DrawerScroll.ScrollToBottom();Layout();Layout();
        checks["siteScroll"]=DrawerScroll.VerticalOffset>0 && Bounds(choices[^1]).Bottom<=Bounds(DrawerScroll).Bottom+1 &&
            Bounds(choices[^1]).Top>=Bounds(DrawerScroll).Top && Bounds(apply)==actionBox;
        foreach(var link in links) Press(link);
        checks["externalLinks"]=links.Length==2 && _linkPresses==2 && P.SelectedSites==null &&
            links.All(b=>Bounds(DrawerScroll).Contains(Bounds(b)) && b.Content.ToString()!.EndsWith("↗"));
        SaveStations("-sites-end");
        var line=(DockPanel)choices[0].Content;
        var titleBlock=(TextBlock)((StackPanel)line.Children[1]).Children[0];
        titleBlock.Text=new string('影',50);
        DrawerScroll.ScrollToTop();Layout();Layout();
        checks["longStation"]=titleBlock.TextTrimming==TextTrimming.CharacterEllipsis &&
            Bounds(titleBlock).Right<Bounds((FrameworkElement)line.Children[0]).Left && Bounds(apply)==actionBox;
        Press(Preset("加上外网"));Press(Preset("加上外网"));Press(apply);
        checks["addForeign"]=P.SelectedSites?.SetEquals(recommended.Concat(foreign).Select(r=>r.Id))==true && !P.SearchArchive;
        Press(Preset("全选"));Press(apply);
        checks["selectAll"]=P.SelectedSites?.SetEquals(_desk.AllRules.Select(r=>r.Id))==true && P.SearchArchive;
        Press(Preset("清空"));Press(apply);
        checks["offlineOnly"]=P.SelectedSites is {Count:0} && !P.SearchArchive && !P.Online;
        Press(Preset("推荐"));Press(choices[0]);Press(choices[^1]);Press(apply);
        checks["siteCommit"]=P.SearchArchive && P.EnabledRules(_desk.DefaultRules)
            .SequenceEqual(recommended.Skip(1));
        ChooseSources();Layout();
        checks["siteReopen"]=DrawerTitle.Text=="选择片源" && DrawerBody.Children.OfType<Button>()
            .Count(b=>AutomationProperties.GetName(b).EndsWith("已选"))==recommended.Length;
        Shade.Visibility=Visibility.Collapsed;
        _desk.Films.Clear();
        _desk.Films.AddRange(classics);
        var all=tiers.Where(Catalog.Browseable).ToArray();
        var counts=new Dictionary<string,int>();
        P.Quality=QualityMode.Hd;
        P.QualityPicked=false;
        checks["defaultShowsAll"]=Filtered(all).Count()==all.Length;
        P.QualityPicked=true;
        foreach(var grade in QualityPolicy.Choices)
        {
            P.Quality=grade;
            var shown=Filtered(all).ToList();
            counts[grade.Title()]=shown.Count;
            checks["only"+grade]=shown.Count==(grade==QualityMode.Highest?all.Length:
                all.Count(f=>f.Sources.Any(s=>s.KnownSize && s.Rank==grade.Target() &&
                    Catalog.SameCut(f.DurationSeconds,s.DurationSeconds)))) &&
                shown.All(f=>grade==QualityMode.Highest || QualityPolicy.VerifiedGrades(f,f.Sources).Contains(grade.Target()));
        }
        P.Quality=QualityMode.Uhd;
        P.Watchlist.Add(film);
        var dense=film with {Sources=[..film.Sources,
            new(){Url="fixture-lower",Width=854,Height=480,Measured=true},
            new(){Url="fixture-higher",Width=7680,Height=4320,Measured=true}]};
        var small=new FilmTile(this,_desk,dense,false);
        small.BindOfflinePicture();
        var sizes=new Dictionary<int,object>();
        foreach(var tw in new[]{114,146,172,208})
        {
            small.SizeTile(tw);
            small.Measure(new Size(tw,800));
            small.Arrange(new Rect(0,0,tw,small.DesiredSize.Height));
            small.UpdateLayout();
            sizes[tw]=small.BadgeBounds();
            if(tw==114)
            {
                var image=new RenderTargetBitmap(tw*3,(int)Math.Ceiling(small.ActualHeight*3),288,288,PixelFormats.Pbgra32);
                image.Render(small);
                var narrow=new PngBitmapEncoder();
                narrow.Frames.Add(BitmapFrame.Create(image));
                using var file=File.Open(Path.Combine(output,look+"-narrow.png"),FileMode.CreateNew,FileAccess.Write);
                narrow.Save(file);
            }
            checks["narrow"+tw]=small.LabelsFit() && small.Badge=="8K / 4K / 2K / 1080p / 720p / 480p" &&
                small.Marked==2160 && TextRuns(small).All(r=>!r.GlyphIndices.Contains((ushort)0));
        }
        P.Watchlist.Clear();
        RefreshPicks();BuildNavigation();UpdateHero();BuildShelves();
        foreach(var (panel,_,_) in _shelves)
            foreach(var tile in panel.Children.OfType<FilmTile>()) tile.BindOfflinePicture();
        Layout();ArrangeCover();Layout();
        var visibleTiles=_shelves.SelectMany(row=>row.Panel.Children.OfType<FilmTile>()).ToArray();
        checks["gradeHome"]=_focus.Count>0 && _focus.All(f=>f.Sources.Any(s=>s.Rank==2160)) &&
            HeroQuality.Highlight==2160 && HeroQuality.Text=="4K / 480p" &&
            visibleTiles.Length>=4 && visibleTiles.All(t=>t.Marked==2160 && t.Movie.Sources.Any(s=>s.Rank==2160) &&
                t.LabelsFit() && t.Badge.StartsWith("4K / "));
        checks["heroGradeLocation"]=Bounds(HeroFrame).Contains(Bounds(HeroQuality)) &&
            Bounds(HeroQuality).Left-Bounds(HeroFrame).Left<46 && Bounds(HeroQuality).Bottom<=Bounds(HeroOriginal).Top+1;
        var gradeShot=new RenderTargetBitmap(width,exportHeight,96,96,PixelFormats.Pbgra32);
        gradeShot.Render(this);
        var preview=new PngBitmapEncoder();
        preview.Frames.Add(BitmapFrame.Create(gradeShot));
        using(var file=File.Open(Path.Combine(output,look+"-grade.png"),FileMode.CreateNew,FileAccess.Write))
            preview.Save(file);
        var viewports=new List<object>();
        var gradeReport=new {counts, sizes, viewports, badge=HeroQuality.Text, hero=Bounds(HeroQuality).ToString(),
            cards=visibleTiles.Select(t=>new {t.Movie.Id,t.Badge,t.Marked}).ToArray()};
        var report = new
        {
            kind = "WPF detached static layout", screenshot = false, look, width, height, exportHeight, dpi = 96,
            title = HeroTitle.Text, fontRequest = HeroTitle.FontFamily.Source, fontSize = HeroTitle.FontSize,
            titleWidth, availableWidth = HeroTitle.ActualWidth, fonts, heroHeight = Hero.ActualHeight,
            bodyWidth = Body.ActualWidth, firstRow = first, checks, gradeReport,
            pickerFixture = "packaged stills and anonymous catalogue size records; separate synthetic poster callbacks",
            pickerButtons
        };
        foreach(var (w,h) in new[]{(905,590),(1010,625),(1060,665),(1270,680),(1600,690),(1900,715)})
        {
            size=new Size(w,h);
            for(int pass=0;pass<3;pass++)
            {
                Layout();ArrangeCover();
                Shelves.Margin=new Thickness(Gutter,0,Gutter,0);
                foreach(var section in _shelves) FillShelf(section.Panel,section.Wide,section.Films);
            }
            Layout();
            var box=Bounds(HeroQuality);
            var label=Bounds(HeroOriginal);
            var title=Bounds(HeroTitle);
            var frame=Bounds(HeroFrame);
            var play=Bounds(HeroGo);
            var nav=SearchBox;
            checks["viewport"+w]=frame.Contains(box) && box.Bottom+4<=label.Top && box.Bottom<title.Top &&
                frame.Contains(play) && !Bounds(HeroControls).IntersectsWith(play) &&
                new Rect(size).Contains(Bounds(nav)) && Bounds(nav).Bottom<box.Top;
            viewports.Add(new {w,h,box=box.ToString(),title=title.ToString(),label=label.ToString(),play=play.ToString(),
                frame=frame.ToString(),nav=Bounds(nav).ToString(),controls=Bounds(HeroControls).ToString()});
        }
        size=new Size(width,height);Layout();ArrangeCover();Layout();
        P.Quality=QualityMode.Qhd;
        _desk.Films.Clear();
        RefreshPicks();UpdateHero();BuildShelves();Layout();
        checks["noFallback"]=_focus.Count==0 && HeroFrame.Visibility==Visibility.Collapsed &&
            _shelves.Count==0 && Shelves.Children.OfType<Button>().Any(b=>Equals(b.Content,"显示全部画质") &&
                Bounds(b).Top>HeadHeight.ActualHeight && new Rect(size).Contains(Bounds(b)));
        RunBtBrowserChecks(checks,output,look,classics);
        File.WriteAllText(Path.Combine(output, look + ".json"),
            JsonSerializer.Serialize(report, new JsonSerializerOptions { WriteIndented = true }));
        return checks.Values.All(x => x);
    }
}
