using System.Diagnostics;
using Togata.Playback;
using Togata.Speech;

internal static class BufferedChecks
{
    private static void Check(bool condition,string reason)
    {
        if(!condition)throw new InvalidDataException(reason);
    }

    internal static async Task RunAsync()
    {
        using var deadline=new CancellationTokenSource(TimeSpan.FromSeconds(6));
        var token=deadline.Token;
        var prepared=new BufferedSpeech();
        prepared.Update(0,120,true,false);
        var first=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var second=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int reads=0,lines=0;
        Task<short[]> Read(double start,double length,CancellationToken ct)
        {
            Check(start+length<=16 || start>=59 && start+length<=76,"unbounded audio read");
            Interlocked.Increment(ref reads);
            var samples=new short[(int)Math.Round(length*16000)];
            if(start<1 || start is >=59 and <=60)Array.Fill(samples,(short)400,16000,16000);
            return Task.FromResult(samples);
        }
        async Task<SpeechLine> Decode(float[] samples,CancellationToken ct)
        {
            if(++lines==1)
            {
                first.SetResult();
                await release.Task.WaitAsync(ct);
                return new("","旧");
            }
            second.TrySetResult();
            return new("","新");
        }
        var running=prepared.RunAsync(Read,Decode,()=>{},token);
        await Task.Delay(150,token);
        Check(reads==0,"pause started work");
        prepared.Update(0,120,true,true);
        await first.Task.WaitAsync(token);
        prepared.Reset();
        prepared.Update(60,120,true,true);
        release.SetResult();
        await second.Task.WaitAsync(token);
        while(prepared.At(61)==null)await Task.Delay(10,token);
        while(Volatile.Read(ref reads)<3)await Task.Delay(10,token);
        Check(prepared.At(1.5)==null && prepared.At(60.75)==null && prepared.At(61)=="新" &&
            prepared.At(62.5)==null,"cue timing or stale seek result");
        prepared.Update(61,120,true,false);
        await Task.Delay(300,token);
        Check(reads==3 && prepared.At(61)=="新","pause changed the timeline");
        prepared.Update(61,120,false,false);
        Check(prepared.At(61)==null,"muted");
        deadline.Cancel();
        try{await running;}catch(OperationCanceledException)when(token.IsCancellationRequested){}
        using var limit=new CancellationTokenSource(TimeSpan.FromSeconds(5));
        var noCache=new BufferedSpeech();
        noCache.Update(5,60,true,true);
        int attempts=0;
        await noCache.RunAsync((_,_,_)=>{attempts++;return Task.FromResult(Array.Empty<short>());},
            Decode,()=>throw new Exception(),limit.Token);
        Check(attempts==3,"empty cache fallback");
        await BufferedApiChecks.RunAsync();
        Console.WriteLine("PASS bounded audio, pause, mute, stale inference, cue edges and cache fallback");
    }

