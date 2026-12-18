using Togata.Playback;

namespace Togata.App;

public partial class PlayerPane
{
    // _chosenSub is the active load request, including automatic loads. These
    // two fields remember only explicit choices across retries and line changes.
    private Subtitle? _manualCaption;
    private MediaTrack? _manualTrack;
    private string? _manualTrackSource;
    private readonly List<Subtitle> _pickedCaptions=[];
    private IReadOnlyList<Subtitle> _sidecars=[];
    private string? _sidecarSource;
    private int _captionRequest;
    private const string HlsTrackPrefix="togata:video-sub/";
    private sealed record CaptionItem(int Id,Subtitle File,int Rank);
    private CaptionItem[] _playlistTracks=[];
    private readonly HashSet<int> _badCaptions=[];
    private CancellationTokenSource? _captionReading;
    private int _readingId;

    // Each HLS lease owns its track numbers. Do not keep a signed URL or
    // match an unrelated language just because a new source reused an ID.
    private void PreparePlaylistCaptions(IEnumerable<(int Id,string Language,string Name,bool IsCc,bool Forced,bool IsDefault)> list)
    {
        _badCaptions.Clear();
        _playlistTracks=list.Select(track=>
        {
            string clean=Display.Limit(track.Name,80);
            string label=Display.Join(clean.Length==0?"随片字幕":clean,
                string.Equals(track.Language,clean,StringComparison.OrdinalIgnoreCase)?"":Display.Limit(track.Language,32),
                track.IsCc&&!clean.Contains("CC",StringComparison.OrdinalIgnoreCase)?"CC":"",
                track.Forced?"Forced":"");
            int rank=CaptionChoice.Rank(track.Language,label);
            return new CaptionItem(track.Id,new Subtitle(label,HlsTrackPrefix+_version+"/"+track.Id),
                rank==0?0:rank*2+(track.IsDefault?1:0));
        }).ToArray();
        if (_manualCaption is {} previous && previous.Url.StartsWith(HlsTrackPrefix,StringComparison.Ordinal))
        {
            var match=_playlistTracks.FirstOrDefault(x=>x.File.Label==previous.Label);
            if (match!=null) _manualCaption=match.File;
        }
    }

    private void CancelCaptionRead()
    {
        if (_captionReading==null) return;
        ++_readingId;
        _addingSub=null;
        var cancel=_captionReading;
        _captionReading=null;
        cancel.Cancel();
    }


    private void ResetCaptions()
    {
        CancelCaptionRead();
        _playlistTracks=[];
        _badCaptions.Clear();
        _manualTrack=null;
        _manualTrackSource=null;
        _manualCaption=null;
        _pickedCaptions.Clear();
        _sidecars=[];
        _sidecarSource=null;
    }

    private IEnumerable<Subtitle> AvailableCaptions()
    {
        var local=_sidecarSource==_source?.Url ? _sidecars : [];
        return (_movie?.Subtitles ?? []).Concat(local).Concat(_playlistTracks.Select(x=>x.File)).Concat(_pickedCaptions)
            .DistinctBy(s=>s.Url,StringComparer.OrdinalIgnoreCase);
    }

    private void ChooseCaptionTrack(MediaTrack? track)
    {
        CancelCaptionRead();
        _manualTrack=track;
        _manualTrackSource=_source?.Url;
        _subsOff=track==null;
        _manualCaption=_chosenSub=null;
        if (_playing) _engine?.SelectSubtitle(track?.Id ?? 0);
    }

    private void ChooseCaptionFile(Subtitle file)
    {
        _manualTrack=null;
        _manualTrackSource=null;
        _subsOff=false;
        var sub=AvailableCaptions().FirstOrDefault(s=>s.Url.Equals(file.Url,StringComparison.OrdinalIgnoreCase));
        if (sub==null) _pickedCaptions.Add(file);
        _manualCaption=sub ?? file;
        if (_playing) _=LoadCaptionAsync(_manualCaption);
    }

