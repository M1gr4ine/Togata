using System.Diagnostics;
using System.Runtime.InteropServices;
using Togata.Speech;

internal static class LiveChecks
{
    private static void Check(bool ok,string message)
    {
        if(!ok)throw new InvalidDataException(message);
    }

    public static async Task RunAsync()
    {
        Check(SpeechWorker.LanguageHint("EN-us")=="en" && SpeechWorker.LanguageHint("zh_Hans")=="zh" &&
            SpeechWorker.LanguageHint("cmn")=="zh" && SpeechWorker.LanguageHint("und")=="auto" &&
            SpeechWorker.LanguageHint("jpn")=="ja" && SpeechWorker.LanguageHint("xx")=="auto","language hint");
        Check(!SpeechWorker.NeedsEnglishPivot("zh") && !SpeechWorker.NeedsEnglishPivot("en") &&
            SpeechWorker.NeedsEnglishPivot("ja"),"Chinese and English use direct transcription");
        var language=new SpeechLanguage("auto");
        language.Observe("en",.99f,.9f,8000,"No way.");
        language.Observe("fr",.3f,.9f,46000,"Bonjour.");
        language.Observe("es",.98f,.4f,46000,"Gracias.");
        language.Observe("en",float.NaN,.9f,46000,"Uncertain language.");
        language.Observe("zh",.85f,.8f,30000,"现在几点了");
        Check(language.Current=="auto","weak language evidence");
        language.Observe("zh",.82f,.8f,46000,"现在几点了");
        Check(language.Current=="zh","confirm language across observations");
        Check(SpeechLanguage.DetectOrEnglish("ja",.95f)=="ja" && SpeechLanguage.DetectOrEnglish("fr",.59f)=="en" &&
            SpeechLanguage.DetectOrEnglish(null,1)=="en" && SpeechLanguage.DetectOrEnglish("ja",float.NaN)=="en",
            "uncertain language detection defaults to English");
        var line=new SpeechLine("Good morning.","早上好。",.9f);
        var draft=new LiveCaption(line,true,5000);
        var final=new LiveCaption(line,false,5000);
        Check(draft.Remaining(5300)>0 && draft.Remaining(5900)==0 && final.Remaining(5900)>0 &&
            final.Remaining(8601)==0 && draft.Text=="早上好…" && final.Text=="早上好。","expired or mislabeled captions");

        var live=new LiveSpeech();
        live.DecoderReady(true);
        live.Listen(true);
        var voice=Enumerable.Repeat((short)500,32000).ToArray();
        var silence=new short[6400];
        var waiting=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var limit=new CancellationTokenSource(TimeSpan.FromSeconds(5));
        int calls=0,reported=0;
        async Task<SpeechLine> Read(float[] samples,CancellationToken ct)
        {
            if(++calls==1)
            {
                waiting.SetResult();
                await release.Task.WaitAsync(ct);
            }
            return line;
        }
        var task=live.DecodeAsync(Read,(caption,epoch)=>
        {
            Check(epoch==3 && !caption.Preview && ++reported==1,"stale or duplicate result");
            limit.Cancel();
        },limit.Token);
        live.Feed(voice);
        await waiting.Task.WaitAsync(limit.Token);
        live.Listen(false);
        live.Listen(true);
        live.Feed(voice);
        live.Feed(silence);
        live.Feed(voice); // The next preview must not evict a pending final.
        release.SetResult();
        try {await task;}
        catch(OperationCanceledException) when(limit.IsCancellationRequested){}
        Check(calls==2 && reported==1,"seek invalidation or preview priority");
        await SlowDecoderAsync();
        await LiveApiChecks.RunAsync();
        Console.WriteLine("PASS language routing, confidence, expiry, seek during decode and preview priority");
    }

    private static async Task SlowDecoderAsync()
    {
        long now=10000;
        var session=new LiveSpeech { Clock=()=>now };
        session.Listen(true);
        var phrase=Enumerable.Repeat((short)400,16000).Concat(new short[6400]).ToArray();
        using var limit=new CancellationTokenSource(TimeSpan.FromSeconds(5));
        int n=0;
        var seen=new List<string>();
        Task<SpeechLine> Read(float[] _,CancellationToken ct)
        {
            ++n;
            now+=n is 1 or 4?3000:300;
            if(n==1)
            {
                // Two replies arrived during the first slow decode.
                session.Feed(phrase);
                session.Feed(phrase);
            }
            if(n==3)session.Feed(phrase);
            return Task.FromResult(new SpeechLine("reply","回答"+n,.95f));
        }
        session.Feed(phrase);
        var task=session.DecodeAsync(Read,(caption,_)=>
        {
            seen.Add(caption.Text);
            if(seen.Count==3)limit.Cancel();
        },limit.Token);
        try {await task;}
        catch(OperationCanceledException) when(limit.IsCancellationRequested){}
        Check(seen.SequenceEqual(["回答2","回答3","回答4"]),"slow final or backlog handling");
    }

    // Replay at wall-clock speed from the recorder's injection point. No device,
    // network, playback window or microphone is involved. Times start at clip onset.
    public static async Task ReplayAsync(string mode,string[] paths)
    {
        using var limit=new CancellationTokenSource(TimeSpan.FromSeconds(35+paths.Length*12));
        var clock=Stopwatch.StartNew();
        using var decoder=await SpeechDecoder.StartAsync(mode,limit.Token);
        Console.WriteLine($"ready {clock.ElapsedMilliseconds}ms");
        var session=new LiveSpeech();
        session.DecoderReady(decoder.UsingVulkan);
        int finals=0;
        var decode=session.DecodeAsync(decoder.ReadAsync,(caption,tag)=>
        {
            if(!session.Current(tag))return;
            if(!caption.Preview)Interlocked.Increment(ref finals);
            Console.WriteLine($"{clock.ElapsedMilliseconds}ms {(caption.Preview?"preview":"final")} "+
                $"age={Environment.TickCount64-caption.End}ms p={caption.Line.Confidence:F2} "+
                $"{caption.Line.Original} / {caption.Text}");
        },limit.Token);
        try
        {
            foreach(string path in paths)
            {
                byte[] bytes=File.ReadAllBytes(path);
                var pcm=MemoryMarshal.Cast<byte,float>(bytes).ToArray()
                    .Select(f=>(short)Math.Clamp(f*14000,-32768,32767)).Concat(new short[6400]).ToArray();
                Console.WriteLine($"{Path.GetFileName(path)} {(pcm.Length-6400)/16}ms {(decoder.UsingVulkan?"Vulkan":"CPU")}");
                int before=Volatile.Read(ref finals);
                session.Listen(true);
                clock.Restart();
                for(int i=0;i<pcm.Length;i+=320)
                {
                    int count=Math.Min(320,pcm.Length-i);
                    int wait=(i+count)/16-(int)clock.ElapsedMilliseconds;
                    if(wait>0)await Task.Delay(wait,limit.Token);
                    session.Feed(pcm.AsSpan(i,count));
                }
                for(int elapsed=0;elapsed<3700 && (elapsed<1000 || Volatile.Read(ref finals)==before);elapsed+=100)
                    await Task.Delay(100,limit.Token);
                session.Listen(false);
                Check(Volatile.Read(ref finals)>before,"no completed line in "+path);
            }
        }
        finally
        {
            limit.Cancel();
            try {await decode;}
            catch(OperationCanceledException) when(limit.IsCancellationRequested){}
        }
    }
}
