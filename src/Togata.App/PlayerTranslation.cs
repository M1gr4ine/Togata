using Togata.Translation;

namespace Togata.App;

public partial class PlayerPane
{
    // Native track IDs expire on every load. Only the film-scoped translation
    // cache can follow a quality switch, keyed by identical subtitle bytes.
    private FilmTranslation? _filmTranslation;
    private TranslationApiSettings? _filmApi;
    private TranslationApiSettings? _selectedApi;
    private bool _backendChosen;
    private TranslationApiSettings ApiSettings=>_selectedApi??TranslationApiStore.Current;
    private bool CaptionViaApi=>_backendChosen?_selectedApi!=null:ApiSettings.Enabled;
    private bool SpeechViaApi=>_backendChosen?_selectedApi!=null:ApiSettings.Speech;
    private bool _apiFailureShown;
    private sealed record SubtitleInput(string Path,byte[]? Data);
    private readonly Dictionary<string,SubtitleInput> _translationTracks=new(StringComparer.Ordinal);
    private CancellationTokenSource? _translation,_batch;
    private Subtitle? _translatingSource;
    private bool _manualTranslation,_translatingBatch,_refreshTranslation;
    private double _translationPosition;

    private static TranslationApiSettings[] AvailableApiProfiles()=>TranslationApiStore.Profiles
        .Where(p=>p.ApiKey.Length>0 && !p.Revoked.IsCancellationRequested).ToArray();

    // A playback override lasts for this film only. Switching the slider
    // cannot silently change the user's defaults or authorize a later film.
    private void SetTranslationBackend(TranslationApiSettings? profile)
    {
        if(profile!=null && (profile.ApiKey.Length==0 || profile.Revoked.IsCancellationRequested))return;
        if(_backendChosen && _selectedApi==profile && _filmTranslation?.ApiFailure==null)return;
        var active=_translatingSource??(_manualTranslation?_manualCaption:null);
        var embedded=_embeddedSource;
        StopTranslating(false);
        ReleaseTranslation();
        _backendChosen=true;
        _selectedApi=profile;
        if(embedded!=null){BeginEmbeddedTranslation(embedded);return;}
        if(active==null)return;
        if(CanTranslate(active))ChooseTranslation(active);
        else ChooseCaptionFile(active);
    }

    private FilmTranslation TranslationForFilm()
    {
        var api=ApiSettings;
        if(_filmTranslation!=null && _filmApi==api)return _filmTranslation;
        ReleaseTranslation();
        _filmApi=api;
        return _filmTranslation=CaptionViaApi || SpeechViaApi
            ?new FilmTranslation(new CaptionApi(api.Endpoint,api.Model,api.ApiKey),CaptionViaApi,SpeechViaApi,api.Revoked)
            :new FilmTranslation();
    }

    private void ReleaseTranslation()
    {
        _filmTranslation?.Dispose();
        _filmTranslation=null;
        _filmApi=null;
        _apiFailureShown=false;
    }

    private void TranslationSeek()
    {
        // A new position should not have to wait for the old HTTP response.
        if(_batch!=null && (CaptionViaApi || _embeddedSource!=null))
        {
            _refreshTranslation=true;
            _=_batch.CancelAsync();
        }
    }

    private void ShowApiFallback(FilmTranslation session)
    {
        if(session!=_filmTranslation || _apiFailureShown || session.ApiFailure is not {} error)return;
        _apiFailureShown=true;
        InfoMessage(error+" 本片改用本机翻译。");
    }

    private void StopTranslating(bool reset)
    {
        var job=_translation;
        _translation=null;
        _batch=null;
        _translatingSource=null;
        _translatingBatch=false;
        if(job!=null)
        {
            job.Cancel();
            job.Dispose();
            if(_embeddedSource!=null)_engine?.SetEmbeddedTranslation(0);
            else _engine?.ClearTranslation();
        }
        _embeddedSource=null;
        if(!reset)_manualEmbedded=false;
        if(reset)_translationTracks.Clear();
        else _manualTranslation=false;
    }

    // An unlabelled active track may be explicitly translated from the
    // menu. BeginTranslation still requires language metadata for auto use.
    private bool SelectedNonChinese(Subtitle file)=>(_manualCaption??_chosenSub)==file &&
        CaptionChoice.Rank(file.Language,file.Label)<300;

    private bool EnglishOrUnmarked(Subtitle file)=>CaptionChoice.English(file) ||
        SelectedNonChinese(file) &&
        (string.IsNullOrWhiteSpace(file.Language) || file.Language=="und") && !CaptionChoice.ApiLanguage(file);

    private bool CanTranslate(Subtitle file) => (CaptionViaApi
            ? CaptionChoice.ApiLanguage(file) || SelectedNonChinese(file)
            : EnglishOrUnmarked(file)) &&
        (_translationTracks.ContainsKey(file.Url) || _playlistTracks.Any(t=>t.File==file)
         || CaptionChoice.Trusted(_movie,file,_desk.Films)
         || CaptionChoice.IsDrivePath(file.Url) && Path.GetExtension(file.Url).ToLowerInvariant() is ".srt" or ".vtt");

    private Subtitle? TranslationSource()
    {
        if (!_playing || _manualTrack!=null) return null;
        var source=_manualCaption??_chosenSub;
        if(source==null)return AvailableCaptions().Where(CanTranslate).OrderByDescending(CaptionChoice.English).FirstOrDefault();
        return CanTranslate(source)?source:null;
    }

