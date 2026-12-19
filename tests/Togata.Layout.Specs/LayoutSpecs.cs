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
            foreach (var look in new[] { "editorial", "material" })
            {
                var home = new MainWindow();
                pass &= home.WriteLayout(look, output);
                if (app.Windows.Count != 0 || PresentationSource.FromVisual(home) != null)
                    throw new InvalidOperationException("Visual is attached to a presentation source");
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
        Grid.SetRow(CanvasScroll, FullBleed ? 0 : 1);
        Grid.SetRowSpan(CanvasScroll, FullBleed ? 2 : 1);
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
        ClipCover(null, null);
        Layout();
        // The denser theme would expose only the first strokes of the next
        // heading. End its static illustration at the gutter between shelves.
        int exportHeight=look=="editorial"?826:height;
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
            ["qualityPicker"] = P.Quality==QualityMode.Hd && Utilities.Children.OfType<Button>().Any(b=>
                System.Windows.Automation.AutomationProperties.GetName(b)=="播放画质，1080p" &&
                b.ActualWidth>84 && b.ActualHeight>=38 && new Rect(size).Contains(Bounds(b))),
            ["offline"] = !HasFeatures && !P.Online && !P.Warmup && P.History.Count == 0,
            ["noWindow"] = Application.Current.Windows.Count == 0 && PresentationSource.FromVisual(this) == null,
            ["theme"] = Look == look && Material == (SearchBox.Visibility == Visibility.Visible),
            ["logo"] = AvatarBack.Child is Image { Source: BitmapSource { PixelWidth: > 0 } },
            ["hero"] = HeroMovie.Id == "charge" && HeroTitle.Text == "充能" && HeroQuality.Text == "4K" &&
                HeroImage.Source is BitmapSource { PixelWidth: > 0 } && HeroDots.Children.Count == 5,
            ["title"] = titleWidth > 0 && titleWidth <= HeroTitle.ActualWidth + 1 &&
                new Rect(size).Contains(Bounds(HeroTitle)) && runs.All(r => !r.GlyphIndices.Contains((ushort)0)),
            ["font"] = fonts.Length > 0 && (Material || fonts.Any(f => f.family.Any(n =>
                n.Contains("Smiley Sans", StringComparison.OrdinalIgnoreCase) || n.Contains("得意黑")) ||
                f.file.Equals("SmileySans-Oblique.ttf", StringComparison.OrdinalIgnoreCase))),
            ["firstRow"] = first.Length == 4 && first.All(f => f.loaded && f.inside) &&
                first.Zip(first.Skip(1)).All(pair => pair.First.X + pair.First.Width <= pair.Second.X + 1 &&
                    Math.Abs(pair.First.Y - pair.Second.Y) <= 1),
            ["allLocal"] = _shelves.All(s => s.Panel.Children.OfType<FilmTile>().All(t => t.Preview != null))
        };
        // URL-free fixture. Carry a single card across shelves, just like a
        // reused library tile, with all four resolutions available on it.
        var film=HeroMovie with { Sources=[
            new(){Width=3840,Height=1608,Measured=true},
            new(){Width=2560,Height=1440,Measured=true},
            new(){Width=1920,Height=1080,Measured=true},
            new(){Width=1280,Height=720,Measured=true}] };
        var tiers=JsonSerializer.Deserialize<Film[]>(File.ReadAllBytes(Path.Combine(App.ContentPath,"tiers.json")),
            JsonSerializerOptions.Web) ?? [];
        if(tiers.Any(f=>f.Sources.Any(s=>s.Url.Length!=0))) throw new InvalidDataException("Unexpected address");
        _desk.Films.Clear();
        _desk.Films.AddRange(tiers);
        ShowQuality();
        Layout();
        var rows=DrawerBody.Children.OfType<Button>().ToList();
        var buttons=DrawerBody.Children.OfType<System.Windows.Controls.Primitives.UniformGrid>()
            .Single().Children.OfType<Button>().ToList();
        var actions=rows.Concat(buttons).ToList();
        var area=Bounds(DrawerScroll);
        checks["pickerCounts"]=buttons.Select(b=>b.Content as string).SequenceEqual(
            QualityPolicy.Choices.Where(q=>q!=QualityMode.Highest).Select(q=>
            {
                int n=tiers.Count(f=>f.Sources.Any(s=>s.Width>0 && s.Height>0 && s.Rank==q.Target() &&
                    Catalog.SameCut(f.DurationSeconds,s.DurationSeconds)));
                return $"{q.Title()}   ·   {n} 部";
            }));
        checks["pickerButtons"]=rows.Count==5 && buttons.Count==4 && actions.All(b=>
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
                card.Badge==mode.Title() && _chosen?.Rank==mode.Target() && _detailsGrade==mode &&
                P.Quality==QualityMode.Hd && !P.QualityPicked;
        }
        card.ShelfGrade=null;
        card.Refresh(film);
        card.SelectPoster();
        card.SelectInfo();
        checks["clearShelf"]=card.Badge=="4K" && _chosen==null && _detailsGrade==null;
        var picker=new RenderTargetBitmap(width,exportHeight,96,96,PixelFormats.Pbgra32);
        picker.Render(this);
        var pickerPng=new PngBitmapEncoder();
        pickerPng.Frames.Add(BitmapFrame.Create(picker));
        using(var file=File.Open(Path.Combine(output,look+"-picker.png"),FileMode.CreateNew,FileAccess.Write))
            pickerPng.Save(file);
        var pickerButtons=actions.Select(b=>new { name=AutomationProperties.GetName(b), bounds=Bounds(b).ToString() }).ToArray();
        ChooseSources();
        Layout();
        var choices=DrawerBody.Children.OfType<Button>().ToArray();
        var presets=DrawerBody.Children.OfType<StackPanel>().Single().Children.OfType<Button>().ToArray();
        var apply=((StackPanel)DrawerActions.Content).Children.OfType<Button>().Single();
        static void Press(Button button)=>button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        checks["firstPick"]=choices.Length==12 && P.SelectedSites==null &&
            choices.Where(b=>AutomationProperties.GetName(b).EndsWith("已选")).SequenceEqual([choices[0],choices[1],choices[7]]);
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
        SaveStations("-sites-end");
        var line=(DockPanel)choices[0].Content;
        var titleBlock=(TextBlock)((StackPanel)line.Children[1]).Children[0];
        titleBlock.Text=new string('影',50);
        DrawerScroll.ScrollToTop();Layout();Layout();
        checks["longStation"]=titleBlock.TextTrimming==TextTrimming.CharacterEllipsis &&
            Bounds(titleBlock).Right<Bounds((FrameworkElement)line.Children[0]).Left && Bounds(apply)==actionBox;
        Press(presets[1]);Press(apply);
        checks["selectAll"]=P.SelectedSites is {Count:11} && P.SearchArchive;
        Press(presets[2]);Press(apply);
        checks["offlineOnly"]=P.SelectedSites is {Count:0} && !P.SearchArchive && !P.Online;
        Press(presets[0]);Press(choices[0]);Press(choices[10]);Press(apply);
        checks["siteCommit"]=P.SearchArchive && P.EnabledRules(_desk.DefaultRules)
            .SequenceEqual([_desk.DefaultRules[1],_desk.DefaultRules[7]]);
        ChooseSources();Layout();
        checks["siteReopen"]=DrawerTitle.Text=="选择片源" && DrawerBody.Children.OfType<Button>()
            .Count(b=>AutomationProperties.GetName(b).EndsWith("已选"))==3;
        var report = new
        {
            kind = "WPF detached static layout", screenshot = false, look, width, height, exportHeight, dpi = 96,
            title = HeroTitle.Text, fontRequest = HeroTitle.FontFamily.Source, fontSize = HeroTitle.FontSize,
            titleWidth, availableWidth = HeroTitle.ActualWidth, fonts, heroHeight = Hero.ActualHeight,
            bodyWidth = Body.ActualWidth, firstRow = first, checks,
            pickerFixture = "packaged stills and anonymous catalogue size records; separate synthetic poster callbacks",
            pickerButtons
        };
        File.WriteAllText(Path.Combine(output, look + ".json"),
            JsonSerializer.Serialize(report, new JsonSerializerOptions { WriteIndented = true }));
        return checks.Values.All(x => x);
    }
}
