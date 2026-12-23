using static Togata.Playback.MpvNative;

namespace Togata.Playback;

public sealed partial class MpvPlayer
{
    private Func<double,string?>? _speechLookup;
    private int _speechAudio,_translatedTrack;
    internal volatile string? ScheduledSpeech;

    // The callback only looks up prepared cues. Never run inference or dispatch
    // to WPF on the native playback thread.
    public void SetSpeechTimeline(int audioId,Func<double,string?>? lookup)=>Queue(()=>
    {
        ClearScheduledSpeech();
        _speechAudio=audioId;
        _speechLookup=lookup;
    },key:"speech-timeline");

    private void ClearScheduledSpeech()
    {
        _speechLookup=null;
        if(ScheduledSpeech!=null)DrawSpeech(null);
        ScheduledSpeech=null;
    }

    private void UpdateScheduledSpeech(PlayerState state)
    {
        if(_speechLookup==null)return;
        string? cue=null;
        if(Current && _started && _seekTime==0 && !state.IsMuted && state.Volume>0 &&
            state.Tracks.Any(t=>t.Type=="audio" && t.Id==_speechAudio && t.IsSelected))
        {
            try { cue=_speechLookup(state.Position-Value("sub-delay")); }
            catch(Exception){ClearScheduledSpeech();return;}
        }
        if(cue==ScheduledSpeech)return;
        DrawSpeech(cue);
        ScheduledSpeech=cue;
    }

    // Use one private WebVTT track, independent of the source track.
    // A late result must not replace a new selection.
    public Task<bool> ReplaceTranslationAsync(int original,ReadOnlyMemory<byte> data,CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        string text=WebVttText(data);
        int generation=Volatile.Read(ref _generation);
        var done=new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        Queue(()=>
        {
            bool applied=false;
            int added=0;
            try
            {
                if(token.IsCancellationRequested || generation!=Volatile.Read(ref _generation) ||
                    !Current || !_started || original<=0)return;
                int previous=_translatedTrack;
                var tracks=ReadTracks(true).Where(t=>t.Type=="sub").ToArray();
                if(!tracks.Any(t=>t.Id==original && t.IsExternal) ||
                    !tracks.Any(t=>t.IsSelected && (t.Id==original || t.Id==previous)))return;
                Command(_handle,"sub-add","memory://"+text,"auto","Togata · 中文字幕","zh-Hans");
                added=ReadTracks(true).FirstOrDefault(t=>t.Type=="sub" && t.IsExternal &&
                    !tracks.Any(old=>old.Id==t.Id))?.Id??0;
                if(added==0 || token.IsCancellationRequested)return;
                Set("sid",Number(added));
                if(previous>0)Command(_handle,"sub-remove",Number(previous));
                _translatedTrack=added;
                applied=true;
            }
            catch(InvalidOperationException){ /* Leave the original available. */ }
            finally
            {
                _metadataDirty=true;
                if(!applied && added>0)
                {
                    try {Command(_handle,"sub-remove",Number(added));}
                    catch(InvalidOperationException){}
                }
                done.TrySetResult(applied);
            }
        });
        return done.Task.WaitAsync(token);
    }

    public void ClearTranslation()=>Queue(()=>
    {
        if(_translatedTrack==0)return;
        try { if(Current)Command(_handle,"sub-remove",Number(_translatedTrack)); }
        catch(InvalidOperationException){}
        _translatedTrack=0;
        _metadataDirty=true;
    });
}
