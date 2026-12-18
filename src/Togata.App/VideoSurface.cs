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

    protected override HandleRef BuildWindowCore(HandleRef hwndParent)
    {
        var handle=CreateWindowExW(0,"STATIC","",Child|Visible|Disabled|ClipChildren|ClipSiblings|4,
            0,0,4,4,hwndParent.Handle,0,0,0);
        if(handle==0) throw new Win32Exception();
        _ready.TrySetResult(handle);
        return new HandleRef(this,handle);
    }

    protected override void DestroyWindowCore(HandleRef hwnd) => DestroyWindow(hwnd.Handle);

    [DllImport("user32.dll",CharSet=CharSet.Unicode,SetLastError=true)]
    private static extern nint CreateWindowExW(uint exStyle,string className,string title,uint style,
        int x,int y,int width,int height,nint parent,nint menu,nint instance,nint param);
    [DllImport("user32.dll")] private static extern bool DestroyWindow(nint hwnd);
}
