using System.Windows.Media.Animation;

namespace Togata.App;

internal static class BrowseMotion
{
    internal static bool Enabled(FrameworkElement target) =>
        !App.BackgroundCheck && target.IsVisible && SystemParameters.ClientAreaAnimation;

    internal static void Ink(Button tab,SolidColorBrush color)
    {
        if(tab.Foreground is not SolidColorBrush current || !Enabled(tab) || !tab.IsLoaded)
        {
            tab.Foreground=color;
            return;
        }
        if(current.Color==color.Color && !current.HasAnimatedProperties)return;
        var ink=new SolidColorBrush(color.Color);
        tab.Foreground=ink;
        ink.BeginAnimation(SolidColorBrush.ColorProperty,
            new ColorAnimation(current.Color,color.Color,TimeSpan.FromMilliseconds(145)){FillBehavior=FillBehavior.Stop});
    }

    internal static void AfterInput(FrameworkElement target,Action action) =>
        target.Dispatcher.InvokeAsync(action,System.Windows.Threading.DispatcherPriority.Background);

    // Each animation returns to the element's unanimated value. No completion
    // callback can change the page or steal focus after a second click.
    internal static DoubleAnimation Ease(double from,double to,int milliseconds) =>
        new(from,to,TimeSpan.FromMilliseconds(milliseconds))
        {
            EasingFunction=new CubicEase { EasingMode=EasingMode.EaseOut },
            FillBehavior=FillBehavior.Stop
        };

    internal static void Reveal(FrameworkElement target,double dx=0,double dy=0,int milliseconds=215)
    {
        if(!Enabled(target))return;
        // Translate the content inside the viewport, leaving the scroll bar fixed.
        var content=target is ScrollViewer {Content:FrameworkElement body}?body:target;
        if(content.RenderTransform is not TranslateTransform shift || shift.IsFrozen)
        {
            if(!content.RenderTransform.Value.IsIdentity)return;
            content.RenderTransform=shift=new TranslateTransform();
        }
        // Do not fade a whole scrollable scene. WPF would allocate an
        // intermediate surface and blend every pixel for each animation frame.
        bool scene=target is ScrollViewer or ContentPresenter or ListBox;
        if(scene)
        {
            dx=Math.Clamp(dx*.64+shift.X*.46,-17,17);
            dy=Math.Clamp(dy*.64+shift.Y*.46,-13,13);
        }
        shift.BeginAnimation(TranslateTransform.XProperty,dx==0?null:Ease(dx,0,milliseconds));
        shift.BeginAnimation(TranslateTransform.YProperty,dy==0?null:Ease(dy,0,milliseconds));
        if(scene)return;
        double opacity=target.Opacity<1?Math.Max(.62,target.Opacity):.62;
        target.BeginAnimation(UIElement.OpacityProperty,Ease(opacity,1,Math.Min(milliseconds,170)));
    }
}

// Keep the marker alive when a theme rebuilds its buttons. It never participates
// in measurement, tab traversal or hit testing. Only the marker moves.
public sealed class TabTrack : Panel
{
    private readonly Border _marker=new() { IsHitTestVisible=false };
    private readonly TranslateTransform _offset=new();
    private readonly ScaleTransform _scale=new();
    private FrameworkElement? _anchor;
    private Rect _destination=Rect.Empty;
    private bool _underline;

    public TabTrack()
    {
        _marker.RenderTransform=new TransformGroup { Children={_scale,_offset} };
        Children.Add(_marker);
    }

    internal void Select(FrameworkElement? anchor,Brush color,CornerRadius radius,bool underline=false)
    {
        _anchor=anchor;
        _marker.Background=color;
        _marker.CornerRadius=radius;
        _underline=underline;
        InvalidateArrange();
    }

    internal void Reset()
    {
        _destination=Rect.Empty;
        _anchor=null;
        InvalidateArrange();
    }

