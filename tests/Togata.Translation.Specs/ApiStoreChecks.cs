using System.Text;
using Togata.App;
using Togata.Translation;

internal static class ApiStoreChecks
{
    internal static void Run()
    {
        if(!OperatingSystem.IsWindows())
        {
            Console.WriteLine("SKIP Windows DPAPI settings on non-Windows");
            return;
        }

        static void Check(bool ok,string message)
        {
            if(!ok)throw new InvalidDataException("API settings: "+message);
        }
        string temporary=Path.GetFullPath(Path.GetTempPath()).TrimEnd(Path.DirectorySeparatorChar,Path.AltDirectorySeparatorChar);
        string root=Path.Combine(temporary,"togata-api-check-"+Guid.NewGuid().ToString("N"));
        if(!string.Equals(Path.GetDirectoryName(root),temporary,StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("Invalid temporary directory");
        Directory.CreateDirectory(root);
        try
        {
            string first=Path.Combine(root,"first"),second=Path.Combine(root,"second");
            Directory.CreateDirectory(first);
            Directory.CreateDirectory(second);
            App.DataPath=first;
            var defaults=TranslationApiStore.Current;
            Check(!defaults.Enabled && !defaults.Speech && defaults.ApiKey=="","default disabled");
            Check(TranslationApiStore.Profiles.Count==0,"default has no saved profiles");
            Check(defaults.Provider==CaptionProvider.Default && defaults.Model==CaptionProvider.Default.DefaultModel &&
                !defaults.CanReuseKey(defaults.Endpoint),"default preset and no credentials");
            foreach(var provider in CaptionProvider.All)
            {
                var preset=new TranslationApiSettings(true,false,provider.Endpoint,provider.Models.Last(),"synthetic");
                Check(preset.Provider==provider && preset.ProviderName==provider.Name &&
                    preset.CanReuseKey(provider.Endpoint+"/chat/completions"),
                    "matching preset retains credentials for another model");
                Check(!preset.CanReuseKey("") && !preset.CanReuseKey(provider.Endpoint+"/other") &&
                    CaptionProvider.All.Where(p=>p!=provider).All(p=>!preset.CanReuseKey(p.Endpoint)),
                    "a key cannot follow a provider or path switch");
            }
            var configured=new TranslationApiSettings(true,false,"https://api.example.org/v1","gpt-4o-mini","SYNTHETIC-KEY-ONLY");
            TranslationApiStore.Save(configured);
            Check(defaults.Revoked.IsCancellationRequested && ReferenceEquals(configured,TranslationApiStore.Current),"changed snapshot");
            var path=Path.Combine(first,"translation-api.dat");
            var encrypted=File.ReadAllBytes(path);
            Check(!Encoding.UTF8.GetString(encrypted).Contains("SYNTHETIC-KEY-ONLY") &&
                !Encoding.UTF8.GetString(encrypted).Contains("api.example.org") &&
                !configured.ToString()!.Contains("SYNTHETIC-KEY-ONLY"),"plaintext exposed");
            App.DataPath=second;
            Check(!TranslationApiStore.Current.Enabled && configured.Revoked.IsCancellationRequested,"path changed");
            App.DataPath=first;
            var loaded=TranslationApiStore.Current;
            Check(loaded.Provider==null && loaded.ProviderName=="api.example.org" &&
                loaded.CanReuseKey("https://api.example.org/v1/") &&
                !loaded.CanReuseKey("https://api.example.org:8443/v1"),"preserve custom service and key scope");
            Check(loaded.Enabled && !loaded.Speech && loaded.ApiKey=="SYNTHETIC-KEY-ONLY" &&
                loaded.Model=="gpt-4o-mini","subtitle-only round trip");
            var speechOnly=new TranslationApiSettings(false,true,loaded.Endpoint,loaded.Model,loaded.ApiKey,loaded.Id,loaded.Name);
            TranslationApiStore.Save(speechOnly);
            Check(loaded.Revoked.IsCancellationRequested && ReferenceEquals(speechOnly,TranslationApiStore.Current),"speech-only saved");
            App.DataPath=second;
            _=TranslationApiStore.Current;
            App.DataPath=first;
            loaded=TranslationApiStore.Current;
            Check(!loaded.Enabled && loaded.Speech && loaded.ApiKey=="SYNTHETIC-KEY-ONLY","speech-only round trip");

            var other=new TranslationApiSettings(true,false,CaptionProvider.All[1].Endpoint,
                CaptionProvider.All[1].DefaultModel,"ANOTHER-SECRET",name:"另一套");
            TranslationApiStore.Save(other);
            Check(TranslationApiStore.Profiles.Count==2 && loaded.Revoked.IsCancellationRequested &&
                ReferenceEquals(other,TranslationApiStore.Current),"save second profile");
            var replay=TranslationApiStore.Profiles.Single(x=>x.Id==loaded.Id);
            Check(!ReferenceEquals(replay,loaded) && !replay.Revoked.IsCancellationRequested &&
                replay.ApiKey==loaded.ApiKey,"old profile must get a usable fresh snapshot");
            TranslationApiStore.Save(replay);
            Check(ReferenceEquals(replay,TranslationApiStore.Current) && !replay.Revoked.IsCancellationRequested &&
                other.Revoked.IsCancellationRequested,"switch profiles and revoke old selection");
            var freshOther=TranslationApiStore.Profiles.Single(x=>x.Id==other.Id);
            Check(!freshOther.Revoked.IsCancellationRequested && !ReferenceEquals(freshOther,other),"other snapshot after switch");
            var third=new TranslationApiSettings(false,true,CaptionProvider.All[2].Endpoint,
                CaptionProvider.All[2].DefaultModel,"THIRD-SECRET",name:"第三套");
            TranslationApiStore.Save(third);
            Check(replay.Revoked.IsCancellationRequested,"third selection did not revoke former current");
            TranslationApiStore.Save(replay);
            replay=TranslationApiStore.Current;
            Check(!replay.Revoked.IsCancellationRequested && replay.Id==loaded.Id &&
                TranslationApiStore.Profiles.Count==3,"stale selection did not recover");
            try
            {
                TranslationApiStore.Save(new(true,false,other.Endpoint,other.Model,other.ApiKey,name:replay.Name));
                throw new InvalidDataException("Duplicate name accepted");
            }
            catch(ArgumentException){}
            try
            {
                TranslationApiStore.Save(new(true,false,other.Endpoint,other.Model,other.ApiKey,name:"名字"+other.ApiKey));
                throw new InvalidDataException("Key exposed in name");
            }
            catch(ArgumentException){}
            try
            {
                TranslationApiStore.Save(new(false,false,other.Endpoint,"model-"+other.ApiKey,other.ApiKey,name:"测试"));
                throw new InvalidDataException("Key exposed in model");
            }
            catch(ArgumentException){}
            Check(ReferenceEquals(TranslationApiStore.Current,replay) && !replay.Revoked.IsCancellationRequested &&
                TranslationApiStore.Profiles.Count==3,"failed save affected profiles");
            TranslationApiStore.Delete(replay.Id);
            Check(replay.Revoked.IsCancellationRequested && !TranslationApiStore.Current.Enabled &&
                !TranslationApiStore.Current.Speech && TranslationApiStore.Profiles.Count==2 &&
                TranslationApiStore.Profiles.All(p=>!p.Revoked.IsCancellationRequested),"delete selected switched to a paid configuration");
            App.DataPath=second;
            _=TranslationApiStore.Current;
            App.DataPath=first;
            Check(!TranslationApiStore.Current.Enabled && !TranslationApiStore.Current.Speech &&
                TranslationApiStore.Profiles.Count==2,"disabled selection not preserved after reload");
            var remaining=TranslationApiStore.Profiles.Single(p=>p.Id==other.Id);
            TranslationApiStore.Delete(remaining.Id);
            Check(remaining.Revoked.IsCancellationRequested && TranslationApiStore.Profiles.Single().Id==third.Id,"delete nonselected");
            App.DataPath=second;
            _=TranslationApiStore.Current;
            App.DataPath=first;
            Check(TranslationApiStore.Profiles.Single().Id==third.Id && !TranslationApiStore.Current.Enabled &&
                !TranslationApiStore.Current.Speech,"delete nonselected while offline lost remaining profile");
            TranslationApiStore.Delete(third.Id);
            TranslationApiStore.Save(loaded);
            loaded=TranslationApiStore.Current;
            Check(!loaded.Revoked.IsCancellationRequested && loaded.Id==speechOnly.Id,"revoked snapshot reused");
            try
            {
                TranslationApiStore.Save(new(false,true,loaded.Endpoint,"bad model",loaded.ApiKey));
                throw new InvalidDataException("Invalid model accepted");
            }
            catch(ArgumentException){}
            Check(ReferenceEquals(loaded,TranslationApiStore.Current) && !loaded.Revoked.IsCancellationRequested,"failed save changed config");
            TranslationApiStore.Clear();
            Check(loaded.Revoked.IsCancellationRequested && !File.Exists(path) && !TranslationApiStore.Current.Enabled &&
                !TranslationApiStore.Current.Speech,"clear did not revoke");
            File.WriteAllBytes(path,[1,2,3]);
            App.DataPath=second;
            _=TranslationApiStore.Current;
            App.DataPath=first;
            Check(!TranslationApiStore.Current.Enabled && !TranslationApiStore.Current.Speech &&
                TranslationApiStore.Current.ApiKey=="","corrupt file did not fail closed");

            string legacy=Path.Combine(root,"legacy");
            Directory.CreateDirectory(legacy);
            string legacyPath=Path.Combine(legacy,"translation-api.dat");
            byte[] oldJson=Encoding.UTF8.GetBytes("""
                {"Enabled":true,"Speech":true,"Endpoint":"https://api.example.org/v1","Model":"gpt-4o-mini","ApiKey":"LEGACY-SECRET"}
                """);
            var protect=typeof(TranslationApiStore).GetMethod("Protect",System.Reflection.BindingFlags.Static |
                System.Reflection.BindingFlags.NonPublic)??throw new MissingMethodException();
            File.WriteAllBytes(legacyPath,(byte[])protect.Invoke(null,[oldJson,false])!);
            App.DataPath=legacy;
            var migrated=TranslationApiStore.Current;
            Check(migrated.Enabled && migrated.Speech && migrated.ApiKey=="LEGACY-SECRET" &&
                migrated.Endpoint=="https://api.example.org/v1" && migrated.Model=="gpt-4o-mini" &&
                TranslationApiStore.Profiles.Single().Id==migrated.Id,"legacy migration lost data");
            byte[] migratedFile=File.ReadAllBytes(legacyPath);
            Check(!Encoding.UTF8.GetString(migratedFile).Contains("LEGACY-SECRET"),"legacy leaked key");
            var migratedJson=(byte[])protect.Invoke(null,[migratedFile,true])!;
            using(var doc=System.Text.Json.JsonDocument.Parse(migratedJson))
                Check(doc.RootElement.GetProperty("Version").GetInt32()==2 &&
                    doc.RootElement.GetProperty("Profiles").GetArrayLength()==1,"legacy was not migrated");
            App.DataPath=second;
            _=TranslationApiStore.Current;
            App.DataPath=legacy;
            Check(TranslationApiStore.Current.Id==migrated.Id && TranslationApiStore.Current.ApiKey=="LEGACY-SECRET",
                "migrated config did not survive reload");

            string bounded=Path.Combine(root,"bounded");
            Directory.CreateDirectory(bounded);
            App.DataPath=bounded;
            for(int i=0;i<20;i++)
                TranslationApiStore.Save(new(false,false,"https://example.invalid/v1","model","","",name:"配置"+i));
            try
            {
                TranslationApiStore.Save(new(false,false,"https://example.invalid/v1","model","","",name:"超限"));
                throw new InvalidDataException("Profile limit not enforced");
            }
            catch(ArgumentException){}
            Check(TranslationApiStore.Profiles.Count==20 && TranslationApiStore.Current.Name=="配置19","profile limit");
            Console.WriteLine("PASS DPAPI multi-profile settings, migration, isolation, snapshot revocation, limits and corruption");
        }
        finally
        {
            Directory.Delete(root,recursive:true);
        }
    }
}

namespace Togata.App
{
    // The linked store only needs its data directory. No real profile is read.
    internal static class App { internal static string DataPath { get; set; }=""; }
}
