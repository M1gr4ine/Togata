using System.Diagnostics;
using System.Threading.Channels;
using Togata.Core;
using Togata.Playback;
using Togata.Translation;

internal static class QualityRun
{
    // Only a shipped source selected by exact catalogue ID/title is permitted.
    // No window, device control, user profile, or external translation service.
    public static async Task<int> Test(string name,int target,string[] options)
    {
        var list=Catalog.Load("content");
        if(options.Contains("--nasa")) list.AddRange(Catalog.ReadNasa("content"));
        if(options.Contains("--foreign"))
            foreach(var site in new[]{Catalog.Recent,Catalog.Documentaries,Catalog.World}) list.AddRange(Catalog.ReadStation("content",site));
        var film=list.Single(f=>f.Id==name||f.Title==name);
        var mode=QualityPolicy.Choices.Single(q=>q.Target()==target);
        var sources=MovieSource.RankFor(film.Sources,mode).Where(s=>mode.Matches(s)&&!s.Local&&!s.IsHls).ToArray();
        if(sources.Length==0){Console.Error.WriteLine("No exact progressive source");return 2;}
        var src=sources.First();
        Console.WriteLine($"{film.Title} / {mode.Title()} {new Uri(src.Url).Host} {src.Width}x{src.Height} {src.Megabits:0.00} Mb/s");
        using var timeout=new CancellationTokenSource(TimeSpan.FromSeconds(70));
        var ct=timeout.Token;
        using var cache=new ProgressiveCache(film.Sources.Select(s=>s.Url));
        bool warm=options.Contains("--warm");
        bool relay=warm||options.Contains("--relay");
        if (relay && !ProgressiveCache.SupportsCatalogUrl(src.Url))
            throw new InvalidOperationException("Unsupported relay source");
        if(warm)
        {
            var preparation=Stopwatch.StartNew();
            if(!await cache.PreheatAsync(src.Url,ct)) throw new InvalidDataException("Preheat failed");
            Console.WriteLine($"preheated={preparation.ElapsedMilliseconds}ms");
        }
        using var stream=relay ? cache.TryOpenForPlayback(src.Url,allowColdStart:true)
            ?? throw new InvalidOperationException("Relay unavailable") : null;
        await using var player = new MpvPlayer(0,headless:true,headlessGpu:true);
        player.SetMuted(true);
        var first=new TaskCompletionSource<PlaybackStart>(TaskCreationOptions.RunContinuationsAsynchronously);
        var errors=Channel.CreateUnbounded<string>();
        player.PlaybackStarted+=s=>first.TrySetResult(s);
        player.Error+=e=>{errors.Writer.TryWrite(e);first.TrySetException(new InvalidOperationException("Source failed"));};
        async Task Until(Func<bool> ok)
        {
            while(!ok())
            {
                if (errors.Reader.TryRead(out _))throw new InvalidOperationException("Player error");
                await Task.Delay(20,ct);
            }
        }
        var watch=Stopwatch.StartNew();
        string operation="open";
        byte[]? translatedTrack=null;
        var translations=new FilmTranslation();
        byte[]? englishBytes=null;
        TimedCaptions? translatedCues=null;
        TimedCaptions? englishCues=null;
        string? englishPath=null;
        try
        {
            player.Load(stream?.Url??src.Url,0,true);
            var timing=await first.Task.WaitAsync(TimeSpan.FromSeconds(32),ct);
            await Until(()=>player.State.Width>0 && player.State.Duration>0);
            var s=player.State;
            Console.WriteLine($"loaded={timing.FileLoadedMs:0} restart={timing.RestartMs:0} ms actual={s.Width}x{s.Height} duration={s.Duration:F2} video={s.VideoCodec} hw={s.HardwareDecoder} audio={s.AudioCodec} drop={s.DroppedFrames}");
            if (s.Width!=src.Width || s.Height!=src.Height || !Catalog.SameCut((int)Math.Round(s.Duration),film.DurationSeconds))
                throw new InvalidDataException("Dimensions or cut mismatch");
            if(options.Contains("--speech-overlay"))
            {
                player.ShowSpeech(@"天空中有一颗美丽的蓝色星球。{\an8}");
                await Until(()=>player.SpeechOverlayCount>=1);
                player.ShowSpeech(null);
                await Until(()=>player.SpeechOverlayCount>=2);
                Console.WriteLine("PASS libmpv accepted caption overlay and removal");
            }
            if (options.Contains("--cc"))
            {
                operation="captions";
                using var http=Network.CreateClient();
                var track=film.Subtitles.First(t=>t.Language=="en"&&CaptionChoice.Trusted(film,t,list));
                using var response=await Network.OpenAsync(http,new Uri(track.Url),ct);
                byte[] original=await Network.ReadLimitedAsync(response.Content,TimedCaptions.ByteLimit,ct);
                if (track.Encoding=="windows-1252") original=System.Text.Encoding.Convert(
                    System.Text.CodePagesEncodingProvider.Instance.GetEncoding(1252)!,System.Text.Encoding.UTF8,original);
                var cues=TimedCaptions.Parse(original);
                englishBytes=original;
                englishCues=cues;
                if(options.Contains("--cc-follow"))
                {
                    var folder=Path.GetFullPath(Path.Combine("artifacts","online-cc"));
                    Directory.CreateDirectory(folder);
                    var extension=new Uri(track.Url).AbsolutePath.EndsWith(".srt",StringComparison.OrdinalIgnoreCase)?".srt":".vtt";
                    englishPath=Path.Combine(folder,Links.Hash(film.Id+track.Url)+extension);
                    await File.WriteAllBytesAsync(englishPath,original,ct);
                    player.AddSubtitle(englishPath);
                    await Until(()=>player.State.Tracks.Any(t=>t.Type=="sub" && t.IsExternal && t.IsSelected));
                }
                int count=0;
                async Task Add(byte[] bytes)
                {
                    int last=player.State.Tracks.Count(t=>t.Type=="sub" && t.IsExternal);
                    player.AddWebVtt(bytes);
                    await Until(()=>player.State.Tracks.Count(t=>t.Type=="sub" && t.IsExternal)>last &&
                        player.State.Tracks.Any(t=>t.IsExternal && t.Type=="sub" && t.IsSelected));
                    count++;
                }
                var sw=Stopwatch.StartNew();
                var converted=await translations.TranslateAsync(original,0,ct,async data=>
                {
                    await Add(data);
                    Console.WriteLine($"first machine track {sw.ElapsedMilliseconds}ms");
                });
                await Add(converted);
                var done=TimedCaptions.Parse(converted);
                translatedTrack=converted;translatedCues=done;
                if (cues.Cues.Count!=done.Cues.Count || !cues.Cues.Zip(done.Cues).All(x=>
                    x.First.Start==x.Second.Start && x.First.End==x.Second.End)) throw new InvalidDataException();
                Console.WriteLine($"translated {done.Cues.Count} cues, {count} machine tracks, timing verified, {sw.ElapsedMilliseconds}ms");
            }
            if(options.Contains("--drag"))
            {
                operation="playing remote drag";
                player.Play();
                await Until(()=>player.State.IsPlaying && player.State.Position>0.25);
                var result=new TaskCompletionSource<PlayerState>(TaskCreationOptions.RunContinuationsAsynchronously);
                double final=s.Duration*.91;
                void Landed(double ms)
                {
                    var frame=player.State;
                    if(Math.Abs(frame.Position-final)<.5) result.TrySetResult(frame);
                }
                player.SeekCompleted+=Landed;
                try
                {
                    foreach(double f in new[]{.76,.17,.55})
                    {
                        player.Seek(s.Duration*f,true);
                        await Task.Delay(140,ct);
                    }
                    var clock=Stopwatch.StartNew();
                    player.Seek(final,true);
                    var landed=await result.Task.WaitAsync(TimeSpan.FromSeconds(13.5),ct);
                    await Until(()=>player.State.Position>final+.4 && player.State.IsPlaying);
                    if (landed.IsPaused || landed.Width!=src.Width || landed.Height!=src.Height)
                        throw new InvalidDataException("Lost play state or resolution");
                    Console.WriteLine($"playing drag={final:F3} actual={landed.Position:F3} continued={player.State.Position:F3} elapsed={clock.ElapsedMilliseconds}ms");
                }
                finally {player.SeekCompleted-=Landed;}
            }
            else if(!options.Contains("--no-seek"))
            {
                var seek=Channel.CreateUnbounded<double>();
                player.SeekCompleted+=ms=>seek.Writer.TryWrite(ms);
                IEnumerable<double> steps=options.Contains("--stress") ? new[]{.48,.12,.82,.03,.70,.33,.95,.01}.Select(f=>s.Duration*f)
                    : options.Contains("--far")?[s.Duration*0.48]:[8,s.Duration*0.48];
                foreach (var when in steps)
                {
                    operation=$"seek {when:F3}";
                    player.Seek(when,exact:true);
                    var seekWatch=Stopwatch.StartNew();
                    double ms=0;
                    do
                    {
                        if(errors.Reader.TryRead(out _))throw new InvalidDataException("decoder failed");
                        if(seekWatch.ElapsedMilliseconds>15000)throw new TimeoutException();
                        if(seek.Reader.TryRead(out var latest))ms=latest;
                        await Task.Delay(25,ct);
                    }while(ms<=0 || Math.Abs(player.State.Position-when)>=0.6);
                    Console.WriteLine($"jump={when:F2} seekMs={ms:F1} errorMs={Math.Abs(player.State.Position-when)*1000:F1}");
                }
            }
            if(stream?.IsFaulted==true)throw new IOException("Relay failure");
            int change=Array.IndexOf(options,"--switch");
            if(change>=0)
            {
                operation="switch";
                var desired=QualityPolicy.Choices.Single(m=>m.Target()==int.Parse(options[change+1]));
                var next=MovieSource.RankFor(film.Sources,desired).First(t=>t.Url!=src.Url && !t.Local && !t.IsHls &&
                    desired.Matches(t) && QualityPolicy.SameRendition(src.DurationSeconds,t.DurationSeconds));
                var at=QualityPolicy.ResumeAt(player.State.Position,player.State.Duration,next.DurationSeconds);
                player.Stop();
                stream?.Dispose();
                using var other=relay?cache.TryOpenForPlayback(next.Url,allowColdStart:true)
                    ?? throw new InvalidDataException("Next relay unavailable"):null;
                string address=other?.Url??next.Url;
                var changed=new TaskCompletionSource<PlaybackStart>(TaskCreationOptions.RunContinuationsAsynchronously);
                player.PlaybackStarted+=e=>{if(e.Source==address)changed.TrySetResult(e);};
                player.Load(address,at,true);
                var t=await changed.Task.WaitAsync(TimeSpan.FromSeconds(26),ct);
                await Until(()=>player.State.Source==address && player.State.Width>0 && player.State.Duration>0);
                Console.WriteLine($"switch initial pos={player.State.Position:F3}s");
                if(at>0)
                {
                    var wait=Stopwatch.StartNew();
                    while(Math.Abs(player.State.Position-at)>.55 && wait.ElapsedMilliseconds<12000)
                    {
                        await Task.Delay(100,ct);
                    }
                    Console.WriteLine($"switch settle={wait.ElapsedMilliseconds}ms pos={player.State.Position:F3}s");
                }
                var frame=player.State;
                double delta=Math.Abs(at-frame.Position);
                Console.WriteLine($"switched={desired.Title()} actual={frame.Width}x{frame.Height} at={at:F2}s restart={t.RestartMs:F1}ms error={delta*1000:F1}ms paused={frame.IsPaused}");
                if (frame.Width!=next.Width || frame.Height!=next.Height || !frame.IsPaused ||
                    delta>.55 || !QualityPolicy.SameRendition(next.DurationSeconds,(int)Math.Round(frame.Duration)) ||
                    other?.IsFaulted==true) throw new InvalidDataException("Switch lost time, pause state, dimensions or cut");
                if(options.Contains("--cc-follow"))
                {
                    operation="captions after switch";
                    if(englishPath==null || englishBytes==null || englishCues==null || translatedCues==null || translatedTrack==null)
                        throw new InvalidOperationException("--cc-follow requires --cc");
                    var before=frame.Tracks.Where(t=>t.Type=="sub").ToArray();
                    Console.WriteLine($"after switch embedded={before.Count(t=>!t.IsExternal)} external={before.Count(t=>t.IsExternal)}");
                    if(before.Any(t=>t.IsExternal)) throw new InvalidDataException("Previous file's external subtitle remained");
                    player.AddSubtitle(englishPath);
                    await Until(()=>player.State.Tracks.Any(t=>t.Type=="sub" && t.IsExternal && t.IsSelected));
                    var cue=translatedCues.Cues.Where(c=>c.Start>10000 && c.End-c.Start>=1600)
                        .OrderBy(c=>Math.Abs(c.Start-at*1000)).First();
                    var english=englishCues.Cues.Single(c=>c.Start==cue.Start && c.End==cue.End);
                    double midpoint=(cue.Start+cue.End)/2000.0;
                    player.Seek(midpoint,exact:true);
                    await Until(()=>Math.Abs(player.State.Position-midpoint)<.6);
                    static string Compact(string text)=>string.Concat(text.Where(ch=>!char.IsWhiteSpace(ch)));
                    async Task<bool> HasCue(string expected)
                    {
                        var sw=Stopwatch.StartNew();
                        while(sw.ElapsedMilliseconds<4000)
                        {
                            if(Compact(await player.ReadSubtitleAsync(ct)).Contains(Compact(expected),StringComparison.Ordinal))return true;
                            await Task.Delay(50,ct);
                        }
                        return false;
                    }
                    if(!await HasCue(english.Text)) throw new InvalidDataException("English subtitle text mismatch");
                    Console.WriteLine("English external track reloaded, selected, and matches cue text");
                    async Task AddTranslated(byte[] data)
                    {
                        int count=player.State.Tracks.Count(t=>t.Type=="sub" && t.IsExternal);
                        player.AddWebVtt(data);
                        await Until(()=>player.State.Tracks.Count(t=>t.Type=="sub" && t.IsExternal)>count &&
                            player.State.Tracks.Any(t=>t.Type=="sub" && t.IsExternal && t.IsSelected));
                    }
                    var reuse=Stopwatch.StartNew();
                    var again=await translations.TranslateAsync(englishBytes,player.State.Position,ct,
                        _=>throw new InvalidDataException("Repeated preview after a quality switch"));
                    if(!translatedTrack.AsSpan().SequenceEqual(again)) throw new InvalidDataException("Changed CC");
                    Console.WriteLine($"completed CC available after {reuse.Elapsed.TotalMilliseconds:F2}ms");
                    await AddTranslated(again);
                    var againCues=TimedCaptions.Parse(again);
                    cue=againCues.Cues.Single(c=>c.Start==cue.Start && c.End==cue.End);
                    var selected=player.State.Tracks.Single(t=>t.Type=="sub" && t.IsSelected);
                    if(!await HasCue(cue.Text) || player.State.Tracks.Single(t=>t.Type=="sub" && t.IsSelected).Id!=selected.Id ||
                        !player.State.IsPaused || player.State.Position*1000<cue.Start || player.State.Position*1000>cue.End)
                        throw new InvalidDataException("Translated track not visible at its cue time");
                    Console.WriteLine($"translated selected={selected.IsSelected} external={selected.IsExternal} cue={cue.Start}-{cue.End}ms pos={player.State.Position:F3}s text-matches=true");
                }
                player.Stop();
            }
            Console.WriteLine($"PASS headless decoder · {(relay?warm?"preheated":"cold relay":"direct")}");
            return 0;
        }
        catch(Exception ex)
        {
            Console.WriteLine($"FAIL {operation} {ex.GetType().Name} after {watch.ElapsedMilliseconds}ms pos={player.State.Position:F3} duration={player.State.Duration:F1} pause={player.State.IsPaused} buffering={player.State.IsBuffering} ahead={player.State.CacheSeconds:F2}");
            return 1;
        }
        finally {player.Stop();}
    }

}
