using System.Runtime.InteropServices;
using System.Windows.Interop;
using System.Windows.Shell;

namespace Togata.App;

// Device pixels relative to the top-level client, shared by both viewing modes.
internal readonly record struct VideoFrame(int X,int Y,int Width,int Height)
{
    internal VideoFrame Inside(int left,int top)=>this with { X=X-left,Y=Y-top };
}

public partial class MainWindow
{
    // Native placement uses workspace coordinates. Round-trip it unchanged, including
    // the restore rectangle of a maximized window. The fullscreen rect is in screen pixels.
    [StructLayout(LayoutKind.Sequential)]
    private struct PixelRect { public int Left,Top,Right,Bottom; }
    [StructLayout(LayoutKind.Sequential)]
    private struct MonitorInfo { public int Size; public PixelRect Screen,Work; public uint Flags; }
    [StructLayout(LayoutKind.Sequential)]
    private struct Placement
    {
        public int Size,Flags,Show,MinX,MinY,MaxX,MaxY;
        public PixelRect Normal;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PixelPoint { public int X,Y; }
    [StructLayout(LayoutKind.Sequential)]
    private struct MinMaxInfo { public PixelPoint Reserved,MaxSize,MaxPosition,MinTrack,MaxTrack; }

    private Placement _beforeFull;
    private Thickness _normalBorder;
    private Size _normalMinimum;
    private ResizeMode _normalResize;
    private bool _fitPending;

    private void LimitMaximize(nint hwnd,nint address)
    {
        var info=new MonitorInfo { Size=Marshal.SizeOf<MonitorInfo>() };
        if (!GetMonitorInfo(MonitorFromWindow(hwnd,2),ref info)) return;
        var limits=Marshal.PtrToStructure<MinMaxInfo>(address);
        var work=info.Work;
        // Windows expects the offset within this monitor, not desktop coordinates.
        limits.MaxPosition=new() { X=work.Left-info.Screen.Left,Y=work.Top-info.Screen.Top };
        limits.MaxSize=new() { X=work.Right-work.Left,Y=work.Bottom-work.Top };
        Marshal.StructureToPtr(limits,address,false);
    }

    private void SyncWorkArea(nint hwnd)
    {
        if (WindowState==WindowState.Minimized) return;
        var origin=new PixelPoint();
        var info=new MonitorInfo { Size=Marshal.SizeOf<MonitorInfo>() };
        if ((!_full && WindowState!=WindowState.Maximized) ||
            !GetMonitorInfo(MonitorFromWindow(hwnd,2),ref info) ||
            !GetClientRect(hwnd,out var client) || !ClientToScreen(hwnd,ref origin))
        {
            Root.Margin=new(0);
            Player.SetVideoFrame(null);
            return;
        }

        // WindowChrome can extend the client past the work area. Only inset
        // actual overflow, so an already-correct maximize pays no second border.
        var work=info.Work;
        int x=work.Left-origin.X, y=work.Top-origin.Y;
        int width=work.Right-work.Left, height=work.Bottom-work.Top;
        var dpi=VisualTreeHelper.GetDpi(this);
        Root.Margin=_full ? new(0) : new Thickness(
            Math.Max(0,x)/dpi.DpiScaleX,Math.Max(0,y)/dpi.DpiScaleY,
            Math.Max(0,client.Right-x-width)/dpi.DpiScaleX,Math.Max(0,client.Bottom-y-height)/dpi.DpiScaleY);
        // Only the controls fit the work area. Give mpv the same full monitor
        // in both modes, including pixels clipped by the taskbar or controls.
        // A left/top taskbar puts the canvas origin outside the maximized client.
        var screen=info.Screen;
        Player.SetVideoFrame(new VideoFrame(screen.Left-origin.X,screen.Top-origin.Y,
            screen.Right-screen.Left,screen.Bottom-screen.Top));
    }

