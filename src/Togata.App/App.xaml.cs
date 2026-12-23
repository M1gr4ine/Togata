global using System.IO;
global using System.Net.Http;
global using System.Windows;
global using System.Windows.Controls;
global using System.Windows.Input;
global using System.Windows.Media;
global using System.Windows.Threading;
global using Togata.Core;
using System.Diagnostics;
using System.Text;

namespace Togata.App;

internal static class Bootstrap
{
    [STAThread]
    public static int Main(string[] args)
    {
        // The isolated subtitle worker must not construct even a hidden WPF
        // application, a mutex, or open the user's media library.
        if (args is [Speech.SpeechWorker.Argument, var language]) return Speech.SpeechWorker.Run(language);
        if (args is [Translation.Worker.Argument]) return Translation.Worker.Run();
        var app=new App();
        app.InitializeComponent();
        return app.Run();
    }
}

public partial class App : Application
{
    internal static string? PreviousBuild { get; private set; }
    internal static ProcessStartInfo? UpdateRestart { get; set; }
    private Mutex? _instance;
    private bool _owned;
    public static readonly Stopwatch Lifetime = Stopwatch.StartNew();
    public static string DataPath { get; private set; } = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Togata");
    public static string ContentPath => Path.Combine(AppContext.BaseDirectory, "content");
    public static bool Diagnostics { get; private set; }
    public static bool BackgroundCheck { get; private set; }
    static readonly object LogGate = new();

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        var args = new List<string>(e.Args);
        Diagnostics = args.Remove("--diagnostics");
        bool background = args.Remove("--background-check");
        if (background && (!Diagnostics || args.Count!=2 || args[0]!="--profile" ||
            !Path.IsPathFullyQualified(args[1]) || Path.GetFullPath(args[1]).Equals(DataPath,StringComparison.OrdinalIgnoreCase)))
        { Shutdown(2); return; }
        BackgroundCheck=background;
        if (args.Count >= 2 && args[0] == "--profile" && Path.IsPathFullyQualified(args[1]))
        {
            DataPath = Path.GetFullPath(args[1]);
            args.RemoveRange(0,2);
        }
        try
        {
            if(!background && args is ["--updated-from",var previous])
            {
                PreviousBuild=previous;
                args.Clear();
            }
            _instance = new Mutex(false, @"Local\Togata-" + Links.Hash(DataPath.ToUpperInvariant()));
            try { _owned = _instance.WaitOne(0); } catch (AbandonedMutexException) { _owned = true; }
            if (!_owned)
            {
                if (!BackgroundCheck) MessageBox.Show("Togata 已经开着了。可把电影文件拖进已打开的窗口。","Togata");
                Shutdown();
                return;
            }
            Directory.CreateDirectory(DataPath);
            Log("start");
            var window = new MainWindow();
            MainWindow = window;
            window.Show();
            if (args.Count > 0) window.OpenArgument(args[0]);
        }
        catch (Exception ex)
        {
            Log("startup error " + ex.GetType().Name + " " + ex.StackTrace);
            if (!BackgroundCheck) MessageBox.Show("无法启动 Togata。\n" + ex.GetBaseException().Message, "Togata", MessageBoxButton.OK, MessageBoxImage.Error);
            Shutdown(1);
        }
    }

    public static void Log(string message)
    {
        if (!Diagnostics) return;
        try
        {
            lock (LogGate)
                File.AppendAllText(Path.Combine(DataPath,"timing.log"), $"{Lifetime.Elapsed.TotalMilliseconds:0.0}ms {message}{Environment.NewLine}", Encoding.UTF8);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Debug.WriteLine(e.Message); }
    }

    protected override void OnExit(ExitEventArgs e)
    {
        if (_owned) _instance?.ReleaseMutex();
        _instance?.Dispose();
        base.OnExit(e);
        // The new process uses the same profile and must be able to acquire
        // its single-instance mutex. Only an explicit restart sets this field.
        if(e.ApplicationExitCode==0 && UpdateRestart is {} start)
        {
            try { Process.Start(start)?.Dispose(); }
            catch(Exception ex)
            {
                MessageBox.Show($"未能自动打开新版。旧版仍然可用。\n新版位置为 {start.FileName}\n{ex.Message}",
                    "Togata 软件更新",MessageBoxButton.OK,MessageBoxImage.Warning);
            }
        }
    }
}
