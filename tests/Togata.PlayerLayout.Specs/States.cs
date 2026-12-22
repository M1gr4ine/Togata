using System.Text.Json;

namespace Togata.App;

// All transitions use this one detached pane. The sole raised events are WPF
// routed clicks on the local speed, quality and time controls.
public partial class PlayerPane
{
    private static readonly BtTitle DirectorySample=new("示例长片","Example",2024,
        [new("示例长片","Example",2024,"","","2160p","YTS",GradeMask:15)]);
    internal bool CheckStates(string output)
    {
        var failures = new List<string>();
        var totals = new Dictionary<string, int>();
        string scene = "initial";
        void Check(string group, bool ok, string label)
        {
            totals[group] = totals.GetValueOrDefault(group) + 1;
            if (!ok) failures.Add($"{scene} / {group} / {label}");
        }
        static string Name(UIElement item) => AutomationProperties.GetName(item);
        static bool Shown(UIElement item) => item.Visibility == Visibility.Visible;
        static void Click(Button button) => button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent, button));
        double[] presets = [.5, .75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3];
        double current = 1;
        int calls = 0, gradeCalls = 0;
        Button[] Options() => Displayed<Button>(SheetList).ToArray();
        void Open(double initial)
        {
            _menuAnchor = SpeedButton;
            SheetList.Children.Clear();
            Sheet.IsOpen = true;
            int before = calls;
            RateMenu(current = initial, value => { calls++; ShowRate(current = value); });
            var options = Options();
            Check("menu", calls == before && Sheet.IsOpen && Sheet.Child == MenuSurface && options.Length == 11 &&
                options.All(b => !string.IsNullOrWhiteSpace(Name(b))) &&
                options.Where(b => b.Tag is "active").Select(b => b.CommandParameter).SequenceEqual([initial]) &&
                options.Select(b => b.CommandParameter).OfType<double>().Order().SequenceEqual(presets),
                "named options, no duplicates");
        }
        void Pick(object parameter, double expected, bool keepOpen)
        {
            int before = calls;
            var button = Options().FirstOrDefault(b => Equals(b.CommandParameter, parameter));
            if (button?.IsEnabled == true) Click(button);
            Check("selection", calls == before + 1 && current == expected && Sheet.IsOpen == keepOpen &&
                Name(SpeedButton).Contains($"{expected:0.##}×"), $"{parameter} to {expected}");
            if (!keepOpen) return;
            var options = Options();
            Check("step", options.Any(b => b.CommandParameter is "step-down" && b.IsEnabled == (expected > .5)) &&
                options.Any(b => b.CommandParameter is "step-up" && b.IsEnabled == (expected < 3)) &&
                options.Where(b => b.CommandParameter is double).All(b => (b.Tag is "active") == Equals(b.CommandParameter, expected)
                    && Name(b).Contains("已选中") == Equals(b.CommandParameter, expected)),
                $"limits and highlight at {expected}");
        }
        void Placement(Button anchor, bool below)
        {
            var r = Bounds(anchor);
            Point? baseline = null;
            foreach (double dpi in new[] { 1, 1.25, 1.5, 2 })
            {
                var point = LocateMenu(anchor, new Size(360*dpi, 240*dpi), new Size(r.Width*dpi, r.Height*dpi))[0].Point;
                var start = new Point(r.X + point.X / dpi, r.Y + point.Y / dpi);
                baseline ??= start;
                var menu = new Rect(start, new Size(360, 240));
                Check("placement", (start - baseline.Value).Length <= 1 && new Rect(RenderSize).Contains(menu) &&
                    menu.Left < r.Right && menu.Right > r.Left && (below ? menu.Top >= r.Bottom : menu.Bottom <= r.Top),
                    $"{anchor.Name} at {dpi:0.##}x");
            }
        }

        EndButton.Click += ClockClick;
        foreach (var look in new[] { "editorial", "material", "dusk", "poster", "weekend", "editorial", "material" })
        foreach (int width in new[] { 905, 1320, 1080, 1060, 1040, 1039 })
        {
            scene = look + "/" + width;
            var size = new Size(width, width == 905 ? 590 : 850);
            ApplyPlayerLook(look);
            ArrangePlayer(width);
            RenderPosition(2138, 10260, 2158);
            Measure(size);
            Arrange(new Rect(size));
            UpdateLayout();
            bool material = look == "material";
            Check("layout", ClockNow.Parent == (material ? (Panel)ClockInBar : Timeline) && ClockNow.Parent == EndButton.Parent &&
                Shown(ClockInBar) == material && LanguageGroup.Parent == (material ? RightBank : LeftBank) &&
                Displayed<Button>(this).All(b => !string.IsNullOrWhiteSpace(Name(b))) &&
                Sheet.Child == MenuSurface && !Sheet.IsOpen, "reparent, menu and accessible names");
            Check("lookDetails", (look=="dusk") == (VolumePercent.Visibility==Visibility.Visible) || width<1150,
                "wide dusk volume percentage");
            Check("lookDetails", (look=="poster" ? Transport.Children.IndexOf(Toggle)==0 : Transport.Children.IndexOf(Toggle)==1) &&
                (look=="dusk" || look=="weekend" ? (CornerRadius)Resources["KeyShape"]==new CornerRadius(26) :
                 look=="poster" ? (CornerRadius)Resources["KeyShape"]==new CornerRadius(6) : true),
                "transport order and radius reset");
            Placement(AudioButton, false);
            Placement(LiveBadge, true);
            Placement(SpeedButton, false);

            foreach (bool on in new[] { true, false })
            {
                SetPlayButton(on);
                Check("transport", Shown(PlayMark) == on && Shown(PauseMark) != on &&
                    Name(Toggle) == (on ? "播放" : "暂停"), "pause/play");
                UpdateTransport(on, false);
                Check("transport", new[] { CommentButton, CommentsMore, SubButton, AudioButton, CaptureButton }.All(b => b.IsEnabled == on) &&
                    !RewindButton.IsEnabled && !ForwardButton.IsEnabled && !Position.IsEnabled && !EndButton.IsEnabled, "seek disabled");
                UpdateTransport(true, true);
                Check("transport", RewindButton.IsEnabled && ForwardButton.IsEnabled && Position.IsEnabled && EndButton.IsEnabled, "seek enabled");
                IndicateCaption(on);
                Check("caption", (SubButton.Tag is "lit") == on && (SubMark.Fill != null) == on &&
                    Name(SubButton).Contains("字幕") && Name(SubButton).Contains("已开启") == on, "caption state");
                IndicateComments(on, false);
                Check("comments", (CommentButton.Tag is "lit") == on && (CommentMark.Fill != null) == on &&
                    Name(CommentButton) == (on ? "关闭弹幕" : "开启弹幕") && CommentGlyph.Text == "弹幕", "comments state");
            }
            IndicateComments(false, true);
            Check("comments", CommentGlyph.Text == "读取中" && CommentButton.Tag is "active" &&
                Name(CommentButton) == "取消读取", "loading");
            // At the responsive breakpoint both the commentary label and
            // the line count grow, even while a long film is paused.
            ShowRoutes(17);
            ShowRate(1.75);
            PlayState.Text = "已暂停";
            RenderPosition(3661, 10260, 3681);
            Measure(size);
            Arrange(new Rect(size));
            UpdateLayout();
            foreach (var target in Displayed<Button>(this).Cast<FrameworkElement>().Append(Position).Append(Volume))
            {
                var misses = MissedTargets(target).ToArray();
                Check("busyHits", misses.Length == 0, $"{target.Name} missed {string.Join(", ", misses)} capture={Bounds(CaptureButton)} expand={Bounds(Expand)} bank={Bounds(RightBank)}");
            }
            Check("busyBank", look=="poster" ? Bounds(Transport).Right <= Bounds(LeftBank).Left + 1 && Bounds(LeftBank).Right + 8 <= Bounds(RightBank).Left : material ? Bounds(EndButton).Right + 8 <= Bounds(RightBank).Left :
                Bounds(LeftBank).Right + 8 <= Bounds(Transport).Left,
                $"loading and 17 routes, time={Bounds(EndButton)} right={Bounds(RightBank)} left={Bounds(LeftBank)} play={Bounds(Transport)}");
            PlayState.Text = "";
            ShowRoutes(4);
            ShowRate(1);
            RenderPosition(2138, 10260, 2158);
            IndicateComments(true, false);
            Check("comments", Name(CommentButton) == "关闭弹幕" && CommentButton.Tag is "lit", "loaded");
            foreach (var (muted, level) in new[] { (true, 80), (false, 0), (false, 20), (false, 35), (false, 70) })
            {
                Volume.Value = level;
                IndicateVolume(muted, level);
                bool silent = muted || level == 0;
                Check("volume", Shown(Silence) == silent && Shown(Quiet) != silent && Shown(Medium) == (!silent && level >= 35) &&
                    Shown(Loud) == (!silent && level >= 70) && Name(Mute) == (silent ? "取消静音" : "静音") &&
                    Volume.ToolTip?.ToString()?.Contains($"{level}%") == true, $"muted={muted}, {level}%");
            }
            Check("time", ClockNow.Text == "35:38" && ClockEnd.Text == "2:51:00", "hours and minutes");
            Click(EndButton);
            Check("time", ClockEnd.Text == "−2:15:22" && Name(EndButton).Contains("总时长"), "remaining");
            // A mouse press can cross into an hour-long timecode. Re-measure
            // the live row and verify the exact same X still targets the same time.
            Measure(size);
            Arrange(new Rect(size));
            UpdateLayout();
            var rail=Bounds(SeekArea);
            foreach(double at in new[] { 3599.94, 3600.0, 3600.4, 6661.0, 10259.85 })
            {
                RenderPosition(at, 10260, 10260);
                Measure(size);
                Arrange(new Rect(size));
                UpdateLayout();
                var after=Bounds(SeekArea);
                Check("hourBoundary", Math.Abs(after.X-rail.X)<.01 && Math.Abs(after.Width-rail.Width)<.01 &&
                    ClockNow.ActualWidth>0 && ClockEnd.ActualWidth>0 && (!material || Bounds(EndButton).Right+8<=Bounds(RightBank).Left),
                    $"stable time rail at {at} initial={rail} after={after} time={Bounds(ClockNow)} / {Bounds(ClockEnd)} button={Bounds(EndButton)} group={Bounds(RightBank)} language={Bounds(LanguageGroup)} format={Bounds(FormatGroup)} frame={Bounds(CaptureButton)} area={RenderSize}");
            }
            RenderPosition(10.49, 60.5, 25);
            string earlier = ClockEnd.Text;
            RenderPosition(10.51, 60.5, 25);
            Check("time", earlier == "−00:51" && ClockEnd.Text == "−00:50", "fractional end within one second");
            RenderPosition(60, 60, 60);
            Check("time", ClockNow.Text == "01:00" && ClockEnd.Text == "−00:00", "end");
            Click(EndButton);
            Check("time", ClockEnd.Text == "01:00" && Name(EndButton).Contains("剩余"), "restore duration");

            ShowRoutes(3);
            Check("gradeLabel", RouteText.Text=="画质" && Name(LineButton).Contains("3 条"),
                "line count only in accessible name and tooltip");
            var sample = new MovieSource { Url="https://fixture.invalid/main.m3u8", Measured=true,
                Width=1920, Height=1080, TargetHeight=1080, AvailableTiers=[720,1080,1440,2160] };
            _menuAnchor = LineButton;
            foreach (var mode in QualityPolicy.Choices)
            {
                Sheet.IsOpen = true;
                SheetList.Children.Clear();
                int before=gradeCalls;
                QualityMode? picked=null;
                GradeMenu([sample], QualityMode.Hd, choice=>{gradeCalls++; picked=choice;});
                var keys=Options();
                Check("gradeOptions", keys.Length==5 && keys.All(k=>k.IsEnabled) &&
                    keys.Where(k=>k.Tag is "active").Select(k=>k.CommandParameter).SequenceEqual([QualityMode.Hd]) &&
                    keys.Select(k=>k.CommandParameter).OfType<QualityMode>().SequenceEqual(QualityPolicy.Choices),
                    "one HD mark, four other measured or probeable variants");
                var key=keys.FirstOrDefault(k=>Equals(k.CommandParameter,mode));
                if (key?.IsEnabled==true) Click(key);
                Check("gradeClick", !Sheet.IsOpen && gradeCalls==before+1 && picked==mode, mode.Title());
            }
            SheetList.Children.Clear();
            GradeMenu([sample with {AvailableTiers=[1080]}],QualityMode.Hd,_=>gradeCalls++);
            Check("gradeDisabled", Options().Where(b=>b.IsEnabled).Select(b=>b.CommandParameter).OfType<QualityMode>()
                    .SequenceEqual([QualityMode.Hd, QualityMode.Highest]), "no fictitious quality choices");

            SheetList.Children.Clear();
            UpdateTransport(false,false);
            ShowOtherSources(1,sample with {AvailableTiers=[]});
            Check("btFailure",!Shown(OtherSources),"ordinary single route has no alternatives");
            ShowOtherSources(1,new MovieSource {Url="bt:fixture",TorrentInput="bt:fixture"});
            Check("btFailure",Shown(OtherSources) && LineButton.IsEnabled && OtherSources.IsEnabled,
                "BT failure retains quality and alternate buttons without a first frame");
            Sheet.IsOpen=true;
            var group=new StackPanel();
            SheetList.Children.Add(group);
            int lookups=0;
            BtChoiceButton(null,[],()=>lookups++,group);
            Check("btFromDirect",group.Children.Count==0,"no BT option without a matching title or measurement");
            BtChoiceButton(DirectorySample,[],()=>lookups++,group);
            var browse=group.Children.OfType<Button>().Single();
            Check("btFromDirect",Name(browse).Contains("BT 片源") && Name(browse).Contains("4K / 2K / 1080p / 720p") &&
                Name(browse).Contains("标称") && lookups==0,"BT grades stay separate from direct controls and require an explicit lookup");
            Click(browse);
            Check("btFromDirect",lookups==1 && Sheet.IsOpen,"BT lookup stays in the quality menu");
            group.Children.Clear();
            int confirmations=0;
            BtOptionButton(new BtOption("片源测试","Rutor","2160p","fixture",8),()=>confirmations++,group);
            var route=group.Children.OfType<Button>().Single();
            Check("btChoice",Name(route).Contains("标称 4K") && Name(route).Contains("Rutor") && confirmations==0,
                "site quality is labelled and displaying it does not start a connection");
            Click(route);
            Check("btChoice",confirmations==1 && Sheet.IsOpen,"BT selection keeps the confirmation sheet open");
            UpdateTransport(true,true);

            foreach (double preset in presets) { Open(1); Pick(preset, preset, false); }
            Open(1);
            for (double v = .75; v >= .5; v -= .25) Pick("step-down", v, true);
            for (double v = .75; v <= 3; v += .25) Pick("step-up", v, true);
            Pick("step-down", 2.75, true);
            Pick(1d, 1, false);
            SheetList.Children.Clear();
            _menuAnchor = null;
            Check("detached", !Sheet.IsOpen && Application.Current.Windows.Count == 0 && PresentationSource.FromVisual(this) == null,
                "no native window or popup");
        }
        File.WriteAllText(Path.Combine(output, "states.json"), JsonSerializer.Serialize(new
        {
            kind = "Detached WPF routed events", instances = 1, rateCallbacks = calls, qualityCallbacks = gradeCalls, checks = totals.Values.Sum(),
            totals, failures
        }, new JsonSerializerOptions { WriteIndented = true }));
        return failures.Count == 0;
    }
}
