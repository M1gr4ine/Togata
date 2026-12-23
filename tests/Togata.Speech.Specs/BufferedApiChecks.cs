using System.Threading.Channels;
using Togata.Speech;

internal static class BufferedApiChecks
{
    private sealed record Request(string[] Lines,CancellationToken Token)
    {
        internal readonly TaskCompletionSource<string[]?> Reply=new(TaskCreationOptions.RunContinuationsAsynchronously);
    }

    private static void Check(bool value,string why)
    {
        if(!value)throw new InvalidDataException("Buffered speech API: "+why);
    }

    private static async Task Until(Func<bool> ready,CancellationToken token)
    {
        while(!ready())await Task.Delay(15,token);
    }

    // Two short utterances beginning at offsets 1 and 3 s, followed by quiet.
    // Subsequent reads are silent unless a test deliberately starts a new run.
    private static short[] Audio(double start,double duration)
    {
        var pcm=new short[(int)Math.Round(duration*16000)];
        foreach(double voice in new[]{1d,3d,61d,63d})
        {
            int from=Math.Max(0,(int)Math.Round((voice-start)*16000));
            int to=Math.Min(pcm.Length,(int)Math.Round((voice+.5-start)*16000));
            if(to>from)Array.Fill(pcm,(short)500,from,to-from);
        }
        return pcm;
    }

    private static async Task Stop(Task running,CancellationTokenSource stop)
    {
        stop.Cancel();
        try{await running;}catch(OperationCanceledException)when(stop.IsCancellationRequested){}
    }

    internal static async Task RunAsync()
    {
        using var stop=new CancellationTokenSource(TimeSpan.FromSeconds(12));
        var token=stop.Token;
        var requests=Channel.CreateUnbounded<Request>();
        int decoded=0,requested=0;
        var prepared=new BufferedSpeech();
        prepared.Update(0,100,true,true);
        Task<short[]> Read(double start,double length,CancellationToken ct)=>Task.FromResult(Audio(start,length));
        Task<SpeechLine> Decode(float[] _,CancellationToken ct)
        {
            int id=Interlocked.Increment(ref decoded);
            return Task.FromResult(new SpeechLine("source"+id,"本地"+id));
        }
        Task<string[]?> Translate(IReadOnlyList<string> lines,CancellationToken ct)
        {
            Interlocked.Increment(ref requested);
            var pending=new Request(lines.ToArray(),ct);
            requests.Writer.TryWrite(pending);
            return pending.Reply.Task.WaitAsync(ct);
        }
        var running=prepared.RunAsync(Read,Decode,()=>{},token,Translate);
        var first=await requests.Reader.ReadAsync(token);
        await Until(()=>prepared.At(1.2)=="本地1" && prepared.At(3.2)=="本地2",token);
        Check(first.Lines.All(s=>s is "source1" or "source2"),"only recognized text is sent");

        // Freeze the media clock inside the first utterance before the API
        // reply. The displayed local line must stay stable through its end.
        prepared.Update(1.2,100,true,false);
        int before=Volatile.Read(ref requested);
        first.Reply.SetResult(first.Lines.Select(s=>s=="source1"?"网络1":"网络2").ToArray());
        await Task.Delay(350,token);
        Check(prepared.At(1.2)=="本地1","late response rewrote the current cue");
        Check(Volatile.Read(ref requested)==before,"paused playback started a new request");
        prepared.Update(1.2,100,true,true);
        if(!first.Lines.Contains("source2"))
        {
            var second=await requests.Reader.ReadAsync(token);
            Check(second.Lines.Contains("source2"),"future utterance was not sent");
            second.Reply.SetResult(second.Lines.Select(s=>s=="source1"?"网络1":"网络2").ToArray());
        }
        await Until(()=>prepared.At(3.2)=="网络2",token);
        Check(prepared.At(1.2)=="本地1","current cue changed after playback resumed");
        await Stop(running,stop);

        using var seekDeadline=new CancellationTokenSource(TimeSpan.FromSeconds(8));
        token=seekDeadline.Token;
        var seekRequests=Channel.CreateUnbounded<Request>();
        var seek=new BufferedSpeech();
        seek.Update(0,100,true,true);
        Task<string[]?> SeekTranslate(IReadOnlyList<string> lines,CancellationToken ct)
        {
            var pending=new Request(lines.ToArray(),ct);
            seekRequests.Writer.TryWrite(pending);
            return pending.Reply.Task.WaitAsync(ct);
        }
        int seekDecode=0;
        var seekRun=seek.RunAsync(Read,(_,_)=>Task.FromResult(new SpeechLine("seek"+Interlocked.Increment(ref seekDecode),"本机")),
            ()=>{},token,SeekTranslate);
        var stale=await seekRequests.Reader.ReadAsync(token);
        seek.Reset();
        seek.Update(60,100,true,true);
        await Until(()=>stale.Token.IsCancellationRequested,token);
        stale.Reply.TrySetResult(stale.Lines.Select(_=>"过期").ToArray());
        var fresh=await seekRequests.Reader.ReadAsync(token);
        Check(!fresh.Token.IsCancellationRequested,"new position inherited canceled request");
        fresh.Reply.TrySetResult(fresh.Lines.Select(_=>"新译文").ToArray());
        await Until(()=>seek.At(61.2)!=null,token);
        Check(seek.At(1.2)==null && seek.At(61.2)!="过期","seek revived stale subtitles");
        await Stop(seekRun,seekDeadline);

        using var chineseDeadline=new CancellationTokenSource(TimeSpan.FromSeconds(5));
        token=chineseDeadline.Token;
        var chinese=new BufferedSpeech();
        chinese.Update(0,100,true,true);
        int chineseRequests=0;
        var chineseRun=chinese.RunAsync(Read,(_,_)=>Task.FromResult(new SpeechLine("原文","中文",1,true)),()=>{},token,
            (_,_)=>{Interlocked.Increment(ref chineseRequests);return Task.FromResult<string[]?>(["不应发送"]);});
        await Until(()=>chinese.At(1.2)=="中文",token);
        await Task.Delay(250,token);
        Check(chineseRequests==0,"Chinese speech was sent to the API");
        await Stop(chineseRun,chineseDeadline);

        foreach(bool throws in new[]{false,true})
        {
            using var failureDeadline=new CancellationTokenSource(TimeSpan.FromSeconds(5));
            token=failureDeadline.Token;
            var failure=new BufferedSpeech();
            failure.Update(0,100,true,true);
            var failed=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var failureRun=failure.RunAsync(Read,(_,_)=>Task.FromResult(new SpeechLine("offline","本地译文")),()=>{},token,
                (_,_)=>
                {
                    failed.TrySetResult();
                    return throws?Task.FromException<string[]?>(new IOException("模拟接口异常")):Task.FromResult<string[]?>(null);
                });
            await failed.Task.WaitAsync(token);
            await Until(()=>failure.At(1.2)=="本地译文",token);
            Check(!failureRun.IsCompleted,"failed API stopped local transcription");
            await Stop(failureRun,failureDeadline);
        }
        Console.WriteLine("PASS cached API local-first, cue stability, pause, seek cancellation, Chinese and failure");
    }
}
