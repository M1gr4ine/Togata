using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text.Json;
using static Togata.Playback.MpvNative;

namespace Togata.Playback;

public sealed partial class MpvPlayer
{
    private const int SpeechCacheBytes=32*1024*1024;
    private static long speechRequest;

    [DllImport("libmpv-2.dll")]
    private static extern int mpv_command_async(nint handle,ulong replyUserData,nint[] args);
    [DllImport("libmpv-2.dll")]
    private static extern void mpv_abort_async_command(nint handle,ulong replyUserData);

    private readonly record struct SpeechSnapshot(int Generation,long SeekRestart,double Duration);
    private readonly record struct SpeechDump(double Anchor,double Duration);

    // Optional background extraction. A changed source, track or seek invalidates
    // the result. None of these failures should reach the playback error event.
    public async Task<short[]> ReadSpeechAsync(string source,int audioId,double start,double duration,CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if(string.IsNullOrWhiteSpace(source) || audioId<=0 || !double.IsFinite(start) || start<0 ||
            !double.IsFinite(duration) || duration<=0 || duration>15)return [];
        using var deadline=CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(20));
        var ct=deadline.Token;
        try
        {
            var snapshot=await OnPlayerAsync(()=>
                SpeechCurrent(source,audioId)?new SpeechSnapshot(_generation,_lastSeekRestart,_state.Duration):(SpeechSnapshot?)null,ct).ConfigureAwait(false);
            if(snapshot==null)return [];

            short[] result;
            if(SpeechLocalFile(source))
            {
                result=await SpeechPcm.ReadFileAsync(source,audioId,start,duration,ct).ConfigureAwait(false);
                // Missing leading audio can otherwise move every subtitle earlier.
                // A known file tail legitimately returns fewer requested samples.
                double expected=snapshot.Value.Duration>0
                    ? Math.Min(duration,Math.Max(0,snapshot.Value.Duration-start)) : duration;
                if(result.Length+800<(int)Math.Floor(expected*16000))return [];
            }
            else
            {
                var extracted=await ReadSpeechCacheAsync(source,audioId,start,duration,snapshot.Value,ct).ConfigureAwait(false);
                if(extracted==null)return [];
                var (bytes,dump)=extracted.Value;
                double offset;
                bool aligned=SpeechTransportStream.LooksLikeTs(bytes)
                    ? SpeechTransportStream.TryAudioOffset(bytes,out offset)
                    : SpeechMatroska.TryAudioOffset(bytes,out offset);
                if(!aligned)return [];
                double first=dump.Anchor+offset;
                double skip=start-first;
                // Refuse extrapolation or a very long GOP. The PCM extractor
                // accepts at most 40 seconds per independent instance.
                if(skip< -1 || skip>30 || !double.IsFinite(skip))return [];
                int pad=(int)Math.Round(Math.Max(0,-skip)*16000,MidpointRounding.AwayFromZero);
                skip=Math.Max(0,skip);
                double length=Math.Min(40,skip+dump.Duration+.1);
                var pcm=await SpeechPcm.ReadCacheAsync(bytes,length,ct).ConfigureAwait(false);
                int from=(int)Math.Round(skip*16000,MidpointRounding.AwayFromZero);
                int count=(int)Math.Floor(dump.Duration*16000);
                if(from<0 || from>=pcm.Length || pad>=count)return [];
                int copied=Math.Min(count-pad,pcm.Length-from);
                result=new short[pad+copied];
                pcm.AsSpan(from,copied).CopyTo(result.AsSpan(pad));
            }
            bool current=await OnPlayerAsync(()=>
                SpeechCurrent(source,audioId) && SpeechSame(snapshot.Value),ct).ConfigureAwait(false);
            return current?result:[];
        }
        catch(OperationCanceledException) when(token.IsCancellationRequested){throw;}
        catch(Exception){return [];}
    }

    private bool SpeechCurrent(string source,int audioId)
    {
        if(_closing || !Current || !_started || _seekTime!=0 || _state.Source!=source)return false;
        var track=ReadTracks().FirstOrDefault(t=>t.Type=="audio" && t.IsSelected);
        return track!=null && track.Id==audioId && !track.IsExternal;
    }

    private bool SpeechSame(SpeechSnapshot snapshot) =>
        snapshot.Generation==_generation && snapshot.SeekRestart==_lastSeekRestart && _seekTime==0;

    private static bool SpeechLocalFile(string path)
    {
        if(path.Length<3 || !char.IsAsciiLetter(path[0]) || path[1]!=':' || path[2] is not ('\\' or '/') ||
            path.AsSpan(2).Contains(':') || path.Any(char.IsControl) || !Path.IsPathFullyQualified(path))return false;
        try
        {
            string full=Path.GetFullPath(path);
            string root=Path.GetPathRoot(full)!;
            if(new DriveInfo(root).DriveType is not (DriveType.Fixed or DriveType.Removable or DriveType.Ram or DriveType.CDRom))return false;
            string part=root;
            foreach(var name in full[root.Length..].Split(Path.DirectorySeparatorChar,StringSplitOptions.RemoveEmptyEntries))
            {
                part=Path.Combine(part,name);
                if((File.GetAttributes(part)&FileAttributes.ReparsePoint)!=0)return false;
            }
            return File.Exists(full);
        }
        catch(Exception e) when(e is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException or System.Security.SecurityException)
        {return false;}
    }

    private async Task<(byte[] Bytes,SpeechDump Dump)?> ReadSpeechCacheAsync(string source,int audioId,double start,
        double duration,SpeechSnapshot snapshot,CancellationToken token)
    {
        bool hls=Uri.TryCreate(source,UriKind.Absolute,out var uri) &&
            uri.AbsolutePath.EndsWith(".m3u8",StringComparison.OrdinalIgnoreCase);
        string name="togata-cache-"+Guid.NewGuid().ToString("N")+(hls?".ts":".mkv");
        using var pipe=new NamedPipeServerStream(name,PipeDirection.In,1,PipeTransmissionMode.Byte,
            PipeOptions.Asynchronous|PipeOptions.CurrentUserOnly);
        var connected=pipe.WaitForConnectionAsync(token);
        var request=unchecked((ulong)Interlocked.Increment(ref speechRequest));

        try
        {
            var dump=await OnPlayerAsync(()=>
            {
                if(!SpeechCurrent(source,audioId) || !SpeechSame(snapshot))return (SpeechDump?)null;
                // Limit to the known forward cache; do not cause media fetching.
                double position=GetNumber(_handle,"time-pos",double.NaN);
                double ahead=GetNumber(_handle,"demuxer-cache-duration",0);
                var cached=SpeechCacheExtent(start,_state.Duration);
                double end=Math.Max(position+ahead,cached.End);
                double available=end-start;
                if(!double.IsFinite(position) || !double.IsFinite(available) ||
                    start<position-.5 || available<.2 || !cached.Contains)return null;
                double length=Math.Min(duration,Math.Max(0,available-(cached.Eof?0:.1)));
                // Avoid repeatedly exporting the same GOP for tiny additions
                // at the edge of a slowly growing network buffer.
                if(length<.2 || !cached.Eof && start>position+1 && length<Math.Min(duration,1.5))return null;
                string a=Get(_handle,"ab-loop-a"),b=Get(_handle,"ab-loop-b"),count=Get(_handle,"ab-loop-count");
                if(a!="no" || b!="no" || string.IsNullOrWhiteSpace(count))return null;
                double anchor;
                try
                {
                    Set("ab-loop-count","0");
                    Set("ab-loop-a",Number(start));
                    Set("ab-loop-b",Number(start+length));
                    Command(_handle,"no-osd","ab-loop-align-cache");
                    anchor=GetNumber(_handle,"ab-loop-a",double.NaN);
                }
                finally
                {
                    // Each property is restored even if another restore fails.
                    try{Set("ab-loop-a",a);}catch(Exception){}
                    try{Set("ab-loop-b",b);}catch(Exception){}
                    try{Set("ab-loop-count",count);}catch(Exception){}
                }
                if(!double.IsFinite(anchor) || anchor<0 || anchor>start+.25 || start-anchor>30)return null;
                // dump-cache includes video. Leave space for variable bitrate
                // and the preceding keyframe, with a hard byte cap below.
                double bitrate=Value("video-bitrate")+Value("audio-bitrate");
                if(bitrate>0)
                {
                    double budget=SpeechCacheBytes*8d*.8/bitrate-Math.Max(0,start-anchor);
                    if(budget<.2)return null;
                    length=Math.Min(length,budget);
                }
                string destination=@"\\.\pipe\"+name;
                SpeechCommandAsync(request,"dump-cache",Number(start),Number(start+length),destination);
                return new SpeechDump(anchor,length);
            },token).ConfigureAwait(false);
            if(dump==null)return null;

            using var limit=CancellationTokenSource.CreateLinkedTokenSource(token);
            limit.CancelAfter(TimeSpan.FromSeconds(3));
            await connected.WaitAsync(TimeSpan.FromSeconds(1),limit.Token).ConfigureAwait(false);
            using var memory=new MemoryStream();
            byte[] buffer=new byte[64*1024];
            while(true)
            {
                int n=await pipe.ReadAsync(buffer,limit.Token).ConfigureAwait(false);
                if(n==0)break;
                if(memory.Length+n>SpeechCacheBytes)return null;
                memory.Write(buffer,0,n);
            }
            if(memory.Length<4)return null;
            return (memory.ToArray(),dump.Value);
        }
        finally
        {
            // Closing first releases a writer blocked by a full or abandoned pipe.
            pipe.Dispose();
            try { Queue(()=>mpv_abort_async_command(_handle,request)); }
            catch(ObjectDisposedException){}
        }
    }

    // demuxer-cache-duration is relative to the decoder's reader position,
    // not necessarily time-pos. The node exposes actual cache-end and EOF.
    private (double End,bool Eof,bool Contains) SpeechCacheExtent(double start,double duration)
    {
        string json=Get(_handle,"demuxer-cache-state");
        if(json.Length is 0 or >131072)return (0,false,false);
        try
        {
            using var document=JsonDocument.Parse(json);
            var root=document.RootElement;
            bool eof=root.TryGetProperty("eof",out var e) && e.ValueKind==JsonValueKind.True &&
                root.TryGetProperty("eof-cached",out var ec) && ec.ValueKind==JsonValueKind.True;
            double end=root.TryGetProperty("cache-end",out var ce) && ce.TryGetDouble(out var value) &&
                double.IsFinite(value)?value:0;
            if(!root.TryGetProperty("seekable-ranges",out var ranges) || ranges.ValueKind!=JsonValueKind.Array ||
                ranges.GetArrayLength()>512)return (end,false,false);
            bool contains=false;
            int i=0,total=ranges.GetArrayLength();
            foreach(var range in ranges.EnumerateArray())
            {
                bool last=++i==total;
                if(!range.TryGetProperty("start",out var first) || !first.TryGetDouble(out double low) ||
                    !range.TryGetProperty("end",out var final) || !final.TryGetDouble(out double high) ||
                    !double.IsFinite(low) || !double.IsFinite(high) || high<low)continue;
                double slack=start<.25?.25:0;
                if(start>=low-slack && (start<=high || last && eof && duration>0 &&
                    duration>=high && duration-high<=2 && start<=duration))contains=true;
                if(last && eof && duration>0 && duration>=high && duration-high<=2)end=Math.Max(end,duration);
            }
            return (end,eof,contains);
        }
        catch(JsonException){return (0,false,false);}
    }
    private void SpeechCommandAsync(ulong request,params string[] args)
    {
        var argv=new nint[args.Length+1];
        try
        {
            for(int i=0;i<args.Length;i++)argv[i]=Marshal.StringToCoTaskMemUTF8(args[i]);
            Check(mpv_command_async(_handle,request,argv),args[0]);
        }
        finally{foreach(nint pointer in argv)Marshal.FreeCoTaskMem(pointer);}
    }

    private Task<T> OnPlayerAsync<T>(Func<T> work,CancellationToken token)
    {
        var completed=new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        try
        {
            Queue(()=>
            {
                if(token.IsCancellationRequested){completed.TrySetCanceled(token);return;}
                try{completed.TrySetResult(work());}
                catch(Exception e){completed.TrySetException(e);}
            });
        }
        catch(Exception e){completed.TrySetException(e);}
        return completed.Task.WaitAsync(token);
    }
}
