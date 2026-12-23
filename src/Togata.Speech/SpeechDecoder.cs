using System.Text.Json;

namespace Togata.Speech;

// Native backends cannot be unloaded safely in-process. A cold Vulkan driver
// can take several seconds compiling shaders, so use CPU until it is ready.
public sealed class SpeechDecoder : IDisposable
{
    private readonly SemaphoreSlim gate=new(1,1);
    private readonly string mode;
    private SpeechProcess? cpu,gpu;
    private Task<bool>? graphicsReady;
    private volatile bool closed;
    private SpeechDecoder(string mode)=>this.mode=mode;
    internal bool UsingVulkan=>gpu!=null && graphicsReady is {IsCompletedSuccessfully:true,Result:true};

    public static async Task<SpeechDecoder> StartAsync(string mode,CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var decoder=new SpeechDecoder(mode);
        try
        {
            if(SpeechWorker.CanTryVulkan)
            {
                try
                {
                    decoder.gpu=new SpeechProcess(mode,true);
                    decoder.graphicsReady=decoder.gpu.ReadyAsync(ct);
                    await Task.WhenAny(decoder.graphicsReady,Task.Delay(1000,ct)).ConfigureAwait(false);
                }
                catch(Exception e) when(e is System.ComponentModel.Win32Exception or IOException or InvalidOperationException)
                {
                    decoder.gpu?.Dispose();
                    decoder.gpu=null;
                }
            }
            ct.ThrowIfCancellationRequested();
            if(!decoder.UsingVulkan)await decoder.StartCpuAsync(ct).ConfigureAwait(false);
            return decoder;
        }
        catch{decoder.Dispose();throw;}
    }

    private async Task StartCpuAsync(CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var worker=cpu=new SpeechProcess(mode,false);
        if(closed)
        {
            worker.Dispose();
            throw new ObjectDisposedException(nameof(SpeechDecoder));
        }
        if(!await worker.ReadyAsync(ct).ConfigureAwait(false))
        {
            ct.ThrowIfCancellationRequested();
            throw new InvalidDataException("Whisper 初始化失败");
        }
    }

    public async Task<SpeechLine> ReadAsync(float[] pcm,CancellationToken ct)
    {
        if(pcm.Length is <3200 or >96000)throw new ArgumentOutOfRangeException(nameof(pcm));
        await gate.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            ObjectDisposedException.ThrowIf(closed,this);
            if(UsingVulkan)
            {
                cpu?.Dispose();
                cpu=null;
                using var deadline=CancellationTokenSource.CreateLinkedTokenSource(ct);
                deadline.CancelAfter(1750);
                try {return await gpu!.ReadAsync(pcm,deadline.Token).ConfigureAwait(false);}
                catch(Exception e) when(!closed && !ct.IsCancellationRequested &&
                    e is IOException or InvalidDataException or InvalidOperationException or OperationCanceledException or JsonException)
                {
                    // Retry the same audio on CPU once, and stay there for this track.
                    gpu?.Dispose();
                    gpu=null;
                    await StartCpuAsync(ct).ConfigureAwait(false);
                }
            }
            using var limit=CancellationTokenSource.CreateLinkedTokenSource(ct);
            limit.CancelAfter(TimeSpan.FromSeconds(18));
            return await cpu!.ReadAsync(pcm,limit.Token).ConfigureAwait(false);
        }
        catch{Dispose();throw;}
        finally{gate.Release();}
    }

    public void Dispose()
    {
        closed=true;
        gpu?.Dispose();
        cpu?.Dispose();
    }
}
