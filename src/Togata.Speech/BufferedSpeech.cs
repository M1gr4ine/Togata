namespace Togata.Speech;

// The read cursor, speech boundaries and displayed cues all use media time.
// Pausing or changing the playback rate never advances a caption by wall time.
public sealed class BufferedSpeech
{
    private const int Rate=16000;
    private const double LookAhead=16,Chunk=6;
    private sealed record Cue(double Start,double End,string Text,string? Source);
    private readonly object sync=new();
    private readonly List<Cue> cues=[];
    private int epoch;
    private double position,duration,captionPosition;
    private bool enabled,playing;
    private CancellationTokenSource? extracting,refining;

    public void Update(double seconds,double length,bool active,bool moving,double captionOffset=0)
    {
        lock(sync)
        {
            if(seconds<position-.5 || seconds>position+4)ResetCore();
            position=seconds;
            captionPosition=seconds-Math.Min(0,captionOffset);
            duration=length;
            enabled=active;
            playing=moving;
            cues.RemoveAll(c=>c.End<position-30);
        }
    }

    public void Reset()
    {
        lock(sync)ResetCore();
    }

    private void ResetCore()
    {
        epoch++;
        enabled=false;
        cues.Clear();
        if(extracting!=null)_=extracting.CancelAsync();
        if(refining!=null)_=refining.CancelAsync();
    }

    public string? At(double seconds)
    {
        lock(sync)
        {
            if(!enabled)return null;
            for(int i=cues.Count-1;i>=0;i--)
            {
                var cue=cues[i];
                if(seconds>=cue.Start)return seconds<cue.End?cue.Text:null;
            }
            return null;
        }
    }

    // Returning normally requests process-loopback fallback. A seek invalidates
    // in-flight work without killing a warm decoder or waiting on the UI.
    public async Task RunAsync(Func<double,double,CancellationToken,Task<short[]>> read,
        Func<float[],CancellationToken,Task<SpeechLine>> decode,Action ready,CancellationToken token,
        Func<IReadOnlyList<string>,CancellationToken,Task<string[]?>>? translate=null)
    {
        if(translate==null)
        {
            await DecodeAsync(read,decode,ready,token,false).ConfigureAwait(false);
            return;
        }
        using var lifetime=CancellationTokenSource.CreateLinkedTokenSource(token);
        var online=RefineAsync(translate,lifetime.Token);
        try {await DecodeAsync(read,decode,ready,token,true).ConfigureAwait(false);}
        finally
        {
            lifetime.Cancel();
            try {await online.ConfigureAwait(false);}
            catch(OperationCanceledException) when(lifetime.IsCancellationRequested){}
        }
    }

    // Never put an HTTP round trip on the decoder's critical path. A local cue
    // is already scheduled, and a late result cannot change a line mid-sentence.
    private async Task RefineAsync(Func<IReadOnlyList<string>,CancellationToken,Task<string[]?>> translate,
        CancellationToken token)
    {
        while(true)
        {
            await Task.Delay(250,token).ConfigureAwait(false);
            Cue[] pending;
            int generation;
            using var batch=CancellationTokenSource.CreateLinkedTokenSource(token);
            lock(sync)
            {
                if(!enabled || !playing)continue;
                pending=cues.Where(c=>c.Source!=null && c.Start>captionPosition+.25).Take(8).ToArray();
                if(pending.Length==0)continue;
                generation=epoch;
                refining=batch;
            }
            try
            {
                var lines=await translate(pending.Select(c=>c.Source!).ToArray(),batch.Token).ConfigureAwait(false);
                lock(sync)
                {
                    if(generation!=epoch || batch.IsCancellationRequested)continue;
                    if(lines==null || lines.Length!=pending.Length)return;
                    for(int i=0;i<pending.Length;i++)
                    {
                        var cue=pending[i];
                        int index=cues.IndexOf(cue);
                        if(index<0)continue;
                        bool replace=cue.Start>captionPosition+.25 && !string.IsNullOrWhiteSpace(lines[i]);
                        cues[index]=cue with {Text=replace?lines[i]:cue.Text,Source=null};
                    }
                }
            }
            catch(OperationCanceledException) when(batch.IsCancellationRequested){}
            catch(Exception){return;} // The optional translator must not stop local captions.
            finally {lock(sync)refining=null;}
        }
    }