    // Optional offline fixture: 26 s, English speech at 3, 8, 14 and 20 s
    // on track 1 and a continuous tone on track 2. No window, speakers or peers.
    internal static async Task PlayAsync(string path,string route)
    {
        using var limit=new CancellationTokenSource(TimeSpan.FromSeconds(50));
        var token=limit.Token;
        await using var player=new MpvPlayer(0,true);
        var start=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        player.PlaybackStarted+=_=>start.TrySetResult();
        string? failure=null;
        player.Error+=message=>{failure=message;start.TrySetException(new Exception(message));};
        int reads=0;
        bool cache=route=="cache";
        if(cache)
        {
            var file=await File.ReadAllBytesAsync(path,token);
            player.LoadTorrent("http://127.0.0.1/fixture.mkv",0,true,file.Length,(offset,buffer,length,ct)=>
            {
                ct.ThrowIfCancellationRequested();
                Interlocked.Increment(ref reads);
                int used=(int)Math.Min(length,file.Length-offset);
                if(used>0)Buffer.BlockCopy(file,(int)offset,buffer,0,used);
                return ValueTask.FromResult(used);
            });
        }
        else player.Load(path,0,true);
        await start.Task.WaitAsync(token);
        async Task Until(Func<bool> condition)
        {
            while(!condition())
            {
                if(failure!=null)throw new Exception(failure);
                await Task.Delay(20,token);
            }
        }
        if(cache)await Until(()=>player.State.CacheSeconds>20);
        var snapshot=player.State;
        int originalReads=reads;
        Console.WriteLine($"{route} duration={snapshot.Duration:F3} cache={snapshot.CacheSeconds:F3} calls={reads}");
        async Task<short[]> Extract(double at,double duration,CancellationToken ct)
        {
            var clock=Stopwatch.StartNew();
            var pcm=await player.ReadSpeechAsync(snapshot.Source,1,at,duration,ct);
            Console.WriteLine($"extract {at:F3} + {duration:F3} -> {pcm.Length/16000d:F4}s in {clock.ElapsedMilliseconds}ms");
            Check(pcm.Length>0,"no PCM");
            return pcm;
        }
        var test=await Extract(5.65,6,token);
        var onset=Array.FindIndex(test,s=>Math.Abs((int)s)>80)/16000d+5.65;
        Console.WriteLine($"cross-keyframe onset={onset:F3}");
        Check(Math.Abs(onset-8)<.35,"cache anchor");
        Check(!cache || originalReads==reads,"extraction re-read the source");
        var ahead=new BufferedSpeech();
        player.SetSpeechTimeline(1,ahead.At);
        using var work=CancellationTokenSource.CreateLinkedTokenSource(token);
        var started=Stopwatch.StartNew();
        player.Play();
        var loading=SpeechDecoder.StartAsync("en",token);
        await Until(()=>player.State.IsPlaying);
        void Update()
        {
            var s=player.State;
            ahead.Update(s.Position,s.Duration,true,s.IsPlaying);
        }
        Update();
        var task=ahead.RunAsync(Extract,async (pcm,ct)=>
        {
            var line=await (await loading).ReadAsync(pcm,ct);
            Console.WriteLine($"ready at {player.State.Position:F3}s ({started.ElapsedMilliseconds}ms) {line.Original} / {line.Chinese}");
            return line;
        },()=>{},work.Token);
        using var decoder=await loading;
        string? prior=null;
        var hits=new List<double>();
        while(player.State.Position<10.8)
        {
            Update();
            if(task.IsCompleted){await task;throw new Exception("fell back to loopback");}
            var text=player.ScheduledSpeech;
            if(prior!=text)
            {
                prior=text;
                double at=player.State.Position;
                Console.WriteLine($"overlay {at:F3} {text}");
                if(text!=null)hits.Add(at);
                if(hits.Count==1 && text!=null)
                {
                    player.Pause();
                    await Until(()=>player.State.IsPaused);
                    await Task.Delay(450,token);
                    Check(player.ScheduledSpeech==text,"pause changed caption");
                    player.SetCaptionDelay(1);
                    await Until(()=>player.ScheduledSpeech==null);
                    player.SetCaptionDelay(0);
                    await Until(()=>player.ScheduledSpeech==text);
                    player.SetMuted(true);
                    await Until(()=>player.State.IsMuted && player.ScheduledSpeech==null);
                    player.SetMuted(false);
                    await Until(()=>!player.State.IsMuted && player.ScheduledSpeech==text);
                    player.SetSpeed(1.5);
                    player.Play();
                }
            }
            await Task.Delay(15,token);
        }
        Check(hits.Count>=2 && Math.Abs(hits[0]-3)<.4 && Math.Abs(hits[1]-8)<.4,"speech timing");
        Check(player.SpeechOverlayCount>=6,"overlay not submitted");
        player.SetSpeed(1);
        ahead.Reset();
        player.Seek(13,true);
        await Until(()=>player.State.Position>=12.95);
        while(player.State.Position<15 && player.ScheduledSpeech==null)
        {
            Update();
            await Task.Delay(30,token);
        }
        Console.WriteLine($"after seek {player.State.Position:F3} {player.ScheduledSpeech}");
        Check(player.ScheduledSpeech!=null && player.State.Position>13.8,"after seek");
        player.Pause();
        await Until(()=>player.State.IsPaused);
        player.SelectAudio(2);
        await Until(()=>player.State.Tracks.Any(t=>t.Type=="audio" && t.Id==2 && t.IsSelected));
        Check(player.ScheduledSpeech==null,"previous track leaked");
        work.Cancel();
        try{await task;}catch(OperationCanceledException)when(work.IsCancellationRequested){}
        player.SetSpeechTimeline(0,null);
        Check((await player.ReadSpeechAsync(snapshot.Source,1,16,2,token)).Length==0,"inactive audio");
        await VerifyTextAsync(player,token);
        Check(failure==null,failure??"player error");
        Console.WriteLine($"PASS {route} PCM + timed speech, seek, track switch and rolling WebVTT");
    }

    private static async Task VerifyTextAsync(MpvPlayer player,CancellationToken token)
    {
        static byte[] Vtt(string text)=>System.Text.Encoding.UTF8.GetBytes($"WEBVTT\n\n00:00:00.000 --> 00:00:25.000\n{text}\n\n");
        player.AddWebVtt(Vtt("English"));
        while(!player.State.Tracks.Any(t=>t.Type=="sub" && t.IsSelected))await Task.Delay(20,token);
        int id=player.State.Tracks.Single(t=>t.Type=="sub" && t.IsSelected).Id;
        foreach(string line in new[]{"第一批","第二批","第三批"})
        {
            Check(await player.ReplaceTranslationAsync(id,Vtt(line),token),"failed WebVTT replacement");
            await Task.Delay(120,token);
            string text=await player.ReadSubtitleAsync(token);
            Console.WriteLine("sub-text="+text);
            Check(text==line && player.State.Tracks.Count(t=>t.Type=="sub")==1,"stale or duplicated subtitles");
        }
        var data=System.Text.Encoding.UTF8.GetBytes(string.Concat(Enumerable.Range(0,120)
            .Select(i=>$"00:{i/60:00}:{i%60:00}.000 --> 00:{(i+1)/60:00}:{(i+1)%60:00}.000\nGood morning.\n\n")));
        using var translator=new Togata.Translation.FilmTranslation();
        var batch=await translator.TranslateWindowAsync(data,player.State.Position,true,token);
        var rendered=Togata.Translation.TimedCaptions.Parse(batch!);
        int translated=rendered.Cues.Count(c=>c.Text!="Good morning.");
        Check(translated is >0 and <=8 && rendered.Cues[50].Text=="Good morning.","translated the entire track");
        Check(await player.ReplaceTranslationAsync(id,batch!,token),"worker output not installed");
        await Task.Delay(120,token);
        string current=await player.ReadSubtitleAsync(token);
        Console.WriteLine($"native captions {translated}/{rendered.Cues.Count} -> {current}");
        Check(current.Any(c=>c is >= '一' and <= '龥'),"model translation missing from mpv");
        player.ClearTranslation();
        player.SelectSubtitle(id);
        await Task.Delay(120,token);
        Check(await player.ReadSubtitleAsync(token)=="English","original unavailable");
    }
}
