namespace Togata.App;

// Shared 24-unit drawing grid for the library, navigation and chrome.
public sealed class LineIcon:Control
{
    private static readonly Dictionary<string,string> Paths = new()
    {
        ["discover"]="M21.5,12A9.5,9.5 0 1 1 2.5,12A9.5,9.5 0 1 1 21.5,12 Z M16.3,7.7L13.7,13.7 7.7,16.3 10.3,10.3Z",
        ["home"]="M3,11L12,3 21,11V19.5Q21,21 19.5,21H14.5V14H9.5V21H4.5Q3,21 3,19.5Z",
        ["library"]="M4,4V20 M9,4V20 M14,5L18.5,20 M3,7H5 M8,16H10",
        ["grid"]="M3,3H10V10H3Z M14,3H21V10H14Z M3,14H10V21H3Z M14,14H21V21H14Z",
        ["saved"]="M6,3H18Q19,3 19,4.5V21L12,16.45 5,21 V4.5Q5,3 6,3Z",
        ["marked"]="M6,3H18Q19,3 19,4.5V21L12,16.45 5,21 V4.5Q5,3 6,3Z",
        ["history"]="M3,11A9,9 0 1 1 4.8,17.6 M3,5.7V11H8 M12,7V12L15.6,14.5",
        ["search"]="M17.6,10.4A7.3,7.3 0 1 1 3,10.4 A7.3,7.3 0 1 1 17.6,10.4Z M15.6,15.5L21,21",
        ["open"]="M2.5,7Q2.5,5 4.5,5H9L11.5,7H19.5Q21.5,7 21.5,9V18Q21.5,20 19.5,20H4.5Q2.5,20 2.5,18Z M12,10.5V16.5M9,13.5H15",
        ["settings"]="M3,7H8M13,7H21M3,17H12M17,17H21M13,7A2.5,2.5 0 1 1 8,7A2.5,2.5 0 1 1 13,7Z M17,17A2.5,2.5 0 1 1 12,17A2.5,2.5 0 1 1 17,17Z",
        ["shuffle"]="M3,6H5.5C11,6 13,18 18,18H21 M17,14L21,18L17,22 M3,18H5.5C7.7,18 9,16 10,14.6 M14,9C15.4,7 16.3,6 18,6H21 M17,2L21,6L17,10",
        ["layers"]="M2,8L12,2 22,8 12,14Z M2,12L12,18 22,12 M2,16L12,22 22,16",
        ["dice"]="M5,3H19Q21,3 21,5V19Q21,21 19,21H5Q3,21 3,19V5Q3,3 5,3Z M7,7H7.2 M12,12H12.2 M17,17H17.2",
        ["appearance"]="M21,12A9,9 0 1 1 3,12A9,9 0 1 1 21,12Z M12,3V21M15,4V20M18,5.5V18.5",
        ["close"]="M5,5L19,19 M5,19L19,5", ["min"]="M4,12H20", ["max"]="M5,5H19V19H5Z", ["restore"]="M8,8V4H20V16H16 M4,8H16V20H4Z",
        ["info"]="M21.5,12A9.5,9.5 0 1 1 2.5,12A9.5,9.5 0 1 1 21.5,12Z M12,11V16.5 M12,7.5V7.8",
        ["play"]="M6.1,4.2Q6,2.5 7.8,3.5L20.4,11Q22,12 20.4,13L7.8,20.5Q6,21.5 6.1,19.8Z",
        ["left"]="M15,5L8,12 15,19", ["right"]="M9,5L16,12 9,19", ["down"]="M5,9L12,16 19,9",
        ["arrow"]="M3,12H21M14,5L21,12 14,19", ["back"]="M21,12H3M10,5L3,12 10,19",
        ["check"]="M4,12L9,17 20,6",
        ["plus"]="M4,12H20 M12,4V20",["more"]="M5,12H5.3 M11.8,12H12.1 M18.7,12H19",
        ["refresh"]="M3,10A9,9 0 1 1 4,16M3,4V10H9",
        ["camera"]="M3,7H7L9,4H15L17,7H21V20H3Z M16,13A4,4 0 1 1 8,13A4,4 0 1 1 16,13Z",
    };
    private static readonly Dictionary<string,Geometry> Shapes=Paths.ToDictionary(p=>p.Key,p=>{
        var shape=Geometry.Parse(p.Value);shape.Freeze();return shape;
    });
    public static readonly DependencyProperty KindProperty=DependencyProperty.Register(nameof(Kind),typeof(string),typeof(LineIcon),new FrameworkPropertyMetadata("info",FrameworkPropertyMetadataOptions.AffectsRender));
    public string Kind {get=>(string)GetValue(KindProperty);set=>SetValue(KindProperty,value);}
    public LineIcon(){Width=Height=21;Focusable=false;IsHitTestVisible=false;HorizontalAlignment=HorizontalAlignment.Center;VerticalAlignment=VerticalAlignment.Center;}
    public LineIcon(string kind,double size):this(){Kind=kind;Width=Height=size;}
    protected override void OnRender(DrawingContext dc)
    {
        if(!Shapes.TryGetValue(Kind,out var shape)) return;
        var pen=new Pen(Foreground,Kind=="more"?3.2:Kind=="dice"?2:1.7){LineJoin=PenLineJoin.Round, StartLineCap=PenLineCap.Round, EndLineCap=PenLineCap.Round};
        dc.PushTransform(new ScaleTransform(ActualWidth/24,ActualHeight/24));
        bool filled=Kind is "play" or "marked";
        dc.DrawGeometry(filled?Foreground:null,filled?null:pen,shape);
        dc.Pop();
    }
}
