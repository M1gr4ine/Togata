using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Windows.Interop;

namespace Togata.App;

public partial class MainWindow
{
    // Used only by the isolated diagnostics build invocation. No other window is queried or modified.
    private const int ExtendedStyle=-20, MouseActivate=0x0021, NoActivateStyle=0x08000000;
    private const uint KeepPositionAndSizeWithoutActivation=0x0013;
    [DllImport("user32.dll",SetLastError=true,EntryPoint="GetWindowLongPtrW")]
    private static extern nint ReadStyle(nint hwnd,int index);
    [DllImport("user32.dll",SetLastError=true,EntryPoint="SetWindowLongPtrW")]
    private static extern nint WriteStyle(nint hwnd,int index,nint value);
    [DllImport("user32.dll",SetLastError=true)]
    private static extern bool SetWindowPos(nint hwnd,nint after,int x,int y,int cx,int cy,uint flags);

    private void ProtectTestWindow()
    {
        var hwnd=new WindowInteropHelper(this).Handle;
        HwndSource.FromHwnd(hwnd)?.AddHook(DoNotActivate);
        WriteStyle(hwnd,ExtendedStyle,ReadStyle(hwnd,ExtendedStyle) | NoActivateStyle);
        if ((ReadStyle(hwnd,ExtendedStyle) & NoActivateStyle)==0) throw new Win32Exception();
        SendTestWindowBehind();
    }
    private static nint DoNotActivate(nint hwnd,int message,nint w,nint l,ref bool handled)
    {
        if (message!=MouseActivate) return 0;
        handled=true;
        return 3; // MA_NOACTIVATE
    }
    private void SendTestWindowBehind()
    {
        if (!App.BackgroundCheck) return;
        if (!SetWindowPos(new WindowInteropHelper(this).Handle,1,0,0,0,0,KeepPositionAndSizeWithoutActivation))
            App.Log("diagnostic position failed");
    }
    private void FocusBrowse()
    {
        if (!App.BackgroundCheck && IsActive && !InPlayer && !Shade.IsVisible) Keyboard.Focus(Browse);
    }
}