    private bool FitMonitor(nint hwnd,nint monitor)
    {
        var info=new MonitorInfo {Size=Marshal.SizeOf<MonitorInfo>()};
        if (!GetMonitorInfo(monitor,ref info)) return false;
        var area=info.Screen;
        const uint keepZOrder=0x0004, noActivate=0x0010, frameChanged=0x0020;
        App.Log($"fullscreen screen={area.Left},{area.Top}..{area.Right},{area.Bottom}");
        return SetWindowPos(hwnd,0,area.Left,area.Top,area.Right-area.Left,area.Bottom-area.Top,
            keepZOrder|noActivate|frameChanged);
    }

    // Both the player and the menu Popup can receive the first keydown.
    internal void EscapePlayer(bool repeat)
    {
        if (repeat) return;
        if (Player.MenuOpen) Player.DismissPlayerMenu(_full);
        if (_full) Fullscreen(false);
    }

    internal void Fullscreen(bool full)
    {
        if (full==_full || App.BackgroundCheck) return;
        var hwnd=new WindowInteropHelper(this).Handle;
        var chrome=WindowChrome.GetWindowChrome(this);
        if (full)
        {
            _beforeFull=new Placement {Size=Marshal.SizeOf<Placement>()};
            if (!GetWindowPlacement(hwnd,ref _beforeFull)) { Toast("无法读取当前窗口位置。");return; }
            var monitor=MonitorFromWindow(hwnd,2); // nearest, before restoring a maximized window
            _normalMinimum=new Size(MinWidth,MinHeight);
            _normalResize=ResizeMode;
            _normalBorder=chrome.ResizeBorderThickness;
            _full=true;
            WindowState=WindowState.Normal;
            MinWidth=MinHeight=0;
            ResizeMode=ResizeMode.NoResize;
            chrome.ResizeBorderThickness=new(0);
            Root.Margin=new(0);
            if (!FitMonitor(hwnd,monitor))
            {
                Fullscreen(false);
                Toast("无法切换到全屏。");
                return;
            }
            MarkFullscreen(hwnd,true);
            SyncWorkArea(hwnd);
        }
        else
        {
            _full=false;
            MarkFullscreen(hwnd,false);
            ResizeMode=_normalResize;
            chrome.ResizeBorderThickness=_normalBorder;
            MinWidth=_normalMinimum.Width;
            MinHeight=_normalMinimum.Height;
            if (!SetWindowPlacement(hwnd,in _beforeFull)) Toast("未能还原原来的窗口位置。");
            StateUpdated(null,EventArgs.Empty);
        }
        Player.Full=full;
    }

    private nint FullscreenDisplayChanged(nint hwnd,int message,nint w,nint l,ref bool handled)
    {
        const int getMinMaxInfo=0x0024, positionChanged=0x0047, settingsChanged=0x001A,
            displayChanged=0x007E, dpiChanged=0x02E0;
        if (!_full && message==getMinMaxInfo && l!=0)
            LimitMaximize(hwnd,l); // leave WPF's min/max tracking constraints intact
        if ((_full || WindowState==WindowState.Maximized) &&
            (message is displayChanged or dpiChanged or settingsChanged || (!_full && message==positionChanged)))
            QueueFullscreenFit();
        return 0;
    }

    private void QueueFullscreenFit()
    {
        if (_fitPending) return;
        _fitPending=true;
        // Apply after WPF has consumed the suggested DPI/restore rectangle.
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded,new Action(()=>
        {
            try
            {
                if (_leaving || WindowState==WindowState.Minimized) return;
                var hwnd=new WindowInteropHelper(this).Handle;
                if (_full)
                {
                    WindowState=WindowState.Normal;
                    if (!FitMonitor(hwnd,MonitorFromWindow(hwnd,2))) { Fullscreen(false); return; }
                    MarkFullscreen(hwnd,true);
                }
                SyncWorkArea(hwnd);
            }
            finally { _fitPending=false; }
        }));
    }
}
