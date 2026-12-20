using System.Runtime.InteropServices;
using System.Windows.Interop;
using System.Windows.Shell;

namespace Togata.App;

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

    private Placement _beforeFull;
    private Thickness _normalBorder;
    private Size _normalMinimum;
    private ResizeMode _normalResize;
    private bool _fitPending;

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
            WindowState=WindowState.Normal;
            MinWidth=MinHeight=0;
            ResizeMode=ResizeMode.NoResize;
            chrome.ResizeBorderThickness=new(0);
            Root.Margin=new(0);
            _full=true;
            if (!FitMonitor(hwnd,monitor))
            {
                Fullscreen(false);
                Toast("无法切换到全屏。");
                return;
            }
            MarkFullscreen(hwnd,true);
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
        const int displayChanged=0x007E, dpiChanged=0x02E0;
        if (_full && message is displayChanged or dpiChanged) QueueFullscreenFit();
        return 0;
    }

    private void QueueFullscreenFit()
    {
        if (_fitPending) return;
        _fitPending=true;
        // Apply after WPF has consumed the suggested DPI/restore rectangle.
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded,new Action(()=>
        {
            if (_full && !_leaving && WindowState!=WindowState.Minimized)
            {
                var hwnd=new WindowInteropHelper(this).Handle;
                WindowState=WindowState.Normal;
                if (FitMonitor(hwnd,MonitorFromWindow(hwnd,2))) MarkFullscreen(hwnd,true);
                else Fullscreen(false);
            }
            _fitPending=false;
        }));
    }
}
