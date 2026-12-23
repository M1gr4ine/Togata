using System.Runtime.InteropServices;

// Run the production transition against test doubles, without an HWND, desktop
// input, shell access or WPF. Native desktop behavior requires separate acceptance.
namespace System.Windows.Interop
{
    internal sealed class WindowInteropHelper(object owner)
    {
        internal nint Handle => owner.GetHashCode();
    }
}
namespace System.Windows.Shell
{
    internal static class WindowChrome
    {
        internal static Togata.App.MainWindow GetWindowChrome(Togata.App.MainWindow owner)=>owner;
    }
}
namespace Togata.App
{
    internal enum WindowState { Normal,Minimized,Maximized }
    internal enum ResizeMode { NoResize,CanResize }
    public partial class MainWindow
    {
        private readonly record struct Thickness(double Left,double Top,double Right,double Bottom)
        {
            public Thickness(double edge):this(edge,edge,edge,edge) { }
        }
        private static class VisualTreeHelper
        {
            internal static (double DpiScaleX,double DpiScaleY) GetDpi(MainWindow w)=>(w.scale,w.scale);
        }
        private double scale=1;
        private nint monitor=1;
        private PixelPoint origin;
        private PixelRect client=new(){ Right=1920,Bottom=1080 };
        private VideoFrame? frame;
        private void SetVideoFrame(VideoFrame? value)=>frame=value;
        private bool MenuOpen,back;
        private void DismissPlayerMenu(bool exitFullscreen)
        {
            MenuOpen=false;
            back=!exitFullscreen;
        }
        private bool GetClientRect(nint hwnd,out PixelRect rect) {rect=client;return true;}
        private bool ClientToScreen(nint hwnd,ref PixelPoint p) {p=origin;return true;}
        private readonly record struct Size(double Width,double Height);
        private WindowState WindowState;
        private ResizeMode ResizeMode=ResizeMode.CanResize;
        private double MinWidth=905,MinHeight=590;
        private Thickness ResizeBorderThickness=new(6),Margin=new(7);
        private bool _full,_leaving,Full;
        private MainWindow Player=>this;
        private MainWindow Root=>this;
        private MainWindow Dispatcher=>this;
        private enum DispatcherPriority { Loaded }
        private Action? pending;
        private void BeginInvoke(DispatcherPriority _,Action action)=>pending=action;
        private void StateUpdated(object? sender,EventArgs args)=>SyncWorkArea(1);
        private void Toast(string message) { }
        private bool shellFull,fail;
        private int writes;
        private Placement saved;
        private PixelPoint savedOrigin;
        private PixelRect savedClient;
        private (int X,int Y,int W,int H,uint Flags) last;
        private nint MonitorFromWindow(nint hwnd,uint flags)=>monitor;
        private bool GetWindowPlacement(nint hwnd,ref Placement p)
        {
            p.Normal=new PixelRect{Left=300,Top=91,Right=1620,Bottom=941};
            p.Show=(int)WindowState;
            saved=p;
            savedOrigin=origin;
            savedClient=client;
            return p.Size==44;
        }
        private bool SetWindowPlacement(nint hwnd,in Placement p)
        {
            if(!p.Equals(saved))throw new Exception("lost native restore position");
            WindowState=(WindowState)p.Show;
            origin=savedOrigin;
            client=savedClient;
            return true;
        }
        private void MarkFullscreen(nint hwnd,bool full)=>shellFull=full;
        private static bool GetMonitorInfo(nint monitor,ref MonitorInfo info)
        {
            info.Screen=monitor==2?new PixelRect{Left=-2560,Top=-240,Right=0,Bottom=1200}:
                new PixelRect{Right=1920,Bottom=1080};
            info.Work=info.Screen;
            if (monitor==2) { info.Work.Left+=72; info.Work.Top+=36; }
            else info.Work.Bottom-=48;
            return info.Size==40;
        }
        private bool SetWindowPos(nint hwnd,nint after,int x,int y,int w,int h,uint flags)
        {
            writes++;
            last=(x,y,w,h,flags);
            origin=new(){ X=x,Y=y };
            client=new(){ Right=w,Bottom=h };
            return !fail;
        }
        private static void CheckWorkArea(Action<bool,string> check)
        {
            var w=new MainWindow { WindowState=WindowState.Maximized };
            w.SyncWorkArea(1);
            var screen=new VideoFrame(0,0,1920,1080);
            check(w.Margin==new Thickness(0,0,0,48) && w.frame==screen,
                "1920x1080 custom chrome keeps controls above the 48px taskbar without shrinking video");
            w.scale=2;
            w.client.Bottom=1180; // 590 DIP minimum on a 516 DIP work area
            w.SyncWorkArea(1);
            check(w.Margin==new Thickness(0,0,0,74) && w.frame==screen,
                "a maximized client taller than the work area at 200% DPI keeps controls above the taskbar");
            w.scale=1;
            w.client.Bottom=1032;
            w.SyncWorkArea(1);
            check(w.Margin==new Thickness(0),"a bounded maximize does not lose a second taskbar or resize border");
            // Model keepaspect for a 3840x2160 frame. Fitting the 1032px
            // client would shrink the image to 1834px and add 43px each side.
            static int FittedWidth(VideoFrame canvas) =>
                (int)Math.Floor(3840*Math.Min(canvas.Width/3840d,canvas.Height/2160d));
            var maximized=w.frame!.Value;
            check(w.client.Bottom==1032 && FittedWidth(new VideoFrame(0,0,1920,w.client.Bottom))==1834 &&
                maximized==screen && FittedWidth(maximized)==1920 && maximized.Height-w.client.Bottom==48,
                "3840x2160 stays 1920px wide above a 48px taskbar, without 43px side bars");
            w.Fullscreen(true);
            check(w.Margin==new Thickness(0) && w.frame==maximized && FittedWidth(w.frame.Value)==1920 &&
                w.frame?.Inside(0,54)==new VideoFrame(0,-54,1920,1080) &&
                w.frame?.Inside(0,0)==screen,"fullscreen and revealing the bars preserve the entire 1920x1080 canvas");
            w.MenuOpen=true;
            w.EscapePlayer(true);
            check(w.Full && w.MenuOpen,"held Esc cannot toggle fullscreen or dismiss a menu");
            w.EscapePlayer(false);
            check(!w.Full && !w.MenuOpen && !w.back && w.WindowState==WindowState.Maximized && w.frame==maximized,
                "one Esc with a menu closes it and restores maximized playback");
            w.MenuOpen=true;
            w.EscapePlayer(false);
            w.EscapePlayer(false);
            check(!w.MenuOpen && w.back && w.WindowState==WindowState.Maximized && w.writes==1,
                "windowed Esc only navigates the open menu");
            w.monitor=2;
            w.scale=1.5;
            w.origin=new(){ X=-2572,Y=-252 };
            w.client=new(){ Right=2584,Bottom=1464 };
            bool handled=false;
            w.FullscreenDisplayChanged(1,0x02E0,0,0,ref handled);
            w.pending!();
            check(!handled && w.Margin==new Thickness(56,32,8,8) && w.frame==new VideoFrame(12,12,2560,1440) &&
                w.frame?.Inside(84,48)==new VideoFrame(-72,-36,2560,1440),
                "mixed DPI and negative desktop offsets convert only the overflowing border to DIPs");
            w.origin=new(){ X=-2488,Y=-204 };
            w.client=new(){ Right=2488,Bottom=1404 };
            w.SyncWorkArea(1);
            var offset=new VideoFrame(-72,-36,2560,1440);
            check(w.Margin==new Thickness(0) && w.frame==offset && w.frame?.Inside(0,81)==offset with { Y=-117 },
                "left and top taskbars clip a monitor-sized canvas without shifting it at 150% DPI");
            nint ptr=Marshal.AllocHGlobal(Marshal.SizeOf<MinMaxInfo>());
            try
            {
                Marshal.StructureToPtr(new MinMaxInfo{MinTrack=new(){X=905,Y=590}},ptr,false);
                w.FullscreenDisplayChanged(1,0x24,0,ptr,ref handled);
                var limits=Marshal.PtrToStructure<MinMaxInfo>(ptr);
                check(limits.MaxPosition is { X:72,Y:36 } && limits.MaxSize is { X:2488,Y:1404 } &&
                    limits.MinTrack is {X:905,Y:590},"maximize uses monitor-relative work offsets and preserves track limits");
                w.Fullscreen(true);
                check(w.frame==new VideoFrame(0,0,2560,1440) && w.Margin==new Thickness(0),
                    "fullscreen covers the entire negative-coordinate monitor");
                w.EscapePlayer(false);
                check(w.frame==offset && w.WindowState==WindowState.Maximized && w.Margin==new Thickness(0),
                    "restoring maximized playback reapplies the taskbar offset without resizing");
                w.Fullscreen(true);
                w.monitor=1;
                w.FullscreenDisplayChanged(1,0x7e,0,0,ref handled);
                w.pending!();
                check(w.frame==maximized && w.last==(0,0,1920,1080,0x34u),
                    "display changes refit both fullscreen shell and canvas");
            }
            finally { Marshal.FreeHGlobal(ptr); }
            w=new MainWindow();
            w.Fullscreen(true);
            w.EscapePlayer(false);
            check(!w.Full && w.WindowState==WindowState.Normal && w.frame==null,"Esc returns a normal window to its three rows");
        }
        internal static void CheckFullscreen(Action<bool,string> check)
        {
            foreach(var state in new[]{WindowState.Normal,WindowState.Maximized})
            {
                var window=new MainWindow{WindowState=state,monitor=state==WindowState.Maximized?2:1};
                window.Fullscreen(true);
                window.Fullscreen(true);
                check(window.WindowState==WindowState.Normal && window.ResizeMode==ResizeMode.NoResize &&
                    window.Margin==new Thickness(0) && window.shellFull && window.Full && window.writes==1 &&
                    window.last==(state==WindowState.Maximized?(-2560,-240,2560,1440,0x34u):(0,0,1920,1080,0x34u)),
                    $"fullscreen uses the original monitor including taskbar pixels, without activation or z-order changes ({state})");
                bool handled=false;
                window.FullscreenDisplayChanged(1,0x02E0,0,0,ref handled);
                window.Fullscreen(false);
                window.pending!();
                check(!handled && window.writes==1 && !window.Full && !window.shellFull &&
                    window.WindowState==state && window.ResizeBorderThickness==new Thickness(6) &&
                    window.MinWidth==905 && window.MinHeight==590 && window.ResizeMode==ResizeMode.CanResize,
                    $"restore placement and ignore late DPI work ({state})");
            }
            CheckWorkArea(check);
            var current=new MainWindow{fail=true};
            current.Fullscreen(true);
            check(!current._full && !current.shellFull && current.MinWidth==905,"failed monitor resize rolls back");
            App.BackgroundCheck=true;
            try {current.Fullscreen(true);check(current.writes==1,"background checks never change the window");}
            finally {App.BackgroundCheck=false;}
            current=new MainWindow();
            current.Fullscreen(true);
            current.QueueFullscreenFit();
            current._leaving=true;
            current.pending!();
            check(current.writes==1,"closing suppresses queued full-screen work");
        }
    }
}
