using System.Diagnostics;
using Togata.Translation;

namespace Togata.App;

public partial class PlayerPane
{
    // Track IDs and HLS payloads belong to one playback lease. Only completed
    // translations of byte-identical captions may follow a quality switch.
    private FilmTranslation? _filmTranslation;
    private sealed record EnglishInput(Subtitle Source,string Path,byte[]? Data)
    {
        public Subtitle? Completed { get; set; }
    }
    private readonly Dictionary<string,EnglishInput> _englishTracks=new(StringComparer.Ordinal);
    private readonly Dictionary<string,byte[]> _machineCues=new(StringComparer.Ordinal);
    private CancellationTokenSource? _translation;
    private Subtitle? _translatingSource, _preview;
    private bool _manualTranslation;
    private int _translationNumber;

    private void ClearPreview()
    {
        if (_preview!=null) _machineCues.Remove(_preview.Url);
        _preview=null;
    }

    private void StopTranslating(bool reset)
    {
        var job=_translation;
        _translation=null;
        _translatingSource=null;
        ClearPreview();
        job?.Cancel();
        if (reset)
        {
            _englishTracks.Clear();
            _machineCues.Clear();
        }
        else _manualTranslation=false;
    }

    private bool CanTranslate(Subtitle file) => CaptionChoice.English(file) &&
        (_englishTracks.ContainsKey(file.Url) || _playlistTracks.Any(t=>t.File==file)
         || CaptionChoice.Trusted(_movie,file,_desk.Films)
         || CaptionChoice.IsDrivePath(file.Url) && Path.GetExtension(file.Url).ToLowerInvariant() is ".srt" or ".vtt");

    private Subtitle? TranslationSource()
    {
        if (!_playing || _manualTrack!=null || _subsOff) return null;
        if (_manualCaption!=null) return CanTranslate(_manualCaption)?_manualCaption:null;
        if (_chosenSub is not { } selected) return AvailableCaptions().FirstOrDefault(CanTranslate);
        if (CanTranslate(selected)) return selected;
        if (selected==_preview) return _translatingSource;
        return _englishTracks.Values.FirstOrDefault(t=>t.Completed==selected)?.Source;
    }

    private void ChooseTranslation(Subtitle source)
    {
        if (!_playing || !CanTranslate(source)) return;
        CancelSpeechChoice();
        StopTranslating(false);
        _manualTrack=null; _manualTrackSource=null;
        _manualCaption=source;
        _manualTranslation=true;
        _subsOff=false;
        if (_englishTracks.TryGetValue(source.Url,out var input) && input.Completed!=null)
            _=LoadCaptionAsync(input.Completed);
        else _=LoadCaptionAsync(source);
    }

    private void TranslationMenu()
    {
        if (TranslationSource() is not {} source) return;
        int version=_version;
        if (_translation!=null && _translatingSource==source)
        {
            int number=_translationNumber;
            Option("停止翻译，保留英文",()=>
            {
                // A completion may arrive while the user still has this menu open.
                if (number==_translationNumber && _version==version && TranslationSource()==source)
                    ChooseCaptionFile(source);
            },false,"正在翻译   ·   "+source.Label);
            return;
        }
        void Choose()
        {
            if (version==_version && TranslationSource()==source) ChooseTranslation(source);
        }
        if (_englishTracks.TryGetValue(source.Url,out var input) && input.Completed is {} track)
        {
            bool selected=_loadedSubs.TryGetValue(track.Url,out int id) &&
                _state.Tracks.Any(t=>t.Type=="sub" && t.IsSelected && t.Id==id);
            Option(track.Label,Choose,selected,source.Label);
        }
        else if (!Worker.Supported) Caption("本机翻译需要 AVX2 和完整的英中模型，当前保留英文字幕。");
        else Option("翻成简体中文",Choose,false,"本机英译中   ·   "+source.Label);
    }

    private void RememberEnglish(Subtitle sub,string path,byte[]? data)
    {
        if (CaptionChoice.English(sub) && (data!=null || Path.GetExtension(path).ToLowerInvariant() is ".srt" or ".vtt"))
            _englishTracks.TryAdd(sub.Url,new(sub,path,data));
    }

