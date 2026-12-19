using System.Windows.Automation;

namespace Togata.App;

// Give the right side of small covers to the save/info button. Wrap whole
// labels instead of shrinking the typography or shortening the last grade.
public sealed class QualityBadges : WrapPanel
{
    private static readonly FontFamily Face=new("Segoe UI Variable Display, Segoe UI");
    private static readonly Brush Back=ColorBrush(222,20,20,21);
    private static readonly Brush Ink=ColorBrush(255,29,23,18);
    private static readonly Brush Sand=ColorBrush(255,247,232,189);
    private static readonly Brush Peach=ColorBrush(255,255,193,158);
    private static SolidColorBrush ColorBrush(byte a,byte r,byte g,byte b)
    {
        var brush=new SolidColorBrush(Color.FromArgb(a,r,g,b));
        brush.Freeze();
        return brush;
    }

    public QualityBadges()
    {
        IsHitTestVisible=false;
        Focusable=false;
        HorizontalAlignment=HorizontalAlignment.Left;
        VerticalAlignment=VerticalAlignment.Top;
        UseLayoutRounding=true;
        Visibility=Visibility.Collapsed;
    }

    public string Text {get;private set;}="";
    public int Highlight {get;private set;}
    private bool _material, _large;
    private int[] _grades=[];
    private bool _compact;
    internal bool Compact
    {
        get=>_compact;
        set
        {
            if(value==_compact) return;
            _compact=value;
            Margin=value?new Thickness(6,6,44,0):new Thickness(9,9,47,0);
            Draw();
        }
    }
    public void Update(int[] grades, QualityMode? choice, bool material, bool large=false)
    {
        var text=string.Join(" / ",grades.Select(QualityPolicy.Name));
        var selected=choice?.Target()??0;
        if (Text==text && Highlight==selected && _material==material && _large==large) return;
        Text=text; Highlight=selected;
        _material=material; _large=large;
        _grades=grades;
        Visibility=grades.Length>0?Visibility.Visible:Visibility.Collapsed;
        AutomationProperties.SetName(this,text.Length>0?"可用画质 "+text:"");
        Draw();
    }

    private void Draw()
    {
        Children.Clear();
        int pad=_large?8:Compact?3:5;
        int gap=Compact?2:3;
        foreach(var tier in _grades)
        {
            bool active=tier==Highlight;
            var label=new TextBlock {
                Text=QualityPolicy.Name(tier), FontFamily=Face,
                FontSize=_large?12.5:Compact?10.5:11, FontWeight=active?FontWeights.Bold:FontWeights.SemiBold,
                TextTrimming=TextTrimming.None, Foreground=active?Ink:Brushes.White,
                VerticalAlignment=VerticalAlignment.Center, HorizontalAlignment=HorizontalAlignment.Center
            };
            Children.Add(new Border {
                Background=active?(_material?Peach:Sand):Back, CornerRadius=new CornerRadius(_material?7:3),
                Padding=new Thickness(pad,0,pad,1), Height=_large?25:Compact?17:20,
                Margin=new Thickness(0,0,gap,gap), Child=label
            });
        }
    }
}
