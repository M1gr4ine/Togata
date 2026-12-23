using System.Windows.Automation;

namespace Togata.App;

internal enum UpdateCommand { Check, Download, Cancel, Restart }

// Keep one panel when navigating between settings pages. Progress updates
// change only the bar and counter, leaving focus and the scroll offset alone.
internal sealed class UpdateSection : Border
{
    private readonly TextBlock _title=new(){FontSize=15.5,FontWeight=FontWeights.Medium};
    private readonly TextBlock _detail=new(){TextWrapping=TextWrapping.Wrap,LineHeight=22,Margin=new(0,5,0,0)};
    private readonly TextBlock _notes=new(){TextWrapping=TextWrapping.Wrap,LineHeight=22,Margin=new(0,10,0,0)};
    private readonly Button _action=new(){VerticalAlignment=VerticalAlignment.Top,Width=116,Height=42,Padding=new(12,0,12,0)};
    private readonly ProgressBar _bar=new(){Height=4,Minimum=0,Maximum=1,Margin=new(0,14,0,2),BorderThickness=new(0)};
    private UpdateCommand _primary;
    private long _size;

    internal UpdateSection(Action<UpdateCommand> command)
    {
        BorderThickness=new(0,1,0,0);
        SetResourceReference(BorderBrushProperty,"Line");
        Padding=new(0,16,0,16);
        var row=new DockPanel();
        DockPanel.SetDock(_action,Dock.Right);
        row.Children.Add(_action);
        row.Children.Add(new StackPanel {Margin=new(0,0,24,0),Children={_title,_detail}});
        Child=new StackPanel {Children={row,_bar,_notes}};
        _detail.SetResourceReference(StyleProperty,"Small");
        _notes.SetResourceReference(StyleProperty,"Small");
        _bar.SetResourceReference(BackgroundProperty,"Line");
        _bar.SetResourceReference(ProgressBar.ForegroundProperty,"Accent");
        AutomationProperties.SetName(_bar,"更新下载进度");
        AutomationProperties.SetLiveSetting(_title,AutomationLiveSetting.Polite);
        _action.Click+=(_,_)=>command(_primary);
        Idle();
    }

    private void Display(string title,string detail,UpdateCommand command,string label,bool strong=false)
    {
        _title.Text=title;
        _detail.Text=detail;
        _primary=command;
        _action.IsEnabled=true;
        _action.Content=label;
        _action.SetResourceReference(StyleProperty,strong?"Strong":"Secondary");
        _notes.Visibility=_bar.Visibility=Visibility.Collapsed;
    }

    internal void Idle(string hint="从 GitHub 获取最新稳定版。") =>
        Display("软件更新",hint,UpdateCommand.Check,"检查更新");
    internal void Checking() =>
        Display("正在检查更新","正在获取最新稳定版信息…",UpdateCommand.Cancel,"取消");
    internal void Current(Version version) =>
        Display("已是最新版本",$"当前版本 {version}  ·  {DateTime.Now:HH:mm} 已检查",UpdateCommand.Check,"检查更新");
    internal void Error(string message) =>
        Display("更新未完成",message,UpdateCommand.Check,"检查更新");
    internal void Available(TogataRelease release)
    {
        Display($"发现新版本 {release.Version}",$"Windows x64  ·  {MiB(release.Size)} MiB",
            UpdateCommand.Download,"更新",true);
        string notes=release.Notes.Trim();
        if(notes.Length==0)return;
        // Release text is untrusted. Render a short plain-text excerpt only.
        _notes.Text=string.Join("\n",notes.Split('\n').Select(l=>l.Trim().TrimStart('#',' '))
            .Where(l=>l.Length>0).Take(4).Select(l=>l.Length>110?l[..110]+"…":l));
        _notes.Visibility=Visibility.Visible;
    }
    private static string MiB(long size)=>(size/(1024d*1024)).ToString("0.0");
    internal void Downloading(TogataRelease release)
    {
        Display($"正在下载 {release.Version}","",UpdateCommand.Cancel,"取消下载");
        _size=release.Size;
        _bar.Visibility=Visibility.Visible;
        Progress(0);
    }
    internal void Progress(long bytes)
    {
        if(_bar.Visibility!=Visibility.Visible || _size<=0)return;
        double ratio=Math.Clamp((double)bytes/_size,0,1);
        _bar.Value=ratio;
        _detail.Text=$"{MiB(bytes)} / {MiB(_size)} MiB    {Math.Floor(ratio*100)}%";
    }
    internal void Extracting() =>
        Display("正在准备新版","已核对安装包，正在解压文件。",UpdateCommand.Cancel,"取消");
    internal void Cancelling()
    {
        _action.IsEnabled=false;
        _action.Content="正在取消…";
    }
    internal void Ready(Version version) =>
        Display($"新版 {version} 已就绪","重启后会保留观看记录和设置，并同步桌面快捷方式。",
            UpdateCommand.Restart,"重启并更新",true);
}
