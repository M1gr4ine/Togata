using System.Diagnostics;
using System.Runtime.Versioning;
using Togata.Core;

namespace Togata.App;

internal static class WindowsUpdate
{
    // Install next to the running copy. No open DLL, model or user file is
    // replaced, and a failed update never requires an old copy to be restored.
    internal static async Task<string> PrepareAsync(TogataReleases client,TogataRelease release,
        string currentDirectory,IProgress<long> progress,Action extracting,CancellationToken token)
    {
        var parent=new DirectoryInfo(currentDirectory).Parent
            ?? throw new IOException("更新需要可写的上级目录。");
        if(parent.Attributes.HasFlag(FileAttributes.ReparsePoint))
            throw new IOException("更新目录不能是链接。");
        var destination=Path.Combine(parent.FullName,"Togata-"+release.Version.ToString(3));
        var suffix=Guid.NewGuid().ToString("N");
        if(Directory.Exists(destination) || File.Exists(destination))destination+="-"+suffix[..8];
        string archive=Path.Combine(parent.FullName,".togata-"+suffix+".zip");
        await client.DownloadAsync(release,archive,progress,token).ConfigureAwait(false);
        try
        {
            token.ThrowIfCancellationRequested();
            extracting();
            WindowsUpdatePackage.Extract(archive,destination,release.Version,token);
            return destination;
        }
        finally
        {
            try { File.Delete(archive); }
            catch(Exception ex) when(ex is IOException or UnauthorizedAccessException) { Debug.WriteLine(ex.Message); }
        }
    }

    internal static ProcessStartInfo Restart(string currentDirectory,string destination,string profile)
    {
        var old=new DirectoryInfo(currentDirectory);
        var next=new DirectoryInfo(destination);
        string path=Path.Combine(next.FullName,"Togata.exe");
        if(old.Parent==null || !string.Equals(old.Parent.FullName,next.Parent?.FullName,StringComparison.OrdinalIgnoreCase)
            || string.Equals(Path.TrimEndingDirectorySeparator(old.FullName),Path.TrimEndingDirectorySeparator(next.FullName),StringComparison.OrdinalIgnoreCase)
            || next.Attributes.HasFlag(FileAttributes.ReparsePoint) || !File.Exists(path) ||
            File.GetAttributes(path).HasFlag(FileAttributes.ReparsePoint) || !File.Exists(Path.Combine(next.FullName,"Togata.dll")))
            throw new IOException("新版文件已移动或不完整。");
        var info=new ProcessStartInfo(path){WorkingDirectory=next.FullName,UseShellExecute=false};
        info.ArgumentList.Add("--profile");
        info.ArgumentList.Add(profile);
        info.ArgumentList.Add("--updated-from");
        info.ArgumentList.Add(old.Name);
        return info;
    }

    // Called by the *new* copy at first idle. Only retarget the user's
    // existing shortcut to the exact sibling that initiated this upgrade.
    [SupportedOSPlatform("windows")]
    internal static bool RedirectShortcut(string currentDirectory,string previousName,string desktop)
    {
        var current=new DirectoryInfo(currentDirectory);
        if(current.Parent==null || string.IsNullOrWhiteSpace(desktop) || string.IsNullOrWhiteSpace(previousName) ||
            previousName is "." or ".." || previousName.IndexOfAny(Path.GetInvalidFileNameChars())>=0 ||
            !string.Equals(previousName,previousName.TrimEnd(' ','.'),StringComparison.Ordinal))return false;
        var previous=Path.Combine(current.Parent.FullName,previousName,"Togata.exe");
        var target=Path.Combine(current.FullName,"Togata.exe");
        var path=Path.Combine(desktop,"Togata.lnk");
        if(!File.Exists(path) || !File.Exists(previous) || !File.Exists(target) ||
            File.GetAttributes(path).HasFlag(FileAttributes.ReparsePoint))return false;
        dynamic shell=Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell",true)!)!;
        dynamic shortcut=shell.CreateShortcut(path);
        if(!string.Equals((string)shortcut.TargetPath,previous,StringComparison.OrdinalIgnoreCase))return false;
        shortcut.TargetPath=target;
        shortcut.WorkingDirectory=current.FullName;
        shortcut.IconLocation=target+",0";
        shortcut.Save();
        dynamic saved=shell.CreateShortcut(path);
        if(!string.Equals((string)saved.TargetPath,target,StringComparison.OrdinalIgnoreCase) ||
            !string.Equals(Path.TrimEndingDirectorySeparator((string)saved.WorkingDirectory),Path.TrimEndingDirectorySeparator(current.FullName),StringComparison.OrdinalIgnoreCase) ||
            !string.Equals((string)saved.IconLocation,target+",0",StringComparison.OrdinalIgnoreCase))
            throw new IOException("桌面快捷方式未保存。");
        return true;
    }
}
