using System.Threading.Channels;
using Togata.Speech;

internal static class LiveApiChecks
{
    private static readonly short[] Voice=Enumerable.Repeat((short)500,16000).Concat(new short[6400]).ToArray();
    private static void Check(bool ok,string reason)
    {
        if(!ok)throw new InvalidDataException("Live speech API: "+reason);
    }
    private static async Task Stop(Task run,CancellationTokenSource stop)
    {
        stop.Cancel();
        try{await run;}catch(OperationCanceledException)when(stop.IsCancellationRequested){}
    }
    private static Channel<LiveCaption> Captions()=>Channel.CreateUnbounded<LiveCaption>();

    internal static async Task RunAsync()
    {
        await FastAndPreview();
        await Chinese();
        await Superseded();
        await Paused();
        await Deadline();
        Console.WriteLine("PASS live API final-only, no decoder blocking, cancellation, deadlines and local fallback");
    }

    private static async Task FastAndPreview()
    {
        using var stop=new CancellationTokenSource(TimeSpan.FromSeconds(5));
        var live=new LiveSpeech();live.DecoderReady(true);live.Listen(true);
        var captions=Captions();
        int sent=0;
        Task<string[]?> Translate(IReadOnlyList<string> text,CancellationToken ct)
        {
            Interlocked.Increment(ref sent);
            Check(text.Count==1 && text[0]=="Good morning.","wrong source text");
            return Task.FromResult<string[]?>(["网络译文"]);
        }
        var run=live.DecodeAsync((_,_)=>Task.FromResult(new SpeechLine("Good morning.","本机译文",.95f)),
            (caption,_)=>captions.Writer.TryWrite(caption),stop.Token,Translate);
        live.Feed(Enumerable.Repeat((short)500,32000).ToArray());
        var preview=await captions.Reader.ReadAsync(stop.Token);
        Check(preview.Preview && preview.Text=="本机译文…" && sent==0,"preview sent to API");
        live.Feed(new short[6400]);
        var final=await captions.Reader.ReadAsync(stop.Token);
        Check(!final.Preview && final.Text=="网络译文" && sent==1,"fast API final");
        await Task.Delay(80,stop.Token);
        Check(!captions.Reader.TryRead(out _),"duplicate finalized caption");
        await Stop(run,stop);
    }

    private static async Task Chinese()
    {
        using var stop=new CancellationTokenSource(TimeSpan.FromSeconds(5));
        var live=new LiveSpeech();live.Listen(true);
        var captions=Captions();int calls=0;
        var run=live.DecodeAsync((_,_)=>Task.FromResult(new SpeechLine("中文原音","中文",.9f,true)),
            (caption,_)=>captions.Writer.TryWrite(caption),stop.Token,
            (_,_)=>{Interlocked.Increment(ref calls);return Task.FromResult<string[]?>(["网络"]);});
        live.Feed(Voice);
        Check((await captions.Reader.ReadAsync(stop.Token)).Text=="中文" && calls==0,"Chinese speech uploaded");
        await Stop(run,stop);
    }

    private static async Task Superseded()
    {
        using var stop=new CancellationTokenSource(TimeSpan.FromSeconds(5));
        var live=new LiveSpeech();live.Listen(true);
        var captions=Captions();
        var started=new TaskCompletionSource<CancellationToken>(TaskCreationOptions.RunContinuationsAsynchronously);
        var late=new TaskCompletionSource<string[]?>(TaskCreationOptions.RunContinuationsAsynchronously);
        int decodes=0,calls=0;
        Task<SpeechLine> Decode(float[] _,CancellationToken ct)
        {
            int n=Interlocked.Increment(ref decodes);
            return Task.FromResult(new SpeechLine("source"+n,"本机"+n,.9f));
        }
        Task<string[]?> Translate(IReadOnlyList<string> text,CancellationToken ct)
        {
            if(Interlocked.Increment(ref calls)==1){started.TrySetResult(ct);return late.Task;}
            return Task.FromResult<string[]?>(["网络2"]);
        }
        var run=live.DecodeAsync(Decode,(caption,_)=>captions.Writer.TryWrite(caption),stop.Token,Translate);
        live.Feed(Voice);
        var old=await started.Task.WaitAsync(stop.Token);
        live.Feed(Voice);
        var caption=await captions.Reader.ReadAsync(stop.Token);
        Check(decodes==2 && calls==1 && old.IsCancellationRequested && caption.Text=="本机2","new sentence waited for old API");
        late.TrySetResult(["过期译文"]);
        await Task.Delay(100,stop.Token);
        Check(!captions.Reader.TryRead(out _),"late response replaced the new sentence");
        live.Feed(Voice);
        Check((await captions.Reader.ReadAsync(stop.Token)).Text=="网络2" && calls==2,"API did not resume after old request ended");
        await Stop(run,stop);
    }