    private async Task DecodeAsync(Func<double,double,CancellationToken,Task<short[]>> read,
        Func<float[],CancellationToken,Task<SpeechLine>> decode,Action ready,CancellationToken token,bool refine)
    {
        int generation=-1,misses=0;
        bool announced=false,finished=false;
        double origin=0,cursor=0;
        var window=new TimedVoiceWindow();
        var segments=new List<(float[] Audio,long Start,long End)>();
        void Emit(float[] pcm,long start,long end)=>segments.Add((pcm,start,end));
        while(true)
        {
            token.ThrowIfCancellationRequested();
            double now,end;
            bool active,moving;
            lock(sync)
            {
                (now,end,active,moving)=(position,duration,enabled,playing);
                if(generation!=epoch || !finished && misses==0 && cursor<now-1)
                {
                    generation=epoch;
                    origin=cursor=Math.Max(0,now-.15);
                    window=new();
                    finished=false;
                    misses=0;
                }
            }
            if(!active || !moving || finished || cursor>now+LookAhead-Chunk)
            {
                await Task.Delay(120,token).ConfigureAwait(false);
                continue;
            }
            double count=Math.Min(Chunk,now+LookAhead-cursor);
            if(end>0)count=Math.Min(count,end-cursor);
            short[] pcm=[];
            if(count>.04)
            {
                using var block=CancellationTokenSource.CreateLinkedTokenSource(token);
                lock(sync)
                {
                    if(epoch!=generation)continue;
                    extracting=block;
                }
                try {pcm=await read(cursor,count,block.Token).ConfigureAwait(false);}
                catch(Exception) when(!token.IsCancellationRequested){ /* Optional cache read. */ }
                finally {lock(sync)extracting=null;}
                token.ThrowIfCancellationRequested();
                lock(sync)if(epoch!=generation)continue;
                if(pcm.Length==0)
                {
                    if(end>0 && cursor>=end-.6)finished=true;
                    else
                    {
                        if(cursor<now+1 && ++misses>=3)return;
                        // Catch up if this was the first read and the player
                        // has already moved beyond that point in the cache.
                        if(cursor==origin)origin=cursor=Math.Max(cursor,now);
                        await Task.Delay(cursor>now+2?500:250,token).ConfigureAwait(false);
                        continue;
                    }
                }
                else if(!announced)
                {
                    announced=true;
                    ready();
                }
            }
            misses=0;
            segments.Clear();
            window.Push(pcm,Emit);
            cursor+=pcm.Length/(double)Rate;
            if(end>0 && cursor>=end-.04 || finished)
            {
                window.Finish(Emit);
                finished=true;
            }
            foreach(var segment in segments)
            {
                double from=origin+segment.Start/(double)Rate;
                double until=origin+segment.End/(double)Rate+.16;
                while(true)
                {
                    lock(sync)if(epoch!=generation || enabled && playing)break;
                    await Task.Delay(100,token).ConfigureAwait(false);
                }
                lock(sync)
                {
                    if(epoch!=generation)break;
                    if(until<=position)continue;
                }
                // Finish the one in-flight packet before reusing the worker's
                // request/reply pipe. A seek discards its result and all queued audio.
                var line=await decode(segment.Audio,token).ConfigureAwait(false);
                token.ThrowIfCancellationRequested();
                lock(sync)
                {
                    if(epoch!=generation)break;
                    if(until<=position || string.IsNullOrWhiteSpace(line.Chinese))continue;
                    string? source=refine && !line.IsChinese && !string.IsNullOrWhiteSpace(line.Original)
                        ?line.Original:null;
                    cues.Add(new(from,until,line.Chinese,source));
                    if(cues.Count>128)cues.RemoveAt(0);
                }
            }
        }
    }
}
