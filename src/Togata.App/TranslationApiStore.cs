using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Togata.Translation;

namespace Togata.App;

// This configuration is kept outside the movie profile and is encrypted as a
// unit for the current Windows account. It is never included in profile exports.
internal sealed class TranslationApiSettings
{
    private readonly CancellationTokenSource revoked=new();
    public bool Enabled { get; }
    public bool Speech { get; }
    public string Endpoint { get; }
    public string Model { get; }
    public string ApiKey { get; }
    public string Id { get; }
    public string Name { get; }
    public CaptionProvider? Provider=>CaptionProvider.Find(Endpoint);
    public string ProviderName=>Provider?.Name ??
        (Uri.TryCreate(Endpoint,UriKind.Absolute,out var uri) && uri.IdnHost.Length>0?uri.IdnHost:"自定义");
    public bool CanReuseKey(string address)
    {
        if(ApiKey.Length==0)return false;
        try {return CaptionApi.ResolveEndpoint(Endpoint).AbsoluteUri==CaptionApi.ResolveEndpoint(address).AbsoluteUri;}
        catch(ArgumentException){return false;}
    }
    internal CancellationToken Revoked=>revoked.Token;
    internal void Revoke()=>_=revoked.CancelAsync();

    public TranslationApiSettings(bool enabled,bool speech,string endpoint,string model,string apiKey,string id="",string name="")
    {
        Enabled=enabled;Speech=speech;Endpoint=endpoint;Model=model;ApiKey=apiKey;
        Id=string.IsNullOrWhiteSpace(id)?Guid.NewGuid().ToString("N"):id;
        Name=string.IsNullOrWhiteSpace(name)?(CaptionProvider.Find(endpoint)?.Name??"自定义")+" · "+model:name.Trim();
    }

    internal TranslationApiSettings Fresh()=>new(Enabled,Speech,Endpoint,Model,ApiKey,Id,Name);
}

internal static class TranslationApiStore
{
    private static readonly object Gate=new();
    private static string? loadedPath;
    private static TranslationApiSettings? current;
    private static List<TranslationApiSettings> profiles=[];
    private const int Limit=20,ByteLimit=1024*1024;
    private static TranslationApiSettings Default()=>new(false,false,CaptionProvider.Default.Endpoint,CaptionProvider.Default.DefaultModel,"");
    private static string FilePath=>Path.Combine(App.DataPath,"translation-api.dat");

    // A stable object lets an active player detect configuration changes.
    internal static TranslationApiSettings Current
    {
        get
        {
            lock(Gate)
            {
                var path=FilePath;
                if(current==null || !string.Equals(path,loadedPath,StringComparison.OrdinalIgnoreCase))
                {
                    current?.Revoke();
                    foreach(var item in profiles)item.Revoke();
                    var state=Read(path);
                    profiles=state.Profiles;
                    current=state.Current;
                    loadedPath=path;
                }
                return current;
            }
        }
    }

    internal static IReadOnlyList<TranslationApiSettings> Profiles
    {
        get
        {
            lock(Gate)
            {
                _=Current;
                return Array.AsReadOnly(profiles.ToArray());
            }
        }
    }

    internal static void Save(TranslationApiSettings value)
    {
        ArgumentNullException.ThrowIfNull(value);
        Validate(value);
        lock(Gate)
        {
            var old=Current;
            // A menu may still hold an older snapshot of a profile that was
            // updated while the menu was open. Prefer its latest saved value.
            if(value.Revoked.IsCancellationRequested)
                value=profiles.FirstOrDefault(x=>x.Id==value.Id)??value.Fresh();
            var next=profiles.ToList();
            int index=next.FindIndex(x=>x.Id==value.Id);
            if(index<0 && next.Count>=Limit)throw new ArgumentException("最多保存 20 套翻译配置。");
            if(next.Any(x=>x.Id!=value.Id && x.Name.Equals(value.Name,StringComparison.OrdinalIgnoreCase)))
                throw new ArgumentException("翻译配置名称已存在。");
            var replaced=index>=0?next[index]:null;
            if(index<0)next.Add(value);else next[index]=value;
            if(!ReferenceEquals(old,value) && old.Id!=value.Id)
            {
                int oldIndex=next.FindIndex(x=>x.Id==old.Id && ReferenceEquals(x,old));
                if(oldIndex>=0)next[oldIndex]=old.Fresh();
            }
            Write(FilePath,next,value.Id);
            profiles=next;
            current=value;
            loadedPath=FilePath;
            if(!ReferenceEquals(old,value))old.Revoke();
            if(replaced!=null && !ReferenceEquals(replaced,value) && !ReferenceEquals(replaced,old))replaced.Revoke();
        }
    }