    private static async Task Paused()
    {
        using var stop=new CancellationTokenSource(TimeSpan.FromSeconds(5));
        var live=new LiveSpeech();live.Listen(true);
        var captions=Captions();
        var starts=Channel.CreateUnbounded<CancellationToken>();
        int calls=0,paused=0;
        Task<string[]?> Translate(IReadOnlyList<string> _,CancellationToken ct)
        {
            int n=Interlocked.Increment(ref calls);
            starts.Writer.TryWrite(ct);
            return n<3?new TaskCompletionSource<string[]?>().Task.WaitAsync(ct):Task.FromResult<string[]?>(["网络"]);
        }
        var run=live.DecodeAsync((_,_)=>Task.FromResult(new SpeechLine("foreign","本机",.9f)),
            (caption,_)=>captions.Writer.TryWrite(caption),stop.Token,Translate,()=>Interlocked.Increment(ref paused));
        for(int i=0;i<2;i++)
        {
            live.Feed(Voice);
            var current=await starts.Reader.ReadAsync(stop.Token);
            live.Listen(false);
            while(!current.IsCancellationRequested)await Task.Delay(5,stop.Token);
            Check(current.IsCancellationRequested,"pause did not cancel request");
            live.Listen(true);
            await Task.Delay(40,stop.Token);
        }
        live.Feed(Voice);
        Check((await captions.Reader.ReadAsync(stop.Token)).Text=="网络" && calls==3 && paused==0,
            "pause counted as timeout or stale caption appeared");
        await Stop(run,stop);
    }

    private static async Task Deadline()
    {
        using var stop=new CancellationTokenSource(TimeSpan.FromSeconds(7));
        var live=new LiveSpeech();live.Listen(true);
        var captions=Captions();
        var pauses=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var pending=new List<TaskCompletionSource<string[]?>>();
        int calls=0;
        Task<string[]?> Translate(IReadOnlyList<string> _,CancellationToken ct)
        {
            Interlocked.Increment(ref calls);
            var result=new TaskCompletionSource<string[]?>(TaskCreationOptions.RunContinuationsAsynchronously);
            lock(pending)pending.Add(result);
            return result.Task.WaitAsync(ct);
        }
        var run=live.DecodeAsync((_,_)=>Task.FromResult(new SpeechLine("foreign","本机",.9f)),
            (caption,_)=>captions.Writer.TryWrite(caption),stop.Token,Translate,()=>pauses.TrySetResult());
        for(int i=0;i<2;i++)
        {
            live.Feed(Voice);
            Check((await captions.Reader.ReadAsync(stop.Token)).Text=="本机","timeout did not preserve local caption");
            await Task.Delay(40,stop.Token);
        }
        await pauses.Task.WaitAsync(stop.Token);
        Check(calls==2,"two timeouts should pause further requests");
        live.Feed(Voice);
        Check((await captions.Reader.ReadAsync(stop.Token)).Text=="本机" && calls==2,"paused API still sent requests");
        lock(pending)foreach(var reply in pending)reply.TrySetResult(["迟到"]);
        await Task.Delay(100,stop.Token);
        Check(!captions.Reader.TryRead(out _),"timed-out result appeared late");
        await Stop(run,stop);
    }
}
