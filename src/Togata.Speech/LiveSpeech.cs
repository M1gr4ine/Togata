using System.Runtime.InteropServices;
using System.Threading.Channels;
using NAudio.CoreAudioApi;
using NAudio.Wave;

[assembly:System.Runtime.CompilerServices.InternalsVisibleTo("Togata.Speech.Specs")]
namespace Togata.Speech;

public sealed record LiveCaption(SpeechLine Line,bool Preview,long End)
{
    public string Text=>Preview?Line.Chinese.TrimEnd('。','，','.',',','…')+"…":Line.Chinese;

    // Recheck on the dispatcher too. A busy UI should not resurrect old lines.
    public int Remaining(long now)
    {
        long age=Math.Max(0,now-End);
        if(age>(Preview?850:3600))return 0;
        int duration=Preview?2400:Math.Clamp(Line.Chinese.Length*145,1800,4200);
        return Math.Min(duration,(Preview?2800:5000)-(int)age);
    }
}

public sealed class LiveSpeech
{
    private sealed record Packet(float[] Samples,int Epoch,long End,bool Preview);
    private readonly VoiceWindow window=new();
    private readonly object sync=new();
    private readonly Channel<Packet> work=Channel.CreateBounded<Packet>(new BoundedChannelOptions(2)
        {FullMode=BoundedChannelFullMode.DropOldest});
    private bool listening;
    private bool previewEnabled;
    private int epoch;
    private long publication;
    private CancellationTokenSource? refinement;
    private int refinementTimeouts;
    private bool refinementDisabled,apiBusy;
    internal Func<long> Clock { get; init; }=()=>Environment.TickCount64;
    internal void DecoderReady(bool accelerated)
    {
        lock(sync)previewEnabled=accelerated;
    }
    public bool Current(int tag){lock(sync)return listening && tag==epoch;}

    public void Listen(bool enabled)
    {
        lock(sync)
        {
            if(listening==enabled)return;
            listening=enabled;
            ++epoch;
            ++publication;
            if(refinement!=null)_=refinement.CancelAsync();
            window.Clear();
            while(work.Reader.TryRead(out _)){}
        }
    }
    internal void Feed(ReadOnlySpan<short> pcm)
    {
        lock(sync)if(listening)
            window.Push(pcm,Final,previewEnabled?Preview:null);
    }
    private void Final(float[] samples)
    {
        if(work.Reader.TryPeek(out var pending) && pending.Preview)work.Reader.TryRead(out _);
        work.Writer.TryWrite(new(samples,epoch,Clock(),false));
    }
    private void Preview(float[] samples)
    {
        // Never evict a complete line for a draft. A final can replace a queued draft.
        if(!work.Reader.TryPeek(out _))work.Writer.TryWrite(new(samples,epoch,Clock(),true));
    }

    internal async Task DecodeAsync(Func<float[],CancellationToken,Task<SpeechLine>> read,
        Action<LiveCaption,int> report,CancellationToken token,
        Func<IReadOnlyList<string>,CancellationToken,Task<string[]?>>? translate=null,Action? translationPaused=null)
    {
        await foreach(var item in work.Reader.ReadAllAsync(token).ConfigureAwait(false))
        {
            long started=Clock();
            if(!Current(item.Epoch) || started-item.End>(item.Preview?300:2200))continue;
            if(started-item.End>1200 && work.Reader.TryPeek(out var next) && !next.Preview)continue;
            var line=await read(item.Samples,token).ConfigureAwait(false);
            long now=Clock();
            lock(sync)
            {
                if(!listening || epoch!=item.Epoch || token.IsCancellationRequested)continue;
                // Leave the decoder free for completed dialogue on slower machines.
                if(now-started>800)previewEnabled=false;
                else if(now-started<650)previewEnabled=true;
                if(line.Chinese.Length==0)continue;
                // Keep a slow final after a pause, but catch up if a newer
                // utterance is already waiting. Never flash a superseded draft.
                if(work.Reader.TryPeek(out var pending) && (item.Preview || !pending.Preview && now-item.End>1800))continue;
                if(item.Preview && (line.Confidence<.70f ||
                    line.Original.Count(char.IsLetterOrDigit)<4 || !line.Chinese.Any(c=>c is >= '\u3400' and <= '\u9fff')))continue;
            }
            var caption=new LiveCaption(line,item.Preview,item.End);
            if(caption.Remaining(now)<=0)continue;
            if(translate==null)
            {
                report(caption,item.Epoch);
                continue;
            }
            long version;
            CancellationTokenSource? request=null;
            lock(sync)
            {
                if(!listening || epoch!=item.Epoch || token.IsCancellationRequested)continue;
                version=++publication;
                if(refinement!=null)_=refinement.CancelAsync();
                if(!refinementDisabled && !apiBusy && !item.Preview && !line.IsChinese && !string.IsNullOrWhiteSpace(line.Original))
                {
                    request=CancellationTokenSource.CreateLinkedTokenSource(token);
                    apiBusy=true;
                    refinement=request;
                }
            }
            if(request==null)report(caption,item.Epoch);
            else _=ReportWithTranslationAsync(caption,item.Epoch,version,translate,request,report,token,translationPaused);
        }
    }