    internal static void Delete(string id)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(id);
        lock(Gate)
        {
            var old=Current;
            int index=profiles.FindIndex(x=>x.Id==id);
            if(index<0)return;
            var removed=profiles[index];
            var next=profiles.ToList();
            next.RemoveAt(index);
            bool selected=old.Id==id;
            string keep=selected || !next.Any(x=>x.Id==old.Id)?"":old.Id;
            Write(FilePath,next,keep);
            profiles=next;
            if(selected)current=Default();
            removed.Revoke();
            if(selected && !ReferenceEquals(old,removed))old.Revoke();
        }
    }

    internal static void Clear()
    {
        lock(Gate)
        {
            var old=Current;
            string path=FilePath;
            if(File.Exists(path))File.Delete(path);
            foreach(var item in profiles)item.Revoke();
            profiles=[];
            current=Default();
            loadedPath=path;
            old.Revoke();
        }
    }

    private sealed class Stored
    {
        public bool Enabled { get; set; }
        public bool Speech { get; set; }
        public string Endpoint { get; set; }="";
        public string Model { get; set; }="";
        public string ApiKey { get; set; }="";
        public string Id { get; set; }="";
        public string Name { get; set; }="";
    }

    private sealed class StoredProfiles
    {
        public int Version { get; set; }=2;
        public string CurrentId { get; set; }="";
        public List<Stored> Profiles { get; set; }=[];
    }

    private static void Validate(TranslationApiSettings value)
    {
        if(value.Endpoint is not {Length:>0 and <=2048} || value.Model is not {Length:>0 and <=200} ||
            value.ApiKey is not {Length:<=4096} || value.Id is not {Length:>0 and <=128} ||
            value.Name is not {Length:>0 and <=120} || value.Name.Any(char.IsControl) ||
            value.ApiKey.Any(char.IsControl) || value.Model.Any(char.IsControl) ||
            value.Id.Any(c=>!char.IsAsciiLetterOrDigit(c) && c is not ('-' or '_')) ||
            value.Enabled && string.IsNullOrWhiteSpace(value.ApiKey) ||
            value.Name==value.ApiKey || value.Model==value.ApiKey ||
            value.ApiKey.Length>=8 && (value.Name.Contains(value.ApiKey,StringComparison.OrdinalIgnoreCase) ||
                value.Model.Contains(value.ApiKey,StringComparison.Ordinal)))
            throw new ArgumentException("翻译配置不完整或名称无效。");
        _=CaptionApi.ResolveEndpoint(value.Endpoint);
        if(value.Enabled || value.Speech)using(new CaptionApi(value.Endpoint,value.Model,value.ApiKey)){}
    }

    private static void Write(string path,IReadOnlyList<TranslationApiSettings> items,string selected)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        string temp=path+"."+Guid.NewGuid().ToString("N")+".tmp";
        byte[] plain=JsonSerializer.SerializeToUtf8Bytes(new StoredProfiles
        {
            CurrentId=selected,
            Profiles=items.Select(value=>new Stored
            {
                Enabled=value.Enabled,Speech=value.Speech,Endpoint=value.Endpoint,Model=value.Model,
                ApiKey=value.ApiKey,Id=value.Id,Name=value.Name
            }).ToList()
        });
        try
        {
            byte[] encrypted=Protect(plain,false);
            using(var stream=new FileStream(temp,FileMode.CreateNew,FileAccess.Write,FileShare.None))
            {
                stream.Write(encrypted);
                stream.Flush(true);
            }
            File.Move(temp,path,true);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(plain);
            if(File.Exists(temp))File.Delete(temp);
        }
    }

    private static (List<TranslationApiSettings> Profiles,TranslationApiSettings Current) Read(string path)
    {
        try
        {
            if(!File.Exists(path))return ([],Default());
            var entries=new List<TranslationApiSettings>();
            string selected="";
            bool legacy=false;
            using(var input=new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.Read))
            {
                if(input.Length is <1 or >ByteLimit)return ([],Default());
                byte[] encrypted=new byte[(int)input.Length];
                input.ReadExactly(encrypted);
                byte[] plain=Protect(encrypted,true);
                try
                {
                    using var json=JsonDocument.Parse(plain);
                    if(json.RootElement.ValueKind!=JsonValueKind.Object)return ([],Default());
                    if(json.RootElement.TryGetProperty("Version",out _) || json.RootElement.TryGetProperty("Profiles",out _))
                    {
                        var stored=JsonSerializer.Deserialize<StoredProfiles>(plain);
                        if(stored is not {Version:2,Profiles:not null,CurrentId:not null} || stored.Profiles.Count>Limit)
                            return ([],Default());
                        foreach(var item in stored.Profiles)
                        {
                            if(item==null || string.IsNullOrWhiteSpace(item.Id) || string.IsNullOrWhiteSpace(item.Name))
                                return ([],Default());
                            var entry=new TranslationApiSettings(item.Enabled,item.Speech,item.Endpoint,item.Model,item.ApiKey,item.Id,item.Name);
                            Validate(entry);
                            if(entries.Any(x=>x.Id==entry.Id || x.Name.Equals(entry.Name,StringComparison.OrdinalIgnoreCase)))
                                return ([],Default());
                            entries.Add(entry);
                        }
                        selected=stored.CurrentId;
                        if(selected.Length>0 && !entries.Any(x=>x.Id==selected))return ([],Default());
                    }
                    else
                    {
                        var item=JsonSerializer.Deserialize<Stored>(plain);
                        if(item==null)return ([],Default());
                        var entry=new TranslationApiSettings(item.Enabled,item.Speech,item.Endpoint,item.Model,item.ApiKey);
                        Validate(entry);
                        entries.Add(entry);
                        selected=entry.Id;
                        legacy=true;
                    }
                }
                finally {CryptographicOperations.ZeroMemory(plain);}
            }
            if(legacy)
            {
                // Keep the readable original if migration fails. The current
                // playback can still use the decrypted setting.
                try {Write(path,entries,selected);}
                catch(Exception e) when(e is IOException or UnauthorizedAccessException or
                    CryptographicException or Win32Exception or System.Security.SecurityException or NotSupportedException){}
            }
            return (entries,entries.FirstOrDefault(x=>x.Id==selected)??Default());
        }
        catch(Exception e) when(e is IOException or UnauthorizedAccessException or
            JsonException or CryptographicException or ArgumentException or Win32Exception or
            System.Security.SecurityException or NotSupportedException)
        {
            // A corrupt or unprotectable setting never enables network use.
            return ([],Default());
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Blob { internal int Length; internal IntPtr Data; }

    [DllImport("crypt32.dll",SetLastError=true,CharSet=CharSet.Unicode)]
    [return:MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptProtectData(ref Blob input,string? description,IntPtr entropy,IntPtr reserved,
        IntPtr prompt,int flags,out Blob output);
    [DllImport("crypt32.dll",SetLastError=true,CharSet=CharSet.Unicode)]
    [return:MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptUnprotectData(ref Blob input,IntPtr description,IntPtr entropy,IntPtr reserved,
        IntPtr prompt,int flags,out Blob output);
    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr allocation);

    private static byte[] Protect(byte[] data,bool decrypt)
    {
        if(!OperatingSystem.IsWindows())throw new PlatformNotSupportedException();
        var input=new Blob{Length=data.Length,Data=Marshal.AllocHGlobal(data.Length)};
        Blob output=default;
        try
        {
            Marshal.Copy(data,0,input.Data,data.Length);
            // CRYPTPROTECT_UI_FORBIDDEN makes this safe in a background process.
            bool ok=decrypt
                ? CryptUnprotectData(ref input,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero,1,out output)
                : CryptProtectData(ref input,null,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero,1,out output);
            if(!ok)throw new Win32Exception(Marshal.GetLastWin32Error());
            if(output.Length is <1 or >ByteLimit)throw new CryptographicException();
            var result=new byte[output.Length];
            Marshal.Copy(output.Data,result,0,result.Length);
            return result;
        }
        finally
        {
            if(input.Data!=IntPtr.Zero)
            {
                Marshal.Copy(new byte[data.Length],0,input.Data,data.Length);
                Marshal.FreeHGlobal(input.Data);
            }
            if(output.Data!=IntPtr.Zero)
            {
                if(output.Length is >0 and <=ByteLimit)Marshal.Copy(new byte[output.Length],0,output.Data,output.Length);
                LocalFree(output.Data);
            }
        }
    }
}
