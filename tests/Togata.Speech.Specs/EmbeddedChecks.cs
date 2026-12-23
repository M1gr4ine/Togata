using System.Threading.Channels;
using Togata.Playback;
using Togata.Translation;

internal static class EmbeddedChecks
{
    private static void Check(bool ok,string message)
    {
        if(!ok)throw new InvalidDataException("embedded captions: "+message);
    }

    // Input is the repository's local synthetic subrip fixture. The cache
    // route uses the same bytes through mpv's BT callback, with no peers.
    internal static async Task PlayAsync(string path,string route)
    {
        Check(route is "local" or "cache","unknown route");
        using var limit=new CancellationTokenSource(TimeSpan.FromSeconds(40));
        var token=limit.Token;
        await using var player=new MpvPlayer(0,headless:true);
        var starts=Channel.CreateUnbounded<PlaybackStart>();
        string? failure=null;
        player.PlaybackStarted+=timing=>starts.Writer.TryWrite(timing);
        player.Error+=message=>failure=message;
        var file=route=="cache"?await File.ReadAllBytesAsync(path,token):null;
        int reads=0;
        void Load()
        {
            if(file==null)player.Load(path,0,false);
            else player.LoadTorrent("http://127.0.0.1/embedded-fixture.mkv",0,false,file.LongLength,
                (offset,buffer,count,ct)=>
                {
                    ct.ThrowIfCancellationRequested();
                    Interlocked.Increment(ref reads);
                    int length=(int)Math.Min(count,file.LongLength-offset);
                    if(length>0)Buffer.BlockCopy(file,(int)offset,buffer,0,length);
                    return ValueTask.FromResult(length);
                });
        }
        async Task Until(Func<bool> condition,string context)
        {
            while(!condition())
            {
                if(failure!=null)throw new InvalidDataException(context+": "+failure);
                token.ThrowIfCancellationRequested();
                await Task.Delay(15,token);
            }
        }
        async Task Seek(double seconds)
        {
            player.Seek(seconds,true);
            await Until(()=>Math.Abs(player.State.Position-seconds)<.18,"seek");
            // Acknowledging the target can precede the native restart event.
            await Task.Delay(150,token);
        }
        Load();
        await starts.Reader.ReadAsync(token);
        await Until(()=>player.State.Tracks.Any(t=>t.Type=="sub" && !t.IsExternal),"embedded track");
        var track=player.State.Tracks.Single(t=>t.Type=="sub" && !t.IsExternal);
        Check(track.EmbeddedText && track.Language=="eng","unexpected codec or language");
        Console.WriteLine($"{route} embedded id={track.Id} codec={track.Codec} position={player.State.Position:F3} reads={reads}");
        player.SetEmbeddedTranslation(track.Id);
        await Until(()=>player.State.Tracks.Any(t=>t.Type=="sub" && t.Id==track.Id && t.IsSelected),"select translation source");

        EmbeddedCaption[] cues=[];
        for(int i=0;i<60;i++)
        {
            cues=await player.ReadEmbeddedAsync(track.Id,token);
            if(cues.Any(c=>c.Text.Contains("How are you?")) && cues.Any(c=>c.Text.Contains("Goodbye.")))break;
            await Task.Delay(50,token);
        }
        foreach(var cue in cues)Console.WriteLine($"original {cue.Start}-{cue.End} {cue.Text}");
        var first=cues.Single(c=>c.Text.Contains("How are you?"));
        var second=cues.Single(c=>c.Text.Contains("Goodbye."));
        Check(Math.Abs(first.Start-1000)<150 && Math.Abs(first.End-2500)<150 &&
            Math.Abs(second.Start-3100)<150 && Math.Abs(second.End-4800)<150,"original times changed");
        Check(second.Start>player.State.Position*1000,"did not read the future cue before playback");

        using var translator=new FilmTranslation();
        var source=cues.Select(c=>new TimedCaptions.Cue(c.Start,c.End,c.Text)).ToArray();
        var result=await translator.TranslateEmbeddedAsync(source,player.State.Position,true,token);
        var chinese=result.Single(c=>c.Start==second.Start);
        Check(chinese.End==second.End && chinese.Text.Any(c=>c is >= '一' and <= '鿿'),
            "local model did not produce timed Chinese");
        Console.WriteLine($"translated at {player.State.Position:F3} for {second.Start/1000d:F3}: {chinese.Text}");
        player.Pause();
        await Until(()=>player.State.IsPaused,"pause");
        player.ShowEmbeddedTranslations(track.Id,result.Select(c=>new EmbeddedCaption(c.Start,c.End,c.Text)).ToArray());
        string greeting=result.Single(c=>c.Start==first.Start).Text;
        await Seek((first.Start+first.End)/2000d);
        await Until(()=>player.ScheduledEmbedded==greeting,"first translated cue");
        double fixedPosition=player.State.Position;
        await Task.Delay(200,token);
        Check(player.State.IsPaused && Math.Abs(player.State.Position-fixedPosition)<.1 && player.ScheduledEmbedded==greeting,
            "pause changed the cue");
        player.SetCaptionDelay(3);
        await Until(()=>player.ScheduledEmbedded==null,"caption delay");
        player.SetCaptionDelay(0);
        await Until(()=>player.ScheduledEmbedded==greeting,"caption delay reset");
        await Seek((second.Start+second.End)/2000d);
        await Until(()=>player.ScheduledEmbedded==chinese.Text,"seek to second cue");
        await Seek((first.End+second.Start)/2000d);
        await Until(()=>player.ScheduledEmbedded==null,"gap should be blank");

        await Seek((second.Start+second.End)/2000d);
        await Until(()=>player.ScheduledEmbedded==chinese.Text,"restore second cue");
        player.SetEmbeddedTranslation(0);
        await Until(()=>player.ScheduledEmbedded==null,"turn off translation");
        await Until(()=>player.State.Tracks.Any(t=>t.Type=="sub" && t.Id==track.Id && t.IsSelected),"restore original track");
        string original="";
        for(int i=0;i<40;i++)
        {
            original=await player.ReadSubtitleAsync(token);
            if(original.Contains("Goodbye."))break;
            await Task.Delay(25,token);
        }
        Check(original.Contains("Goodbye."),"original subtitle did not return");

        player.SetEmbeddedTranslation(track.Id);
        player.ShowEmbeddedTranslations(track.Id,[new(second.Start,second.End,"再见")]);
        await Until(()=>player.ScheduledEmbedded=="再见","re-enable");
        player.AddWebVtt("WEBVTT\n\n00:00:00.000 --> 00:00:20.000\nExternal\n\n"u8.ToArray());
        await Until(()=>player.State.Tracks.Any(t=>t.Type=="sub" && t.IsExternal && t.IsSelected),"external selection");
        await Until(()=>player.ScheduledEmbedded==null,"old overlay after track switch");
        player.ShowEmbeddedTranslations(track.Id,[new(second.Start,second.End,"过期译文")]);
        await Task.Delay(200,token);
        Check(player.ScheduledEmbedded==null && (await player.ReadEmbeddedAsync(track.Id,token)).Length==0,
            "old track revived after selection changed");
        Load();
        await starts.Reader.ReadAsync(token);
        await Task.Delay(200,token);
        Check(player.ScheduledEmbedded==null,"old overlay survived another load");
        Console.WriteLine($"PASS {route} future embedded cues, timing, pause, delay, seek, restore, track and source changes");
    }
}
