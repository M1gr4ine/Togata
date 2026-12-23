using System.Globalization;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using static Togata.Playback.MpvNative;

namespace Togata.Playback;

/// <summary>Extracts bounded, silent mono audio using a separate libmpv instance.</summary>
internal static class SpeechPcm
{
    [DllImport("libmpv-2.dll",EntryPoint="mpv_hook_add")]
    private static extern int HookAdd(nint handle,ulong user,[MarshalAs(UnmanagedType.LPUTF8Str)]string name,int priority);
    [DllImport("libmpv-2.dll",EntryPoint="mpv_hook_continue")]
    private static extern int HookContinue(nint handle,ulong id);
    [StructLayout(LayoutKind.Sequential)]
    private struct Hook { internal nint Name; internal ulong Id; }

    private const int Rate=16000;
    private const int MaxCacheBytes=64*1024*1024;

    public static Task<short[]> ReadFileAsync(string path,int audioId,double start,double duration,CancellationToken token)
    {
        ArgumentNullException.ThrowIfNull(path);
        MpvOptions.ValidateLocalPath(path);
        if(audioId<=0)throw new ArgumentOutOfRangeException(nameof(audioId));
        if(!double.IsFinite(start) || start<0 || start>1_000_000_000)throw new ArgumentOutOfRangeException(nameof(start));
        ValidateDuration(duration);

        if(new DriveInfo(Path.GetPathRoot(path)!).DriveType==DriveType.Network)
            throw new ArgumentException("仅支持本机磁盘文件",nameof(path));
        if(!File.Exists(path))throw new FileNotFoundException("找不到媒体文件",path);
        return ExtractAsync(path,null,audioId,start,duration,token);
    }

    public static Task<short[]> ReadCacheAsync(byte[] data,double duration,CancellationToken token)
    {
        ArgumentNullException.ThrowIfNull(data);
        ValidateDuration(duration);
        ReadOnlySpan<byte> matroska=[0x1a,0x45,0xdf,0xa3];
        if(data.Length>MaxCacheBytes || !(data.AsSpan().StartsWith(matroska) || SpeechTransportStream.LooksLikeTs(data)))
            throw new ArgumentException("无效的音频缓存片段",nameof(data));
        // The caller owns the buffer and keeps it unchanged until extraction finishes.
        return ExtractAsync(null,data,null,0,duration,token);
    }

    private static void ValidateDuration(double duration)
    {
        if(!double.IsFinite(duration) || duration<=0 || duration>40)throw new ArgumentOutOfRangeException(nameof(duration));
    }

    private static Task<short[]> ExtractAsync(string? path,byte[]? data,int? audioId,double start,double duration,CancellationToken token) =>
        Task.Run(()=>ExtractCoreAsync(path,data,audioId,start,duration,token),token);

