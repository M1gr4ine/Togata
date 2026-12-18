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
        var report = new
        {
            kind = "WPF detached static layout", screenshot = false, look, width, height, exportHeight, dpi = 96,
            title = HeroTitle.Text, fontRequest = HeroTitle.FontFamily.Source, fontSize = HeroTitle.FontSize,
            titleWidth, availableWidth = HeroTitle.ActualWidth, fonts, heroHeight = Hero.ActualHeight,
            bodyWidth = Body.ActualWidth, firstRow = first, checks
        };
        File.WriteAllText(Path.Combine(output, look + ".json"),
            JsonSerializer.Serialize(report, new JsonSerializerOptions { WriteIndented = true }));
        return checks.Values.All(x => x);
    }
}