    internal Rect CurrentBounds=>_destination.IsEmpty?Rect.Empty:
        new Rect(_destination.X+_offset.X+_destination.Width*(1-_scale.ScaleX)/2,
            _destination.Y+_offset.Y+_destination.Height*(1-_scale.ScaleY)/2,
            _destination.Width*_scale.ScaleX,_destination.Height*_scale.ScaleY);

    private static KeyTime At(int ms)=>KeyTime.FromTimeSpan(TimeSpan.FromMilliseconds(ms));

    // Advance the leading edge before the tail catches up. Stretch along the
    // travel axis only, never deform the icon or text above the marker.
    private static DoubleAnimationBase Travel(double distance)
    {
        var move=new DoubleAnimationUsingKeyFrames{FillBehavior=FillBehavior.Stop};
        move.KeyFrames.Add(new LinearDoubleKeyFrame(distance,At(0)));
        move.KeyFrames.Add(new SplineDoubleKeyFrame(0,At(295),new KeySpline(.20,.74,.22,1)));
        return move;
    }

    private static DoubleAnimationBase StretchAlong(double start,double end,double travel)
    {
        double extra=Math.Min(Math.Abs(travel)*.235,Math.Min(24,end<10?end*1.4:end*.29));
        double longest=Math.Max(start,end+extra);
        var stretch=new DoubleAnimationUsingKeyFrames{FillBehavior=FillBehavior.Stop};
        stretch.KeyFrames.Add(new LinearDoubleKeyFrame(start/end,At(0)));
        stretch.KeyFrames.Add(new SplineDoubleKeyFrame(longest/end,At(78),new KeySpline(.24,.58,.35,1)));
        stretch.KeyFrames.Add(new SplineDoubleKeyFrame(1,At(295),new KeySpline(.28,0,.25,1)));
        return stretch;
    }

    internal static (DoubleAnimationBase X,DoubleAnimationBase Y,DoubleAnimationBase Width,DoubleAnimationBase Height)
        Slide(Rect from,Rect to)
    {
        double dx=from.X-to.X+(from.Width-to.Width)/2;
        double dy=from.Y-to.Y+(from.Height-to.Height)/2;
        return (Travel(dx),Travel(dy),StretchAlong(from.Width,to.Width,dx),StretchAlong(from.Height,to.Height,dy));
    }

    protected override Size MeasureOverride(Size availableSize)
    {
        _marker.Measure(availableSize);
        if(Children.Count<2)return default;
        Children[1].Measure(availableSize);
        return Children[1].DesiredSize;
    }

    protected override Size ArrangeOverride(Size size)
    {
        if(Children.Count>=2) Children[1].Arrange(new Rect(size));
        if(_anchor==null || !IsAncestorOf(_anchor) || _anchor.ActualWidth<=0 || _anchor.ActualHeight<=0)
        {
            _marker.Arrange(new Rect());
            _destination=Rect.Empty;
            return size;
        }
        var origin=_anchor.TranslatePoint(new Point(),this);
        var next=new Rect(origin,_anchor.RenderSize);
        if(_underline)next=new Rect(next.X,next.Bottom-3,next.Width,3);
        _marker.Arrange(next);
        if(next==_destination)return size;

        // Sample the in-flight transform before replacing its clock. Rapid
        // reversals start at the visible location, even for unequal tab widths.
        var motion=!_destination.IsEmpty && BrowseMotion.Enabled(this)
            ?Slide(CurrentBounds,next):default;
        _destination=next;
        _scale.CenterX=next.Width/2;
        _scale.CenterY=next.Height/2;
        _offset.BeginAnimation(TranslateTransform.XProperty,motion.X);
        _offset.BeginAnimation(TranslateTransform.YProperty,motion.Y);
        _scale.BeginAnimation(ScaleTransform.ScaleXProperty,motion.Width);
        _scale.BeginAnimation(ScaleTransform.ScaleYProperty,motion.Height);
        return size;
    }
}
