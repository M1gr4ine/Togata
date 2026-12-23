using System.Runtime.InteropServices;

namespace Togata.App;

public partial class MainWindow
{
    [DllImport("user32.dll",SetLastError=true)]
    private static extern bool SetWindowPos(nint hwnd,nint after,int x,int y,int cx,int cy,uint flags);
    [DllImport("user32.dll")] private static extern bool GetWindowPlacement(nint hwnd,ref Placement placement);
    [DllImport("user32.dll")] private static extern bool SetWindowPlacement(nint hwnd,in Placement placement);
    [DllImport("user32.dll")] private static extern nint MonitorFromWindow(nint hwnd,uint flags);
    [DllImport("user32.dll")] private static extern bool GetClientRect(nint hwnd,out PixelRect rect);
    [DllImport("user32.dll")] private static extern bool ClientToScreen(nint hwnd,ref PixelPoint point);
    [DllImport("user32.dll",EntryPoint="GetMonitorInfoW")] private static extern bool GetMonitorInfo(nint monitor,ref MonitorInfo info);

    [ComImport,Guid("56FDF344-FD6D-11D0-958A-006097C9A090")]
    private class TaskbarList { }
    [ComImport,Guid("602D4995-B13A-429B-A66E-1935E44F4317"),InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ITaskbarList2
    {
        void HrInit();
        void AddTab(nint hwnd);
        void DeleteTab(nint hwnd);
        void ActivateTab(nint hwnd);
        void SetActiveAlt(nint hwnd);
        void MarkFullscreenWindow(nint hwnd,[MarshalAs(UnmanagedType.Bool)] bool fullscreen);
    }

    private static void MarkFullscreen(nint hwnd,bool full)
    {
        // Let Explorer manage taskbar z-order on activation and Alt+Tab. Never
        // hide the taskbar globally or keep the player above other applications.
        try
        {
            var shell=(ITaskbarList2)new TaskbarList();
            try { shell.HrInit(); shell.MarkFullscreenWindow(hwnd,full); }
            finally { Marshal.ReleaseComObject(shell); }
        }
        catch(Exception e) when(e is COMException or InvalidCastException)
        { App.Log("taskbar fullscreen "+e.GetType().Name); }
    }
}
