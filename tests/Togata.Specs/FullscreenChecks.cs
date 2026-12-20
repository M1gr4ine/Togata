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
        private readonly record struct Thickness(int Edge);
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
        private void StateUpdated(object? sender,EventArgs args)=>Margin=new(WindowState==WindowState.Maximized?7:0);
        private void Toast(string message) { }
        private bool shellFull,fail;
        private int writes;
        private Placement saved;
        private (int X,int Y,int W,int H,uint Flags) last;
        private nint MonitorFromWindow(nint hwnd,uint flags)=>WindowState==WindowState.Maximized?2:1;
        private bool GetWindowPlacement(nint hwnd,ref Placement p)
        {
            p.Normal=new PixelRect{Left=300,Top=91,Right=1620,Bottom=941};
            p.Show=(int)WindowState;
            saved=p;
            return p.Size==44;
        }
        private bool SetWindowPlacement(nint hwnd,in Placement p)
        {
            if(!p.Equals(saved))throw new Exception("lost native restore position");
            WindowState=(WindowState)p.Show;
            return true;
        }
        private void MarkFullscreen(nint hwnd,bool full)=>shellFull=full;
        private static bool GetMonitorInfo(nint monitor,ref MonitorInfo info)
        {
            info.Screen=monitor==2?new PixelRect{Left=-2560,Top=-240,Right=0,Bottom=1200}:
                new PixelRect{Right=1920,Bottom=1080};
            info.Work=info.Screen;
            info.Work.Bottom-=52;
            return info.Size==40;
        }
        private bool SetWindowPos(nint hwnd,nint after,int x,int y,int w,int h,uint flags)
        {
            writes++;
            last=(x,y,w,h,flags);
            return !fail;
        }
        internal static void CheckFullscreen(Action<bool,string> check)
        {
            foreach(var state in new[]{WindowState.Normal,WindowState.Maximized})
            {
                var window=new MainWindow{WindowState=state};
                window.Fullscreen(true);
                window.Fullscreen(true);
                check(window.WindowState==WindowState.Normal && window.ResizeMode==ResizeMode.NoResize &&
                    window.Margin.Edge==0 && window.shellFull && window.Full && window.writes==1 &&
                    window.last==(state==WindowState.Maximized?(-2560,-240,2560,1440,0x34u):(0,0,1920,1080,0x34u)),
                    $"fullscreen uses the original monitor including taskbar pixels, without activation or z-order changes ({state})");
                bool handled=false;
                window.FullscreenDisplayChanged(1,0x02E0,0,0,ref handled);
                window.Fullscreen(false);
                window.pending!();
                check(!handled && window.writes==1 && !window.Full && !window.shellFull &&
                    window.WindowState==state && window.ResizeBorderThickness.Edge==6 &&
                    window.MinWidth==905 && window.MinHeight==590 && window.ResizeMode==ResizeMode.CanResize,
                    $"restore placement and ignore late DPI work ({state})");
            }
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
