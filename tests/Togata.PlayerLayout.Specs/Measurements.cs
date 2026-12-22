using System.Text.Json;
using System.Windows.Documents;

namespace Togata.App;

public partial class PlayerPane
{
    private static IEnumerable<T> Displayed<T>(Visual parent) where T : FrameworkElement
    {
        // IsVisible is false on any detached visual, so walk effective visibility.
        if (parent is UIElement u && (u.Visibility != Visibility.Visible || u.Opacity <= 0)) yield break;
        if (parent is T current) yield return current;
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(parent); i++)
            if (VisualTreeHelper.GetChild(parent, i) is Visual child)
                foreach (var value in Displayed<T>(child)) yield return value;
    }

    private static IEnumerable<GlyphRun> Runs(Drawing? drawing)
    {
        if (drawing is GlyphRunDrawing { GlyphRun: { } run }) yield return run;
        if (drawing is DrawingGroup group)
            foreach (var child in group.Children)
                foreach (var glyph in Runs(child)) yield return glyph;
    }

    private Rect Bounds(FrameworkElement item) =>
        item.TransformToAncestor(this).TransformBounds(new Rect(item.RenderSize));

    private Rect VisibleArea(FrameworkElement item)
    {
        Rect r = Bounds(item);
        r.Intersect(new Rect(RenderSize));
        for (Visual? v = item; v != null && v != this && !r.IsEmpty; v = VisualTreeHelper.GetParent(v) as Visual)
        {
            if (VisualTreeHelper.GetClip(v) is Geometry clip)
                r.Intersect(v.TransformToAncestor(this).TransformBounds(clip.Bounds));
            if (v is FrameworkElement { ClipToBounds: true } clipper)
                r.Intersect(Bounds(clipper));
        }
        return r.IsEmpty ? new Rect() : r;
    }

    private static string ButtonName(Button button) =>
        button.Name.Length != 0 ? button.Name : AutomationProperties.GetName(button);

    // Walk the rendered visual tree, including transparent backgrounds. A
    // control's layout rectangle alone cannot reveal a sibling intercepting
    // its input or an icon-only template with holes around the glyph.
    private bool Reaches(FrameworkElement control, Point point)
    {
        DependencyObject? top = null;
        VisualTreeHelper.HitTest(this,
            node => node is UIElement e && (e.Visibility != Visibility.Visible || !e.IsHitTestVisible)
                ? HitTestFilterBehavior.ContinueSkipSelfAndChildren : HitTestFilterBehavior.Continue,
            hit =>
            {
                top = hit.VisualHit;
                return HitTestResultBehavior.Stop;
            }, new PointHitTestParameters(point));
        for (var item = top; item != null; item = VisualTreeHelper.GetParent(item))
            if (item == control) return true;
        return false;
    }

    private IEnumerable<Point> MissedTargets(FrameworkElement item)
    {
        var r = Bounds(item);
        foreach (double x in new[] { r.Left + 3, r.Left + r.Width / 2, r.Right - 3 })
        foreach (double y in new[] { r.Top + 3, r.Top + r.Height / 2, r.Bottom - 3 })
        {
            var p = new Point(x, y);
            if (!Reaches(item, p)) yield return p;
        }
    }

    private object LabelInfo(TextBlock text, bool narrow, List<string> clipped)
    {
        var runs = Runs(VisualTreeHelper.GetDrawing(text)).ToArray();
        var fonts = runs.Select(r => Path.GetFileName(r.GlyphTypeface.FontUri.LocalPath)).Distinct().ToArray();
        bool ellipsis = !text.Text.Contains('…') && runs.Any(r =>
            r.GlyphTypeface.CharacterToGlyphMap.TryGetValue(0x2026, out ushort e) && r.GlyphIndices.Contains(e));
        var bounds = Bounds(text);
        var visible = VisibleArea(text);
        var measure = new TextBlock
        {
            Text = text.Text, FontFamily = text.FontFamily, FontWeight = text.FontWeight, FontSize = text.FontSize,
            FontStyle = text.FontStyle, FontStretch = text.FontStretch, Padding = text.Padding
        };
        TextOptions.SetTextFormattingMode(measure, TextOptions.GetTextFormattingMode(text));
        Typography.SetNumeralAlignment(measure, Typography.GetNumeralAlignment(text));
        measure.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        double natural = measure.DesiredSize.Width;
        bool truncated = ellipsis || visible.Width + 1.5 < bounds.Width || visible.Height + 1.5 < bounds.Height ||
            (text.TextWrapping == TextWrapping.NoWrap && natural > text.ActualWidth + 2);
        bool allowed = narrow && (text == TitleLabel || text == SourceLabel);
        if (truncated && !allowed) clipped.Add(text.Name.Length > 0 ? text.Name : text.Text);
        return new { text.Name, text.Text, natural, visible.X, visible.Y, visible.Width, visible.Height, fonts,
            truncated, ellipsis, allowed };
    }

    private bool Report(string prefix, string look, string scene, int width, int height,
        double seconds, double total, double rate)
    {
        var hits = Displayed<Button>(this).Select(b => (button: b, id: ButtonName(b), r: VisibleArea(b)))
            .Where(h => h.r.Width > 0 && h.r.Height > 0).ToArray();
        var overlaps = new List<string>();
        for (int i = 0; i < hits.Length; i++)
            for (int j = i + 1; j < hits.Length; j++)
            {
                var intersection = Rect.Intersect(hits[i].r, hits[j].r);
                if (intersection.Width > 1 && intersection.Height > 1)
                    overlaps.Add(hits[i].id + " / " + hits[j].id);
            }
        var buttons = hits.Select(h => new
        {
            h.id, h.r.X, h.r.Y, h.r.Width, h.r.Height, h.button.IsEnabled, h.button.IsHitTestVisible,
            small = h.r.Width < 24 || h.r.Height < 24
        }).ToArray();
        var targets = hits.Select(h => (FrameworkElement)h.button).Append(Position).Append(Volume).ToArray();
        var missed = targets.SelectMany(t => MissedTargets(t).Select(p =>
            $"{(t is Button b ? ButtonName(b) : t.Name)} @ {p}")).ToArray();
        var clipped = new List<string>();
        var labels = Displayed<TextBlock>(this).Where(t => t.Text.Length > 0 && VisibleArea(t).Height > 0)
            .Select(t => LabelInfo(t, width < 1320, clipped)).ToArray();
        foreach (var item in new FrameworkElement[] { ClockNow, Position, Volume })
        {
            Rect r = VisibleArea(item);
            foreach (var hit in hits)
            {
                var common = Rect.Intersect(r, hit.r);
                if (common.Width > 1 && common.Height > 1) overlaps.Add(item.Name + " / " + hit.id);
            }
        }
        var play = Bounds(Toggle);
        var rewind = Bounds(RewindButton);
        var forward = Bounds(ForwardButton);
        double playOffset = play.X + play.Width / 2 - width / 2d;
        double gapDelta = play.Left - rewind.Right - (forward.Left - play.Right);
        bool quality=scene.StartsWith("-quality",StringComparison.Ordinal);
        bool menu = scene == "-menu" || quality;
        var gradeButtons=hits.Where(h=>h.button.CommandParameter is QualityMode).ToArray();
        var sheet = menu ? Bounds(MenuSurface) : new Rect();
        var rateButtons = hits.Where(h => h.button.CommandParameter is double).ToArray();
        var rows = rateButtons.GroupBy(h => Math.Round(h.r.Y)).ToArray();
        var audio = Bounds(AudioButton);
        var speed = Bounds(quality?LineButton:SpeedButton);
        var sample = new Size(360, 240);
        var relative = LocateMenu(AudioButton, sample, AudioButton.RenderSize)[0].Point;
        var audioMenu = new Rect(AudioButton.TranslatePoint(relative, this), sample);
        // Exercise the production callback's device-unit conversion without a monitor.
        var scaled = LocateMenu(AudioButton, new Size(540, 360),
            new Size(AudioButton.ActualWidth * 1.5, AudioButton.ActualHeight * 1.5))[0].Point;
        var viewport = new Rect(-1, -1, width + 2, height + 2);
        var rails = new[] { Position, Volume }.Select(rail =>
        {
            var r = VisibleArea(rail);
            return new { rail.Name, rail.IsEnabled, rail.Maximum, rail.Value, r.X, r.Y, r.Width, r.Height };
        }).ToArray();
        var checks = new Dictionary<string, bool>
        {
            ["detached"] = Application.Current.Windows.Count == 0 && PresentationSource.FromVisual(this) == null && !Sheet.IsOpen,
            ["frame"] = Surface.Source is BitmapSource { PixelWidth: 1920, PixelHeight: 1080 } && Surface.ActualHeight > 0,
            ["buttonTargets"] = hits.Length >= 19 && buttons.All(b => !b.small && b.IsHitTestVisible),
            ["visualHits"] = missed.Length == 0 && targets.All(t => t.IsEnabled),
            ["selection"] = CommentButton.Tag is "lit" && SubButton.Tag is "lit" &&
                SpeedButton.Content as string == $"{rate:0.##}×",
            ["noOverlaps"] = overlaps.Count == 0,
            ["text"] = clipped.Count == 0,
            ["playing"] = Toggle.IsEnabled && PlayMark.Visibility != Visibility.Visible && PauseMark.Visibility == Visibility.Visible,
            ["anchor"] = look is "material" or "poster" ? play.Right < width / 2d : Math.Abs(playOffset) <= 2,
            ["playGroup"] = look == "poster" ? play.Right <= rewind.Left + 1 && rewind.Right <= forward.Left + 1 : rewind.Right <= play.Left + 1 && play.Right <= forward.Left + 1 && Math.Abs(gapDelta) <= 2,
            ["clock"] = ClockNow.Text == Display.Time(seconds) && ClockEnd.Text == Display.Time(total),
            ["position"] = Position.IsEnabled && Position.Maximum > 0 && Math.Abs(Position.Value / Position.Maximum - seconds / total) < .002,
            ["rails"] = rails.All(r => r.Width >= 48 && r.Height >= 24 && r.IsEnabled),
            ["audioScale"] = Math.Abs(scaled.X / 1.5 - relative.X) <= 1 && Math.Abs(scaled.Y / 1.5 - relative.Y) <= 1,
            ["audioPlacement"] = viewport.Contains(audioMenu) && audioMenu.Bottom <= audio.Top + 1 &&
                audioMenu.Left < audio.Right && audioMenu.Right > audio.Left,
            ["menu"] = !menu || (viewport.Contains(sheet) && sheet.Bottom <= speed.Top + 1 &&
                sheet.Left < speed.Right && sheet.Right > speed.Left),
            ["gradeLabel"] = RouteText.Text=="画质" && AutomationProperties.GetName(LineButton).Contains("3 条"),
            ["gradeGrid"] = !quality || (gradeButtons.Length==5 && gradeButtons.All(h=>sheet.Contains(h.r) &&
                (h.button.Tag is "active")==Equals(h.button.CommandParameter,QualityMode.Hd) &&
                h.r.Width>=54 && h.r.Height>=38) && gradeButtons.Select(h=>h.button.CommandParameter).Distinct().Count()==5),
            ["rateGrid"] = scene!="-menu" || (rateButtons.Length == 9 && rows.Length == 3 && rows.All(row => row.Count() == 3) &&
                rateButtons.All(h => sheet.Contains(h.r) && (h.button.Tag is "active") == Equals(h.button.CommandParameter, rate)) &&
                hits.Count(h => h.button.CommandParameter is "step-up" or "step-down" && sheet.Contains(h.r)) == 2)
        };
        var report = new
        {
            kind = "WPF detached static player", screenshot = false, playback = false, look, scene, width, height,
            seconds, total, rate, playOffset, gapDelta, audioX = audio.X, speedX = speed.X, menuBounds = new
            { sheet.X, sheet.Y, sheet.Width, sheet.Height },
            audioPlacement = new { audioMenu.X, audioMenu.Y, audioMenu.Width, audioMenu.Height },
            buttons, rails, overlaps, labels, clipped, hitSamples = targets.Length * 9, missed, checks
        };
        File.WriteAllText(prefix + ".json", JsonSerializer.Serialize(report,
            new JsonSerializerOptions { WriteIndented = true, Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping }));
        return checks.Values.All(v => v);
    }
}
