using System.Net.Http;

namespace Togata.App;

public partial class MainWindow
{
    private UpdateSection? _updateSection;
    private Task _updateTask=Task.CompletedTask;
    private CancellationTokenSource? _updateCancellation;
    private TogataRelease? _release;
    private string? _preparedDirectory;
    private static readonly Version CurrentVersion=new(typeof(App).Assembly.GetName().Version!.ToString(3));

    private void UpdateCommandClicked(UpdateCommand command)
    {
        if(_leaving || App.BackgroundCheck || _updateSection==null)return;
        if(command==UpdateCommand.Cancel)
        {
            _updateSection.Cancelling();
            _updateCancellation?.Cancel();
            return;
        }
        if(!_updateTask.IsCompleted)return;
        switch(command)
        {
            case UpdateCommand.Check:
                _updateTask=RunUpdateAsync(null);
                break;
            case UpdateCommand.Download when _release!=null:
                _updateTask=RunUpdateAsync(_release);
                break;
            case UpdateCommand.Restart when _preparedDirectory!=null:
                try
                {
                    App.UpdateRestart=WindowsUpdate.Restart(AppContext.BaseDirectory,_preparedDirectory,App.DataPath);
                    Close();
                }
                catch(Exception)
                {
                    App.UpdateRestart=null;
                    _updateSection.Error("新版文件无法访问。请重新检查更新。");
                }
                break;
        }
    }

    private async Task RunUpdateAsync(TogataRelease? download)
    {
        var panel=_updateSection!;
        using var work=_updateCancellation=new CancellationTokenSource();
        var token=work.Token;
        bool active()=>!_leaving && !token.IsCancellationRequested && ReferenceEquals(_updateCancellation,work);
        try
        {
            using var client=new TogataReleases();
            if(download==null)
            {
                panel.Checking();
                _release=await Task.Run(()=>client.CheckAsync(CurrentVersion,token),token);
                token.ThrowIfCancellationRequested();
                if(_release!=null)panel.Available(_release);
                else panel.Current(CurrentVersion);
                return;
            }
            panel.Downloading(download);
            var progress=new Progress<long>(amount=>{ if(active())panel.Progress(amount); });
            void Extracting()=>Dispatcher.InvokeAsync(()=>{ if(active())panel.Extracting(); });
            _preparedDirectory=await Task.Run(()=>WindowsUpdate.PrepareAsync(client,download,
                AppContext.BaseDirectory,progress,Extracting,token),token);
            if(_leaving)return;
            panel.Ready(download.Version);
            if(!panel.IsVisible)Toast("新版已准备好，请在「片源与设置 → 关于」重启更新。");
        }
        catch(OperationCanceledException) when(token.IsCancellationRequested)
        {
            if(_leaving)return;
            if(download!=null)panel.Available(download);
            else panel.Idle("已取消检查。");
        }
        catch(Exception ex)
        {
            App.Log("update "+ex.GetType().Name);
            if(_leaving)return;
            panel.Error(ex switch
            {
                OperationCanceledException => "连接超时，请稍后重试。",
                HttpRequestException => "暂时无法连接 GitHub，请检查网络或稍后重试。",
                UnauthorizedAccessException => "程序所在位置不可写，请将便携版移到有写入权限的目录。",
                InvalidDataException or BadImageFormatException => "发布信息或安装包未通过校验，已停止更新。当前版本仍可使用。",
                IOException => "无法保存更新文件，请检查磁盘空间和目录权限。",
                _ => "无法完成更新。当前版本仍可使用，请稍后重试。"
            });
        }
        finally { _updateCancellation=null; }
    }

    private void FinishUpdate(string previous)
    {
        try
        {
            bool redirected=WindowsUpdate.RedirectShortcut(AppContext.BaseDirectory,previous,
                Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory));
            Toast($"已更新到 {CurrentVersion}"+(redirected?"，桌面快捷方式已同步。":"。"));
        }
        catch(Exception ex)
        {
            App.Log("update shortcut "+ex.GetType().Name);
            Toast("新版已启动，但桌面快捷方式未能同步。");
        }
    }
}
