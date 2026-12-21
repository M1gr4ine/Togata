using System.Buffers;
using System.Collections.Concurrent;
using System.Runtime.InteropServices;

namespace Togata.Playback;

// libmpv's read-only stream_cb API. A fresh, unguessable URI names just one
// approved input. No filesystem paths, network URLs or mpv calls in callbacks.
internal sealed class MpvTorrentInput
{
    internal sealed record Source(long Length,Func<long,byte[],int,CancellationToken,ValueTask<int>> ReadAt)
    {
        internal string Uri {get;}="togatabt://"+Guid.NewGuid().ToString("N")+"/video";
        internal volatile bool Failed;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Info { internal nint Cookie,Read,Seek,Size,Close,Cancel; }
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate int OpenFn(nint user,nint uri,out Info info);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate long ReadFn(nint id,nint output,ulong count);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate long SeekFn(nint id,long offset);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate long SizeFn(nint id);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void NotifyFn(nint id);
    [DllImport("libmpv-2.dll",CallingConvention=CallingConvention.Cdecl)]
    private static extern int mpv_stream_cb_add_ro(nint handle,[MarshalAs(UnmanagedType.LPUTF8Str)]string protocol,
        nint user,OpenFn open);

    // Root all function pointers until mpv_terminate_destroy returns. Integer
    // cookies also make a late cancellation harmless after a close.
    private readonly OpenFn open;
    private readonly ReadFn read;
    private readonly SeekFn seek;
    private readonly SizeFn size;
    private readonly NotifyFn close,cancel;
    private readonly ConcurrentDictionary<nint,Cursor> cursors=new();
    private long sequence;
    private volatile Source? source;
    internal bool Failed=>source?.Failed==true;

    internal MpvTorrentInput(nint handle)
    {
        open=Open;
        read=Read;
        seek=Seek;
        size=id=>cursors.TryGetValue(id,out var item)?item.Source.Length:-1;
        close=id=>{if(cursors.TryRemove(id,out var item))item.Stop();};
        cancel=id=>{if(cursors.TryGetValue(id,out var item))item.Stop();};
        MpvNative.Check(mpv_stream_cb_add_ro(handle,"togatabt",0,open),"注册 BT 读取器");
    }

    internal void Select(Source? next)
    {
        source=next;
        foreach(var item in cursors.Values)
            if(!ReferenceEquals(item.Source,next))item.Stop();
    }

    private int Open(nint user,nint uri,out Info info)
    {
        info=default;
        try
        {
            var media=source;
            if(media==null || Marshal.PtrToStringUTF8(uri)!=media.Uri)return -13;
            nint id=(nint)Interlocked.Increment(ref sequence);
            info=new Info{Cookie=id,Read=Marshal.GetFunctionPointerForDelegate(read),
                Seek=Marshal.GetFunctionPointerForDelegate(seek),Size=Marshal.GetFunctionPointerForDelegate(size),
                Close=Marshal.GetFunctionPointerForDelegate(close),Cancel=Marshal.GetFunctionPointerForDelegate(cancel)};
            cursors[id]=new(media);
            if(!ReferenceEquals(source,media))cursors[id].Stop();
            return 0;
        }
        catch(Exception){return -13;}
    }

    // Only interrupt a pending read of the previous range. Once the demuxer
    // has sought to a new byte offset, a stale interrupt must not touch it.
    internal Action? CaptureInterrupt()
    {
        foreach(var item in cursors.Values)
            if(ReferenceEquals(item.Source,source))return item.CaptureInterrupt();
        return null;
    }

    private sealed class Cursor(Source source)
    {
        internal Source Source {get;}=source;
        internal long Position;
        internal bool Matroska,Interrupted;
        private CancellationTokenSource? pending;
        private bool stopped;
        internal CancellationTokenSource? Begin()
        {
            lock(this)return stopped?null:pending=new();
        }
        internal void Finish(CancellationTokenSource operation)
        {
            lock(this)pending=null;
            operation.Dispose();
        }
        internal void Stop()
        {
            lock(this)
            {
                stopped=true;
                if(pending!=null)_=pending.CancelAsync();
            }
        }
        internal Action? CaptureInterrupt()
        {
            lock(this)
            {
                if(pending is not {} old)return null;
                return ()=>
                {
                    lock(this)if(pending==old)_=old.CancelAsync();
                };
            }
        }
    }

    private long Seek(nint id,long offset)
    {
        if(!cursors.TryGetValue(id,out var item) || offset<0 || offset>item.Source.Length)return -1;
        item.Interrupted=false;
        return item.Position=offset;
    }

    private long Read(nint id,nint output,ulong requested)
    {
        try
        {
            if(!cursors.TryGetValue(id,out var item))return -1;
            // The Matroska demuxer retries a cancelled read before seeking
            // to its cues. Other containers can legitimately resume at the
            // same offset, e.g. when libavformat reuses its own input buffer.
            if(item.Interrupted)return -1;
            int count=(int)Math.Min(requested,256UL*1024);
            if(count==0 || item.Position==item.Source.Length)return 0;
            var operation=item.Begin();
            if(operation==null)return -1;
            byte[]? buffer=null;
            try
            {
                buffer=ArrayPool<byte>.Shared.Rent(count);
                int n=item.Source.ReadAt(item.Position,buffer,count,operation.Token).AsTask().GetAwaiter().GetResult();
                if(operation.IsCancellationRequested)return -1;
                if(n<=0 || n>count)throw new IOException("BT 视频读取长度异常");
                if(item.Position==0 && n>=4)
                    item.Matroska=buffer[0]==0x1a && buffer[1]==0x45 && buffer[2]==0xdf && buffer[3]==0xa3;
                Marshal.Copy(buffer,0,output,n);
                item.Position+=n;
                return n;
            }
            catch(Exception)
            {
                // A cancelled range is expected on seek or close. A real I/O
                // failure must not mark an unfinished movie as watched.
                if(!operation.IsCancellationRequested)item.Source.Failed=true;
                return -1;
            }
            finally
            {
                item.Interrupted=item.Matroska && operation.IsCancellationRequested;
                item.Finish(operation);
                if(buffer!=null)ArrayPool<byte>.Shared.Return(buffer,clearArray:true);
            }
        }
        catch(Exception){return -1;}
    }
}