    private async Task ReportWithTranslationAsync(LiveCaption local,int tag,long version,
        Func<IReadOnlyList<string>,CancellationToken,Task<string[]?>> translate,
        CancellationTokenSource request,Action<LiveCaption,int> report,CancellationToken lifetime,Action? translationPaused)
    {
        var caption=local;
        bool timeout=false;
        using var deadline=new CancellationTokenSource(500);
        using var combined=CancellationTokenSource.CreateLinkedTokenSource(request.Token,deadline.Token);
        var networkToken=combined.Token;
        try
        {
            // Do not let a synchronous implementation stall the decoder.
            var pending=Task.Run(()=>translate([local.Line.Original],networkToken),networkToken);
            _=pending.ContinueWith(t=>
            {
                if(t.IsFaulted)_=t.Exception;
                // A misbehaving callback may ignore cancellation. Never build
                // a queue of extra billable requests while it remains active.
                lock(sync)apiBusy=false;
            },CancellationToken.None,TaskContinuationOptions.ExecuteSynchronously,TaskScheduler.Default);
            var reply=await pending.WaitAsync(networkToken).ConfigureAwait(false);
            if(reply is [var text] && !string.IsNullOrWhiteSpace(text) && text.Length<=1280 && !text.Contains('\0'))
            {
                caption=local with {Line=local.Line with {Chinese=text}};
            }
        }
        catch(OperationCanceledException) when(deadline.IsCancellationRequested && !request.IsCancellationRequested)
        { timeout=true; }
        catch(Exception e) when(e is not StackOverflowException and not OutOfMemoryException)
        { /* Keep the ready local translation on timeout or API failure. */ }
        finally
        {
            lock(sync)if(refinement==request)refinement=null;
            request.Dispose();
        }
        bool paused=false;
        lock(sync)
        {
            if(!listening || epoch!=tag || publication!=version || lifetime.IsCancellationRequested ||
                caption.Remaining(Clock())<=0)return;
            if(!timeout)refinementTimeouts=0;
            if(timeout && ++refinementTimeouts>=2)
            {
                refinementDisabled=true;
                paused=true;
            }
            report(caption,tag);
        }
        if(paused)translationPaused?.Invoke();
    }

    public async Task RunAsync(string mode,Action ready,Action<LiveCaption,int> report,CancellationToken token,
        SpeechDecoder? warmed=null,Func<IReadOnlyList<string>,CancellationToken,Task<string[]?>>? translate=null,
        Action? translationPaused=null)
    {
        if(!OperatingSystem.IsWindowsVersionAtLeast(10,0,20348))throw new PlatformNotSupportedException();
        // No device-wide or microphone fallback. Only the process playing this movie.
        using var recorder=await new WasapiRecorderBuilder()
            .WithProcessLoopback((uint)Environment.ProcessId,ProcessLoopbackMode.IncludeTargetProcessTree)
            .WithFormat(new WaveFormat(16000,16,1)).BuildAsync().ConfigureAwait(false);
        recorder.DataAvailable+=(buffer,flags,_,_)=>
        {
            if((flags&AudioClientBufferFlags.Silent)!=0)
            {
                Span<short> silence=stackalloc short[320];
                silence.Clear();
                for(int left=buffer.Length/2;left>0;left-=silence.Length)
                    Feed(silence[..Math.Min(left,silence.Length)]);
            }
            else Feed(MemoryMarshal.Cast<byte,short>(buffer));
        };
        recorder.RecordingStopped+=(_,e)=>work.Writer.TryComplete(e.Exception??new IOException("进程音频已停止"));
        token.ThrowIfCancellationRequested();
        recorder.StartRecording();
        try
        {
            // Capture the start of the first sentence during model initialization.
            using var fresh=warmed==null?await SpeechDecoder.StartAsync(mode,token).ConfigureAwait(false):null;
            var decoder=warmed??fresh!;
            DecoderReady(decoder.UsingVulkan);
            ready();
            await DecodeAsync(decoder.ReadAsync,report,token,translate,translationPaused).ConfigureAwait(false);
        }
        finally
        {
            Listen(false);
            recorder.StopRecording();
        }
    }
}