    private async Task LoadCaptionAsync(Subtitle file)
    {
        if (_attempt==null || !_playing) return;
        var token=_attempt.Token;
        if (_addingSub!=file.Url) CancelCaptionRead();
        _chosenSub=file;
        int request=++_captionRequest;
        bool samePending=_addingSub==file.Url;
        // sub-add is asynchronous. Avoid mapping two different files to
        // the same newly observed track ID when the user switches quickly.
        try
        {
            while (_addingSub!=null && !_loadedSubs.ContainsKey(file.Url))
            {
                await Task.Delay(50,token);
                if (token.IsCancellationRequested || request!=_captionRequest || !_playing || _subsOff || _chosenSub!=file) return;
            }
            // Re-select a just-loaded file after Off → On, without retrying
            // the same failed load or adding the file twice.
            if (!samePending || _loadedSubs.ContainsKey(file.Url)) UseSubtitle(file);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }

    private void StartCaptions() => _=StartCaptionsAsync();

    private async Task StartCaptionsAsync()
    {
        if (_engine==null || _attempt==null || _source==null || _movie==null || !_playing) return;
        int version=_version;
        var token=_attempt.Token;
        var source=_source;
        _chosenSub=null;
        if (_subsOff) _engine.SelectSubtitle(0);
        else if (_manualCaption!=null)
        {
            if (_manualCaption.Url.StartsWith(HlsTrackPrefix,StringComparison.Ordinal)
                && !_playlistTracks.Any(x=>x.File==_manualCaption)) _engine.SelectSubtitle(0);
            else _=LoadCaptionAsync(_manualCaption);
        }
        else if (_manualTrack!=null)
        {
            // Track numbers are scoped to one file. Another cut may use the
            // same number for a different language, or not have this track.
            var previous=_manualTrack;
            var match=_engine.State.Tracks.Where(t=>t.Type=="sub" && t.IsExternal==previous.IsExternal
                && t.Title.Equals(previous.Title,StringComparison.OrdinalIgnoreCase)
                && t.Language.Equals(previous.Language,StringComparison.OrdinalIgnoreCase)
                && (t.Title.Length>0 || t.Language.Length>0 || (_manualTrackSource==source.Url && t.Id==previous.Id)))
                .OrderByDescending(t=>t.Id==previous.Id).FirstOrDefault();
            _engine.SelectSubtitle(match?.Id ?? 0);
        }

        // Discover files even if automatic selection is off so they remain
        // available in the menu. Never search beside a stream or a relay.
        if (_movie.Origin==Core.Origin.Personal && source.Local)
        {
            IReadOnlyList<Subtitle> found=[];
            try { found=await Task.Run(()=>CaptionChoice.FindSidecars(source.Url,token),token); }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException or System.Security.SecurityException)
            { App.Log("caption discovery "+e.GetType().Name); }
            if (token.IsCancellationRequested || version!=_version || !_playing || !Busy) return;
            _sidecars=found;
            _sidecarSource=source.Url;
        }
        if (_subsOff || _manualTrack!=null || _manualCaption!=null) return;

        int best=0;
        MediaTrack? preferred=null;
        foreach (var track in _engine.State.Tracks.Where(t=>t.Type=="sub"))
        {
            int rank=CaptionChoice.Rank(track.Language,track.Title)*2;
            if (rank>best || (rank==best && rank>0 && track.IsSelected))
            {
                preferred=track;
                best=rank;
            }
        }
        Subtitle? external=null;
        foreach (var file in AvailableCaptions())
        {
            // Only the current stream's selected, validated subtitle group
            // may load automatically from the network. Never fetch a URL
            // supplied by a playlist import or a movie record.
            var hls=_playlistTracks.FirstOrDefault(x=>x.File==file);
            if (hls!=null && (_badCaptions.Count>=2 || _badCaptions.Contains(hls.Id))) continue;
            if (hls==null && !CaptionChoice.IsDrivePath(file.Url)) continue;
            int rank=hls?.Rank??CaptionChoice.FileRank(file)*2;
            if (rank<=best) continue;
            external=file;
            best=rank;
        }
        if (external!=null)
        {
            if (preferred is {IsSelected:false} && external.Url.StartsWith(HlsTrackPrefix,StringComparison.Ordinal))
                _engine.SelectSubtitle(preferred.Id);
            await LoadCaptionAsync(external);
        }
        else if (preferred is { IsSelected:false }) _engine.SelectSubtitle(preferred.Id);
    }
}