    private static async Task<short[]> ExtractCoreAsync(string? path,byte[]? data,int? audioId,double start,double duration,CancellationToken token)
    {
        using var limit=CancellationTokenSource.CreateLinkedTokenSource(token);
        limit.CancelAfter(TimeSpan.FromSeconds(30));
        var ct=limit.Token;
        string name="togata-speech-"+Guid.NewGuid().ToString("N");
        using var pipe=new NamedPipeServerStream(name,PipeDirection.InOut,1,PipeTransmissionMode.Byte,
            PipeOptions.Asynchronous|PipeOptions.CurrentUserOnly);
        nint handle=mpv_create();
        if(handle==0)throw new InvalidOperationException("无法创建音频提取器");
        MpvTorrentInput? input=null;
        bool ended=false;
        ulong? pendingHook=null;
        try
        {
            void Set(string key,string value)=>Check(mpv_set_option_string(handle,key,value),key);
            MpvOptions.Configure(handle,0,true,false);
            // Do not permit URLs in nested formats or load external tracks.
            Set("demuxer-lavf-o","protocol_whitelist=[file]");
            Set("audio-file-auto","no");
            Set("sub-auto","no");
            Set("vid","no");
            Set("sid","no");

            Set("ao","pcm");
            Set("ao-pcm-file",@"\\.\pipe\"+name);
            Set("ao-pcm-waveheader","no");
            // PCM output omits timestamp gaps for audio-only playback. Preserve
            // the requested file timeline, including a late-starting track.
            // Cache dumps have their own timeline and are handled separately.
            if(data==null)Set("af",$"lavfi=[aresample=16000:async=1:first_pts={(long)Math.Round(start*Rate)}]");
            Set("audio-format","s16");
            Set("audio-samplerate",Rate.ToString(CultureInfo.InvariantCulture));
            Set("audio-channels","mono");
            Set("untimed","yes");
            Set("start",start.ToString("R",CultureInfo.InvariantCulture));
            Set("length",duration.ToString("R",CultureInfo.InvariantCulture));
            if(audioId is {} selected)Set("aid",selected.ToString(CultureInfo.InvariantCulture));
            Check(mpv_initialize(handle),"初始化音频提取器");
            if(data!=null)
            {
                input=new MpvTorrentInput(handle);
                var memory=data;
                var source=new MpvTorrentInput.Source(memory.LongLength,(offset,buffer,count,cancel)=>
                {
                    cancel.ThrowIfCancellationRequested();
                    int n=(int)Math.Min(count,memory.LongLength-offset);
                    if(n>0)Buffer.BlockCopy(memory,(int)offset,buffer,0,n);
                    return ValueTask.FromResult(n);
                });
                input.Select(source);
                path=source.Uri;
            }
            Check(HookAdd(handle,0,"on_preloaded",0),"注册音轨检查");
            var connect=pipe.WaitForConnectionAsync(ct);
            Command(handle,"loadfile",path!,"replace");
            void DrainEvents()
            {
                while(true)
                {
                    var ptr=mpv_wait_event(handle,0);
                    if(ptr==0)throw new IOException("音频提取器事件异常");
                    var ev=Marshal.PtrToStructure<Event>(ptr);
                    if(ev.Id==EventId.None)break;
                    if((int)ev.Id==25)
                    {
                        if(ev.Data==0 || pendingHook!=null)throw new IOException("音轨检查事件异常");
                        pendingHook=Marshal.PtrToStructure<Hook>(ev.Data).Id;
                    }
                    if(ev.Id==EventId.EndFile)
                    {
                        var info=ev.Data==0?default:Marshal.PtrToStructure<EndFile>(ev.Data);
                        if(info.Reason!=0 || info.Error<0)throw new InvalidDataException("无法读取指定音轨");
                        ended=true;
                    }
                    if(ev.Id is EventId.Shutdown or EventId.QueueOverflow)throw new IOException("音频提取器意外停止");
                }
            }
            async Task UntilAsync(Func<bool> done,bool allowEnded=false)
            {
                while(true)
                {
                    ct.ThrowIfCancellationRequested();
                    DrainEvents();
                    if(done())return;
                    if(ended && !allowEnded)throw new InvalidDataException("未能找到可用音轨");
                    await Task.Delay(20,ct).ConfigureAwait(false);
                }
            }

            async Task WaitForIoAsync(Task task,bool allowEnded=false)
            {
                while(!task.IsCompleted)
                {
                    ct.ThrowIfCancellationRequested();
                    DrainEvents();
                    if(ended && !allowEnded && !task.IsCompleted)throw new InvalidDataException("未能找到可用音轨");
                    if(!task.IsCompleted)
                        await Task.WhenAny(task,Task.Delay(50,ct)).ConfigureAwait(false);
                }
                ct.ThrowIfCancellationRequested();
                DrainEvents();
            }
            await UntilAsync(()=>pendingHook!=null).ConfigureAwait(false);
            int count=(int)GetNumber(handle,"track-list/count",-1);
            if(count<1 || count>4096)
                throw new InvalidDataException("媒体音轨信息异常");
            var audioTracks=new List<int>();
            for(int i=0;i<count;i++)
            {
                if(Get(handle,$"track-list/{i}/type")!="audio")continue;
                int id=(int)GetNumber(handle,$"track-list/{i}/id",-1);
                if(id<=0)
                    throw new InvalidDataException("媒体音轨编号异常");
                if(GetFlag(handle,$"track-list/{i}/external"))
                    throw new InvalidDataException("不支持外部音轨");
                audioTracks.Add(id);
            }
            if(audioId is {} idWanted)
            {
                if(!audioTracks.Contains(idWanted))throw new InvalidDataException("找不到指定音轨");
            }
            else if(audioTracks.Count!=1)throw new InvalidDataException("缓存片段需要恰好一条音轨");

            Check(HookContinue(handle,pendingHook!.Value),"开始提取音频");
            pendingHook=null;
            await WaitForIoAsync(connect).ConfigureAwait(false);
            await connect.ConfigureAwait(false);
            int maximum=checked((int)Math.Ceiling(duration*Rate)*2);
            byte[] output=new byte[maximum];
            byte[] buffer=new byte[16384];
            int used=0,total=0;
            while(true)
            {
                var read=pipe.ReadAsync(buffer.AsMemory(),ct).AsTask();
                await WaitForIoAsync(read,true).ConfigureAwait(false);
                int n=await read.ConfigureAwait(false);
                if(n==0)break;
                total=checked(total+n);
                if(total>maximum+Rate*2)throw new InvalidDataException("音频长度超过限制");
                int copy=Math.Min(n,maximum-used);
                Buffer.BlockCopy(buffer,0,output,used,copy);
                used+=copy;
            }
            if(!ended)await UntilAsync(()=>ended).ConfigureAwait(false);
            if(input?.Failed==true)throw new IOException("读取缓存片段失败");
            if(used==0 || used%2!=0)throw new InvalidDataException("没有可用的 PCM 音频");
            var samples=new short[used/2];
            Buffer.BlockCopy(output,0,samples,0,used);
            return samples;
        }
        finally
        {
            // Closing the pipe first unblocks a writer when cancellation happens.
            pipe.Dispose();
            if(pendingHook is {} hook)HookContinue(handle,hook);
            input?.Select(null);
            mpv_terminate_destroy(handle);
            GC.KeepAlive(input);
        }
    }
}