    private bool RestoreAfterTranslationError(Subtitle failed)
    {
        if (_chosenSub!=failed || _subsOff || !_machineCues.Remove(failed.Url)) return false;
        bool preview=failed==_preview;
        var source=preview?_translatingSource:_englishTracks.Values.FirstOrDefault(t=>t.Completed==failed)?.Source;
        if (source==null) return false;
        if (preview) ClearPreview();
        else
        {
            _englishTracks[source.Url].Completed=null;
            _filmTranslation=null;
        }
        _chosenSub=source;
        if (_loadedSubs.TryGetValue(source.Url,out int original)) _engine?.SelectSubtitle(original);
        InfoMessage(preview?"预览暂时不可用，翻译完成前保留英文":"译文加载失败，已恢复英文字幕");
        return true;
    }

    private void BeginTranslation(Subtitle sub)
    {
        if (_engine==null || _attempt==null || _subsOff || _manualTrack!=null || _translation!=null ||
            _chosenSub!=sub || !_englishTracks.TryGetValue(sub.Url,out var input)) return;
        if (_manualCaption!=null ? !_manualTranslation || _manualCaption!=sub : !P.TranslateCaptions) return;
        if (input.Completed!=null) { _=LoadCaptionAsync(input.Completed); return; }
        if (!Worker.Supported) { InfoMessage("本机翻译不可用，继续显示英文字幕"); return; }
        _=TranslateEnglishAsync(input,_engine.State.Position,_attempt.Token);
    }

    private async Task TranslateEnglishAsync(EnglishInput input,double position,CancellationToken attempt)
    {
        var source=input.Source;
        var translations=_filmTranslation??=new();
        var path=input.Path;
        var data=input.Data;
        var clock=Stopwatch.StartNew();
        using var job=CancellationTokenSource.CreateLinkedTokenSource(attempt);
        _translation=job;
        _translatingSource=source;
        int version=_version;
        string id="togata:cc/"+version+"/"+(++_translationNumber)+"/"+Links.Hash(source.Url);
        bool Current()=>_translation==job && !job.IsCancellationRequested && version==_version && _playing &&
            !_subsOff && _manualTrack==null && (_manualCaption==null || _manualTranslation && _manualCaption==source) &&
            (_chosenSub==source || _preview!=null && _chosenSub==_preview);
        void Apply(byte[] cues,bool final)
        {
            if (!Current()) return;
            ClearPreview();
            string key=id+(final?"/full":"/start");
            _machineCues[key]=cues;
            var caption=new Subtitle(final?"简体中文 · 本机翻译":"简体中文 · 翻译中",key,"zh-Hans");
            if (final) input.Completed=caption;
            else _preview=caption;
            _=LoadCaptionAsync(caption);
            App.Log($"cc translated final={final} elapsed={clock.ElapsedMilliseconds}ms");
        }
        try
        {
            var result=await Task.Run(async ()=>
            {
                if (data==null)
                {
                    if (!CaptionChoice.IsDrivePath(path)) throw new InvalidDataException();
                    using var stream=new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.Read);
                    if(stream.Length is <1 or >TimedCaptions.ByteLimit)throw new InvalidDataException();
                    data=new byte[(int)stream.Length];
                    await stream.ReadExactlyAsync(data,job.Token);
                }
                return await translations.TranslateAsync(data,position,job.Token,async preview=>
                {
                    if(!job.IsCancellationRequested)await Dispatcher.InvokeAsync(()=>Apply(preview,false));
                });
            },job.Token);
            if(!Current())return;
            Apply(result,true);
        }
        catch(Exception e)
        {
            if(!Current())return;
            App.Log("cc fallback "+e.GetType().Name);
            ClearPreview();
            _chosenSub=source;
            if(_loadedSubs.TryGetValue(source.Url,out var original))_engine?.SelectSubtitle(original);
            InfoMessage("翻译暂时不可用，保留英文字幕");
        }
        finally
        {
            if (_translation==job) { _translation=null; _translatingSource=null; }
        }
    }
}
