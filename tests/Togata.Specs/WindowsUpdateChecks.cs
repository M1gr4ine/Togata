using System.IO.Compression;
using System.Text.Json;
using Togata.Core;

internal static class WindowsUpdateChecks
{
    public static void Run(Action<bool,string> check)
    {
        string root=Path.Combine(Path.GetTempPath(),"togata-update-spec-"+Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            // Validate the restart contract without executing a downloaded app.
            var old=Directory.CreateDirectory(Path.Combine(root,"old version")).FullName;
            var next=Directory.CreateDirectory(Path.Combine(root,"new version")).FullName;
            var profile=Path.Combine(root,"我的 资料");
            File.WriteAllText(Path.Combine(next,"Togata.exe"),"fixture");
            File.WriteAllText(Path.Combine(next,"Togata.dll"),"fixture");
            var info=Togata.App.WindowsUpdate.Restart(old+Path.DirectorySeparatorChar,next,profile);
            check(!info.UseShellExecute && info.FileName==Path.Combine(next,"Togata.exe") && info.WorkingDirectory==next &&
                info.ArgumentList.SequenceEqual(["--profile",profile,"--updated-from","old version"]),
                "update restarts the new sibling with the existing profile as a single argument");
            bool rejected=false;
            try { Togata.App.WindowsUpdate.Restart(old,root,profile); } catch(IOException) {rejected=true;}
            check(rejected,"update rejects restarting outside the sibling directory");
            if(OperatingSystem.IsWindows())
                check(!Togata.App.WindowsUpdate.RedirectShortcut(next,"..",root) && !File.Exists(Path.Combine(root,"Togata.lnk")),
                    "update rejects an invalid previous folder and never creates an unrelated shortcut");

            int number=0;
            void Reject(string label, params (string name,int attributes)[] entries)
            {
                string zip=Path.Combine(root,"case"+number+".zip"), dest=Path.Combine(root,"result"+number++);
                using(var archive=ZipFile.Open(zip,ZipArchiveMode.Create))
                    foreach(var (name,attrs) in entries)
                    {
                        var entry=archive.CreateEntry(name);entry.ExternalAttributes=attrs;
                        using var writer=new StreamWriter(entry.Open());writer.Write("fixture");
                    }
                bool failed=false;
                try { WindowsUpdatePackage.Extract(zip,dest,new Version(1,11,1),CancellationToken.None); }
                catch(Exception e) when(e is InvalidDataException or IOException or JsonException or BadImageFormatException) {failed=true;}
                check(failed && !Directory.Exists(dest),label);
            }
            const int file=unchecked((int)0x81A40000);
            Reject("update rejects traversal",("Togata/../escape.txt",file));
            Reject("update rejects absolute names",("/Togata/x",file));
            Reject("update rejects alternate streams",("Togata/content/file.txt:stream",file));
            Reject("update rejects Windows device names",("Togata/content/COM1.txt",file));
            Reject("update rejects trailing dot",("Togata/content/name.",file));
            Reject("update rejects symlinks",("Togata/content/link.txt",unchecked((int)0xA1FF0000)));
            Reject("update rejects case-insensitive duplicates",("Togata/content/x.txt",file),("Togata/CONTENT/X.TXT",file));
            Reject("update rejects file and directory collision",("Togata/content/x",file),("Togata/content/x/a.txt",file));
            Reject("update rejects unrelated roots",("other/Togata.exe",file));
            Reject("update rejects incomplete package",("Togata/Togata.exe",file));

            string plausible=Path.Combine(root,"plausible.zip");
            string[] required=[
                "Togata.exe","Togata.dll","Togata.deps.json","Togata.runtimeconfig.json","Togata.Core.dll",
                "Togata.Playback.dll","Togata.Streaming.dll","libmpv-2.dll","hostfxr.dll","hostpolicy.dll","coreclr.dll",
                "content/CREDITS.md","content/CATALOG-CREDITS.md","content/films.json","content/sources.json","content/fonts/OFL.txt",
                "licenses/Togata-MIT.txt","translation/enzh/config.txt","translation/enzh/lex.50.50.enzh.s2t.bin",
                "translation/enzh/model.enzh.intgemm.alphas.bin","translation/enzh/srcvocab.enzh.spm","translation/enzh/trgvocab.enzh.spm",
                "speech/ggml-small-q5_1.bin","runtimes/win-x64/ggml-base-whisper.dll","runtimes/win-x64/ggml-cpu-whisper.dll",
                "runtimes/win-x64/ggml-whisper.dll","runtimes/win-x64/whisper.dll"];
            using(var zip=ZipFile.Open(plausible,ZipArchiveMode.Create))
                foreach(string name in required)
                {
                    var entry=zip.CreateEntry("Togata/"+name);entry.ExternalAttributes=file;
                    using var output=entry.Open();
                    if(name=="Togata.dll") {using var assembly=File.OpenRead(typeof(WindowsUpdateChecks).Assembly.Location);assembly.CopyTo(output);}
                    else using(var writer=new StreamWriter(output))
                        writer.Write(name=="Togata.deps.json"?
                            """{"runtimeTarget":{"name":".NETCoreApp,Version=v10.0/win-x64"},"targets":{".NETCoreApp,Version=v10.0/win-x64":{"Togata/1.11.1":{"runtime":{"Togata.dll":{},"Togata.Playback.dll":{},"Togata.Streaming.dll":{}}}}}}""":"x");
                }
            string existing=Path.Combine(root,"existing");Directory.CreateDirectory(existing);
            File.WriteAllText(Path.Combine(existing,"keep.txt"),"keep");
            bool refusedExisting=false;
            try{WindowsUpdatePackage.Extract(plausible,existing,new Version(1,11,1),CancellationToken.None);}
            catch(IOException){refusedExisting=true;}
            check(refusedExisting && File.ReadAllText(Path.Combine(existing,"keep.txt"))=="keep",
                "update refuses existing destination and preserves its contents");
            string invalidAssembly=Path.Combine(root,"invalid-assembly");bool refusedAssembly=false;
            try{WindowsUpdatePackage.Extract(plausible,invalidAssembly,new Version(1,11,1),CancellationToken.None);}
            catch(InvalidDataException){refusedAssembly=true;}
            check(refusedAssembly && !Directory.Exists(invalidAssembly),"update cleans extracted files when assembly identity or version is wrong");
            string wrongVersion=Path.Combine(root,"wrong-version");bool refusedVersion=false;
            try{WindowsUpdatePackage.Extract(plausible,wrongVersion,new Version(1,11,2),CancellationToken.None);}
            catch(InvalidDataException){refusedVersion=true;}
            check(refusedVersion && !Directory.Exists(wrongVersion),"update rejects mismatched release version");

            string missing=Path.Combine(root,"missing.zip"), cancelled=Path.Combine(root,"cancelled");
            using(var archive=ZipFile.Open(missing,ZipArchiveMode.Create))
            {var entry=archive.CreateEntry("Togata/a");entry.ExternalAttributes=file;using var writer=new StreamWriter(entry.Open());writer.Write("x");}
            using var cancellation=new CancellationTokenSource();cancellation.Cancel();
            bool canceled=false;
            try{WindowsUpdatePackage.Extract(missing,cancelled,new Version(1,11,1),cancellation.Token);}
            catch(OperationCanceledException){canceled=true;}
            check(canceled && !Directory.Exists(cancelled),"update cancellation leaves no temporary directory");
        }
        finally {Directory.Delete(root,true);}
    }
}
