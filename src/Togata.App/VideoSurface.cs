using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Windows.Interop;

namespace Togata.App;

public sealed class VideoSurface : HwndHost
{
    // mpv owns a native child of this HWND. Keeping the container disabled makes
    // clicks land on WPF's Stage and keeps keyboard focus in the application.
    private const uint Child=0x40000000, Visible=0x10000000, Disabled=0x08000000, ClipChildren=0x02000000, ClipSiblings=0x04000000;
    private readonly TaskCompletionSource<nint> _ready=new(TaskCreationOptions.RunContinuationsAsynchronously);
    public Task<nint> WhenReady => _ready.Task;
    private nint _canvas;
    private VideoFrame? _frame;
    private VideoFrame _stage,_placed;

    internal void SetVideoFrame(VideoFrame? frame)
    {
        if (_frame==frame) return;
        _frame=frame;
        PositionCanvas();
    }

    // WPF lays out the outer HWND in the middle row. Its native client clips
    // mpv, so the adjacent WPF bars remain clickable and never fight airspace.
    // In maximized and fullscreen modes only the clip moves with the bars.
    protected override void OnWindowPositionChanged(Rect rcBoundingBox)
    {
        base.OnWindowPositionChanged(rcBoundingBox);
        _stage=new((int)rcBoundingBox.X,(int)rcBoundingBox.Y,(int)rcBoundingBox.Width,(int)rcBoundingBox.Height);
        PositionCanvas();
    }

    private void PositionCanvas()
    {
        if (_canvas==0 || _stage.Width<=0 || _stage.Height<=0) return;
        var target=(_frame??_stage).Inside(_stage.X,_stage.Y);
        if (target==_placed) return;
        const uint keepSize=0x0001,keepZOrder=0x0004,noActivate=0x0010;
        uint flags=keepZOrder|noActivate;
        if (target.Width==_placed.Width && target.Height==_placed.Height) flags|=keepSize;
        if (SetWindowPos(_canvas,0,target.X,target.Y,target.Width,target.Height,flags))
            _placed=target;
        else App.Log("video position failed "+Marshal.GetLastWin32Error());
    }

    // STATIC's SS_BLACKRECT uses a system color. Use true black on both
    // native backgrounds while mpv starts or the clip changes.
    private static readonly Lazy<nint> VideoClass=new(RegisterVideoClass);
    private const string ClassName="Togata.VideoSurface";

    [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)]
    private struct WindowClass
    {
        public uint Style;
        public nint Procedure;
        public int ClassExtra,WindowExtra;
        public nint Instance,Icon,Cursor,Background,MenuName;
        public string Name;
    }

    private static nint RegisterVideoClass()
    {
        const int blackBrush=4; // BLACK_BRUSH, owned by GDI
        var windowClass=new WindowClass
        {
            Instance=NativeLibrary.GetMainProgramHandle(),
            Procedure=NativeLibrary.GetExport(GetModuleHandleW("user32.dll"),"DefWindowProcW"),
            Background=GetStockObject(blackBrush),
            Name=ClassName
        };
        if (windowClass.Background==0 || RegisterClassW(in windowClass)==0) throw new Win32Exception();
        return windowClass.Instance;
    }

    protected override HandleRef BuildWindowCore(HandleRef hwndParent)
    {
        const uint style=Child|Visible|Disabled|ClipChildren|ClipSiblings;
        var instance=VideoClass.Value;
        var handle=CreateWindowExW(0,ClassName,"",style,0,0,4,4,hwndParent.Handle,0,instance,0);
        if(handle==0) throw new Win32Exception();
        _canvas=CreateWindowExW(0,ClassName,"",style,0,0,4,4,handle,0,instance,0);
        if(_canvas==0)
        {
            var error=new Win32Exception();
            DestroyWindow(handle);
            throw error;
        }
        _ready.TrySetResult(_canvas);
        return new HandleRef(this,handle);
    }

    protected override void DestroyWindowCore(HandleRef hwnd)
    {
        _canvas=0;
        _placed=default;
        DestroyWindow(hwnd.Handle); // also destroys the child canvas
    }

    [DllImport("kernel32.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
    private static extern nint GetModuleHandleW(string module);
    [DllImport("gdi32.dll")] private static extern nint GetStockObject(int index);
    [DllImport("user32.dll",ExactSpelling=true,SetLastError=true)]
    private static extern ushort RegisterClassW(in WindowClass windowClass);

    [DllImport("user32.dll",SetLastError=true)]
    private static extern bool SetWindowPos(nint hwnd,nint after,int x,int y,int cx,int cy,uint flags);

    [DllImport("user32.dll",CharSet=CharSet.Unicode,SetLastError=true)]
    private static extern nint CreateWindowExW(uint exStyle,string className,string title,uint style,
        int x,int y,int width,int height,nint parent,nint menu,nint instance,nint param);
    [DllImport("user32.dll")] private static extern bool DestroyWindow(nint hwnd);
}
