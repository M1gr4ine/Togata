using static Togata.Playback.MpvNative;

namespace Togata.Playback;

public sealed partial class MpvPlayer
{
    private int _embeddedTrack;
    private EmbeddedCaption[] _embeddedLines=[];
    private string? _originalReadAhead;
    internal volatile string? ScheduledEmbedded;

    // Keep the original track selected and decoding. This works for both
    // local files and already buffered streams, without reopening the URL.
    public void SetEmbeddedTranslation(int trackId)=>Queue(()=>
    {
        ClearEmbeddedTranslation();
        if(trackId<=0 || !Current || !_started ||
            !_state.Tracks.Any(t=>t.Id==trackId && t.EmbeddedText))return;
        Set("sid",Number(trackId));
        _embeddedTrack=trackId;
        if(Path.IsPathFullyQualified(_state.Source) && Value("demuxer-readahead-secs")<8)
        {
            string old=Text("demuxer-readahead-secs");
            if(old.Length>0 && mpv_set_property_string(_handle,"demuxer-readahead-secs","8")>=0)
                _originalReadAhead=old;
        }
    });

    public Task<EmbeddedCaption[]> ReadEmbeddedAsync(int trackId,CancellationToken token)=>
        OnPlayerAsync(()=>
        {
            if(trackId<=0 || trackId!=_embeddedTrack || !Current || !_started || _seekTime!=0 ||
                Value("sid")!=trackId)return Array.Empty<EmbeddedCaption>();
            return ReadEmbeddedLines(_handle,Math.Max(0,Value("time-pos")-Value("sub-delay")));
        },token);

    public void ShowEmbeddedTranslations(int trackId,IReadOnlyList<EmbeddedCaption> lines)
    {
        var snapshot=lines.Take(64).ToArray();
        Queue(()=>
        {
            if(trackId>0 && _embeddedTrack==trackId)_embeddedLines=snapshot;
        });
    }

    private void ClearEmbeddedTranslation()
    {
        if(_embeddedTrack==0)return;
        _embeddedTrack=0;
        _embeddedLines=[];
        if(_originalReadAhead!=null)
        {
            mpv_set_property_string(_handle,"demuxer-readahead-secs",_originalReadAhead);
            _originalReadAhead=null;
        }
        DisplayEmbedded(null);
    }

    private void UpdateEmbeddedTranslation(PlayerState state)
    {
        if(_embeddedTrack==0)return;
        string? text=null;
        if(Current && _started && _seekTime==0 && state.Tracks.Any(t=>t.Type=="sub" && t.IsSelected && t.Id==_embeddedTrack))
        {
            double time=(state.Position-Value("sub-delay"))*1000;
            foreach(var line in _embeddedLines)
                if(line.Start<=time && time<line.End)
                    text=text==null?line.Text:text+"  "+line.Text;
        }
        DisplayEmbedded(text);
    }

    private void DisplayEmbedded(string? text)
    {
        if(ScheduledEmbedded==text)return;
        // Only hide the original while a translated cue is actually due.
        // An empty window, slow model or missing response leaves it visible.
        if(text!=null && DrawCaptionOverlay("74",text,1280) &&
            (ScheduledEmbedded!=null || mpv_set_property_string(_handle,"sub-visibility","no")>=0))
        {
            ScheduledEmbedded=text;
            return;
        }
        DrawCaptionOverlay("74",null,1280);
        mpv_set_property_string(_handle,"sub-visibility","yes");
        ScheduledEmbedded=null;
    }
}