    private void ChooseTranslation(Subtitle source)
    {
        if (!_playing || !CanTranslate(source)) return;
        CancelSpeechChoice();
        StopTranslating(false);
        if(_filmTranslation?.ApiFailure!=null)ReleaseTranslation();
        _manualTrack=null; _manualTrackSource=null;
        _manualCaption=source;
        _manualTranslation=true;
        _subsOff=false;
        _=LoadCaptionAsync(source);
    }

    private bool TranslationMenu()
    {
        if (TranslationSource() is not {} source) return false;
        int version=_version;
        var api=ApiSettings;
        if (_translation is {} job && _translatingSource==source)
        {
            Option("提前预译",()=>
            {
                if (job==_translation && _version==version && TranslationSource()==source)
                    ChooseCaptionFile(source);
            },true);
            return true;
        }
        if (!CaptionViaApi && !Worker.Supported)
        {
            Caption("本机翻译需要 AVX2 和完整的英中模型，当前保留原文。");
            return false;
        }
        Option("提前预译",()=>
        {
            if (version==_version && TranslationSource()==source && api==ApiSettings) ChooseTranslation(source);
        });
        return true;
    }

    private void RememberSubtitleInput(Subtitle sub,string path,byte[]? data)
    {
        if (data!=null || Path.GetExtension(path).ToLowerInvariant() is ".srt" or ".vtt")
            _translationTracks.TryAdd(sub.Url,new(path,data));
    }

    private void BeginTranslation(Subtitle sub)
    {
        if (_engine==null || _attempt==null || _subsOff || _manualTrack!=null || _translation!=null ||
            _chosenSub!=sub || !_translationTracks.ContainsKey(sub.Url)) return;
        if (_manualCaption!=null ? !_manualTranslation || _manualCaption!=sub : !P.TranslateCaptions) return;
        if(CaptionViaApi)
        {
            if(!CaptionChoice.ApiLanguage(sub) && !(_manualTranslation && _manualCaption==sub && CanTranslate(sub)))return;
        }
        else
        {
            if(!CaptionChoice.English(sub) && !(_manualTranslation && EnglishOrUnmarked(sub)))return;
            if(!Worker.Supported){InfoMessage("本机翻译不可用，继续显示英文字幕");return;}
        }
        _translation=CancellationTokenSource.CreateLinkedTokenSource(_attempt.Token);
        _translatingSource=sub;
        _refreshTranslation=true;
        UpdateTranslation();
    }

    // No background sweep. Only a moving playback clock can request more lines.
    private async void UpdateTranslation()
    {
        if(_embeddedSource!=null){UpdateEmbeddedTranslation();return;}
        if(_translation is not {} job || _translatingBatch || job.IsCancellationRequested ||
            _translatingSource is not {} source || _chosenSub!=source || _engine is not {} engine ||
            _pauseRequested || _scrub.HoldsPosition || !_playing || _subsOff || _manualTrack!=null ||
            !_loadedSubs.TryGetValue(source.Url,out int original))return;
        var state=engine.State;
        if(!state.IsPlaying || state.IsPaused || state.IsBuffering)return;
        double position=Math.Max(0,state.Position-_captionOffset);
        bool refresh=_refreshTranslation;
        if(!refresh && Math.Abs(_translationPosition-position)<.75)return;
        _translationPosition=position;
        _translatingBatch=true;
        var input=_translationTracks[source.Url];
        var data=input.Data;
        using var batch=_batch=CancellationTokenSource.CreateLinkedTokenSource(job.Token);
        var token=batch.Token;
        bool Current()=>_translation==job && !job.IsCancellationRequested && _playing &&
            !_subsOff && _manualTrack==null && _chosenSub==source;
        try
        {
            var translations=TranslationForFilm();
            bool english=CaptionViaApi?CaptionChoice.English(source):EnglishOrUnmarked(source);
            var result=await Task.Run(async ()=>
            {
                if(data==null)
                {
                    if(!CaptionChoice.IsDrivePath(input.Path))throw new InvalidDataException();
                    using var stream=new FileStream(input.Path,FileMode.Open,FileAccess.Read,FileShare.Read);
                    if(stream.Length is <1 or >TimedCaptions.ByteLimit)throw new InvalidDataException();
                    data=new byte[(int)stream.Length];
                    await stream.ReadExactlyAsync(data,token);
                }
                return await translations.TranslateWindowAsync(data,position,true,token,refresh,english);
            },token);
            if(!Current() || token.IsCancellationRequested)return;
            if(input.Data==null)_translationTracks[source.Url]=input with {Data=data};
            // A seek can complete while the worker is translating. Keep its
            // cache, then render the new position on the next tick.
            double elapsed=Math.Max(0,engine.State.Position-_captionOffset)-position;
            // Real API seeks cancel the request. A slower response can still
            // contain several upcoming cues in the 20-second window.
            _refreshTranslation=_scrub.HoldsPosition || elapsed < -5 || elapsed>(CaptionViaApi?20:5);
            if(translations.ApiFailure!=null)ShowApiFallback(translations);
            if(result==null || _refreshTranslation)return;
            if(!await engine.ReplaceTranslationAsync(original,result,token))throw new InvalidDataException();
            if(!Current())return;
            if(refresh && translations.ApiFailure==null)
                InfoMessage(CaptionViaApi?"简体中文 · API 按进度预译":"简体中文 · 按播放进度预译");
        }
        catch(Exception e)
        {
            if(!Current() || token.IsCancellationRequested)return;
            App.Log("cc fallback "+e.GetType().Name);
            StopTranslating(false);
            engine.SelectSubtitle(original);
            InfoMessage((_filmTranslation?.ApiFailure??"翻译暂时不可用。")+" 已保留原文字幕。");
        }
        finally
        {
            if(_batch==batch)_batch=null;
            if(_translation==job)_translatingBatch=false;
        }
    }
}
