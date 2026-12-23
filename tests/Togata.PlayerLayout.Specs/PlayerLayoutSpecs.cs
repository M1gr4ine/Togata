global using System.IO;
global using System.Windows;
global using System.Windows.Automation;
global using System.Windows.Controls;
global using System.Windows.Input;
global using System.Windows.Media;
global using System.Windows.Media.Imaging;
global using Togata.Core;
using System.Globalization;

namespace Togata.App;

internal static class App
{
    internal static string ContentPath => Path.Combine(AppContext.BaseDirectory, "content");
}

// Preserve the child in the original namescope without a native popup.
public sealed class StaticSheet : Decorator
{
    // Logical flag only, so the test can distinguish a close request from
    // a live adjustment. This decorator never opens a Popup or a Window.
    public bool IsOpen { get; set; }
}

internal static class PlayerLayoutSpecs
{
    [STAThread]
    public static int Main(string[] args)
    {
        string? output = null;
        try
        {
            if (args is not ["--output-name", var name] || name.Length is < 1 or > 60 ||
                name.Any(c => !char.IsAsciiLetterOrDigit(c) && c != '-')) return 2;
            var path = Path.Combine(AppContext.BaseDirectory, name);
            if (Directory.Exists(path) || File.Exists(path)) return 3;
            Directory.CreateDirectory(path);
            output = path;
            CultureInfo.CurrentCulture = CultureInfo.CurrentUICulture = CultureInfo.GetCultureInfo("zh-CN");
            var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            app.Resources = (ResourceDictionary)Application.LoadComponent(
                new Uri("/Togata.PlayerLayout.Specs;component/Styles.xaml", UriKind.Relative));
            using var file = File.OpenRead(Path.Combine(App.ContentPath, "frame.jpg"));
            var frame = BitmapFrame.Create(file, BitmapCreateOptions.IgnoreColorProfile, BitmapCacheOption.OnLoad);
            if (frame.PixelWidth != 1920 || frame.PixelHeight != 650) throw new InvalidDataException("Frame dimensions");
            bool passed = new PlayerPane().CheckStates(output);
            foreach (var look in new[] { "editorial", "editorial-light" })
                foreach (var scene in new[] { "", "-menu", "-menu-narrow", "-quality", "-quality-narrow", "-narrow", "-1060", "-1080", "-1100" })
                    passed &= new PlayerPane().RenderScene(frame, look, scene, output);
            return passed ? 0 : 1;
        }
        catch (Exception error)
        {
            if (output != null)
                try { File.WriteAllText(Path.Combine(output, "error.txt"), error.ToString()); }
                catch (IOException) { }
            return 4;
        }
    }
}

public partial class PlayerPane : UserControl
{
    public PlayerPane() => InitializeComponent();

    internal bool RenderScene(BitmapSource frame, string look, string scene, string output)
    {
        int width = scene switch { "" or "-menu" or "-quality" => 1320, "-narrow" or "-menu-narrow" or "-quality-narrow" => 905, _ => int.Parse(scene[1..]) };
        int height = width switch { 1320 => 850, 905 => 590, _ => 700 };
        bool narrow = width < 1320;
        double seconds = narrow ? 35 * 60 + 38 : 10.875, total = narrow ? 171 * 60 : 60;
        double rate = narrow ? 1.75 : 1;
        var size = new Size(width, height);
        void Layout()
        {
            Measure(size);
            Arrange(new Rect(size));
            UpdateLayout();
        }
        Surface.Source = frame;
        ApplyPlayerLook(look);
        TitleLabel.Text = narrow ? "迪克西的日常 · Blender 开放电影短片合辑与幕后制作纪录片特别展映 2017" : "迪克西的日常";
        SourceLabel.Text = Display.Join("2017", "Blender Studio");
        LiveBadge.Content = Display.Join("1080p", "硬解");
        PlayState.Text = "";
        SetPlayButton(false);
        ShowRate(rate);
        ShowRoutes(3);
        Volume.Value = 55;
        IndicateVolume(false, Volume.Value);
        IndicateCaption(true);
        UpdateTransport(true, true);
        Layout();
        ArrangePlayer(width);
        Layout();
        RenderPosition(seconds, total, Math.Min(total, seconds + 20));
        Layout();

        bool quality=scene.StartsWith("-quality",StringComparison.Ordinal);
        if (scene.StartsWith("-menu", StringComparison.Ordinal) || quality)
        {
            _menuAnchor = quality?LineButton:SpeedButton;
            _menuAnchor.Tag = "menu";
            SheetScroll.MaxHeight = Math.Clamp(ActualHeight - 208, 130, 410);
            SheetHeading.Text = "播放速度";
            SheetList.Children.Clear();
            if(quality)
            {
                SheetHeading.Text="画质与线路";
                var source=new MovieSource {Measured=true,Width=1920,Height=1080,TargetHeight=1080,
                    Url="https://film.invalid/sample.m3u8",AvailableTiers=[720,1080,1440,2160]};
                GradeMenu([source],QualityMode.Hd,_=>{});
                var slot=new StackPanel();
                SheetList.Children.Add(slot);
                BtChoiceButton(DirectorySample,[],()=>{},slot);
                Option("1080p  ·  当前线路",()=>{},true,"1920 × 1080  ·  H.264  ·  6.8 Mb/s");
                Option("4K  ·  原始画幅",()=>{},false,"3840 × 1608  ·  H.265  ·  22.4 Mb/s");
                Option("2K  ·  备用线路",()=>{},false,"2560 × 1440  ·  VP9  ·  8.2 Mb/s");
            }
            else RateMenu(rate, _ => { });
            if (Sheet.Child != MenuSurface || Content is not Grid root)
                throw new InvalidDataException("Check player menu host");
            Sheet.Child = null;
            var overlay = new Grid();
            Panel.SetZIndex(overlay, 100);
            Grid.SetRowSpan(overlay, Math.Max(1, root.RowDefinitions.Count));
            Grid.SetColumnSpan(overlay, Math.Max(1, root.ColumnDefinitions.Count));
            root.Children.Add(overlay);
            MenuSurface.HorizontalAlignment = HorizontalAlignment.Left;
            MenuSurface.VerticalAlignment = VerticalAlignment.Top;
            overlay.Children.Add(MenuSurface);
            Layout();
            Point relative = PlaceMenu(MenuSurface.RenderSize, _menuAnchor.RenderSize, new Point())[0].Point;
            Point anchor = _menuAnchor.TranslatePoint(relative, overlay);
            MenuSurface.Margin = new Thickness(anchor.X, anchor.Y, 0, 0);
            Layout();
        }
        var image = new RenderTargetBitmap(width, height, 96, 96, PixelFormats.Pbgra32);
        image.Render(this);
        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(image));
        string prefix = Path.Combine(output, look + scene);
        using (var file = File.Open(prefix + ".png", FileMode.CreateNew, FileAccess.Write)) encoder.Save(file);
        return Report(prefix, look, scene, width, height, seconds, total, rate);
    }
}
