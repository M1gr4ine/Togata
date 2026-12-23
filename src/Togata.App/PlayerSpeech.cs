using Togata.Playback;
using Togata.Speech;

namespace Togata.App;

public partial class PlayerPane
{
    private enum SpeechMode { Ahead,Live }
    private SpeechMode? _speechMode;
    private CancellationTokenSource? _speechLifetime;
    private LiveSpeech? _speech;
    private BufferedSpeech? _bufferedSpeech;
    private long _speechUntil,_speechCheck;
    private int _speechTrack;
    private bool _speechAutomatic,_retryBufferedSpeech;

    private void ToggleSpeech(SpeechMode requested,bool api)
    {
        if(_speechMode==requested){ChooseCaptionTrack(null);return;}
        if(!SpeechWorker.Supported)
        {
            InfoMessage("听译需要新版 Windows、AVX2 和完整的本机模型");
            return;
        }
        ChooseSpeech(requested,false,api);
    }

    private void ChooseSpeech(SpeechMode mode,bool automatic,bool api)
    {
        if(!_playing || _attempt==null){InfoMessage("请在开播后开启听译");return;}
        ChooseCaptionTrack(null);
        if(!automatic)SetTranslationBackend(api?ApiSettings:null);
        _speechAutomatic=automatic;
        _speechMode=mode;
        BeginSpeech();
    }

    partial void CancelSpeechChoice()
    {
        _speechMode=null;
        _speechAutomatic=false;
        _speechCheck=0;
        StopSpeech();
    }

    private void PauseSpeech()
    {
        _speech?.Listen(false);
        if(_speechUntil>0)_engine?.ShowSpeech(null);
        _speechUntil=0;
    }

    private void StopSpeech()
    {
        PauseSpeech();
        if(_bufferedSpeech!=null)_engine?.SetSpeechTimeline(0,null);
        _bufferedSpeech=null;
        _retryBufferedSpeech=false;
        _speech=null;
        _speechLifetime?.Cancel();
        _speechLifetime=null;
    }

    private void ResetSpeechPosition(bool seeking=true)
    {
        if(seeking)TranslationSeek();
        PauseSpeech();
        _bufferedSpeech?.Reset();
        if(_speechMode==SpeechMode.Ahead && _speech!=null && _bufferedSpeech==null)_retryBufferedSpeech=true;
    }

    private void UpdateSpeechClock(PlayerState state)=>_bufferedSpeech?.Update(state.Position,state.Duration,
        !state.IsMuted && state.Volume>0 && !_scrub.HoldsPosition && !state.IsBuffering,CanListen(state),_captionOffset);

    private void StartSpeechForRoute()
    {
        if(_speechAutomatic)
        {
            // A new cut may have real subtitles. Let the normal selector win.
            _speechMode=null;
            _speechAutomatic=false;
            _subsOff=!P.ShowChineseSubtitles;
        }
        _speechCheck=_speechMode==null && !_subsOff && P.AutoSpeech && SpeechWorker.Supported ? Now+800 : 0;
        if(_speechMode!=null)BeginSpeech();
    }

    private int SelectedAudio=>_state.Tracks.FirstOrDefault(t=>t.Type=="audio" && t.IsSelected)?.Id??0;

    private async void BeginSpeech()
    {
        if(!_playing || _attempt==null || _speechMode==null || _speech!=null || _engine==null)return;
        bool live=_speechMode==SpeechMode.Live;
        var audio=_state.Tracks.FirstOrDefault(t=>t.Type=="audio" && t.IsSelected);
        _speechTrack=audio?.Id??0;
        var tag=audio?.Language.Trim();
        if((string.IsNullOrEmpty(tag) || tag.Equals("und",StringComparison.OrdinalIgnoreCase)) &&
            _state.Tracks.Count(t=>t.Type=="audio")<=1)tag=_movie?.Language;
        string mode=SpeechWorker.LanguageHint(tag);
        var session=_speech=new LiveSpeech();
        session.Listen(CanListen(_state));
        var engine=_engine;
        string source=_state.Source;
        int track=_speechTrack;
        var ahead=_bufferedSpeech=!live && audio is {IsExternal:false} && source.Length>0?new BufferedSpeech():null;
        if(ahead!=null)
        {
            UpdateSpeechClock(_state);
            engine.SetSpeechTimeline(track,ahead.At);
        }
        using var lifetime=_speechLifetime=CancellationTokenSource.CreateLinkedTokenSource(_attempt.Token);
        var token=lifetime.Token;
        InfoMessage("正在启动本机 Whisper…");
        void Post(Action callback)
        {
            if(!token.IsCancellationRequested && !Dispatcher.HasShutdownStarted)
                _=Dispatcher.InvokeAsync(()=>{if(_speech==session && _playing && !token.IsCancellationRequested)callback();});
        }
        void LiveCaptionReady(LiveCaption caption,int tag)=>Post(()=>
        {
            int remaining=caption.Remaining(Environment.TickCount64);
            if(remaining==0 || !session.Current(tag) || !CanListen(_state) || _speechTrack!=SelectedAudio)return;
            engine.ShowSpeech(caption.Text);
            _speechUntil=Now+remaining;
        });
        try
        {
            var remote=(live || ahead!=null) && mode!="zh" && SpeechViaApi?TranslationForFilm():null;
            if(remote?.ApiFailure!=null)remote=null;
            async Task<string[]?> Refine(IReadOnlyList<string> lines,CancellationToken ct)
            {
                var result=await remote!.TranslateSpeechAsync(lines,ct);
                if(remote.ApiFailure!=null)Post(()=>ShowApiFallback(remote));
                return result;
            }
            await Task.Run(async ()=>
            {
                if(ahead==null)
                {
                    // A cache miss doesn't authorize sending live dialogue.
                    bool useApi=live && remote!=null;
                    await session.RunAsync(mode,()=>Post(()=>InfoMessage(useApi?"实时听译 · API 翻译文字":"实时听译 · 本地")),
                        LiveCaptionReady,token,translate:useApi?Refine:null,
                        translationPaused:()=>Post(()=>InfoMessage("API 响应较慢，本次实时听译已改用本地")));
                    return;
                }
                // Read the first cached audio while the model and GPU warm up.
                var loading=SpeechDecoder.StartAsync(mode,token);
                try
                {
                    await ahead.RunAsync((start,length,ct)=>engine.ReadSpeechAsync(source,track,start,length,ct),
                        async (samples,ct)=>await (await loading).ReadAsync(samples,ct),
                        ()=>Post(()=>InfoMessage(remote==null?"Whisper 已开启 · 正在按影片进度预译":
                            "Whisper 已开启 · 本机识音，API 预译文字")),token,remote==null?null:Refine);
                    token.ThrowIfCancellationRequested();
                    Post(()=>
                    {
                        _bufferedSpeech=null;
                        _retryBufferedSpeech=engine.State.CacheSeconds<3;
                        engine.SetSpeechTimeline(0,null);
                    });
                    await session.RunAsync(mode,()=>Post(()=>InfoMessage("暂时无法预读音频，已切换到实时听译")),
                        LiveCaptionReady,token,await loading);
                }
                finally { (await loading).Dispose(); }
            },token);
        }
        catch(Exception e)
        {
            if(_speech!=session || token.IsCancellationRequested)return;
            App.Log("Whisper "+e.GetType().Name);
            CancelSpeechChoice();
            InfoMessage("听译已停止，请检查音频输出和本机模型，可在字幕菜单重试");
        }
    }

    private bool CanListen(PlayerState state)=>!state.IsMuted && state.Volume>0 && !state.IsPaused &&
        !state.IsBuffering && !_pauseRequested && !_scrub.HoldsPosition;

    private void UpdateSpeech(PlayerState state)
    {
        if(_speechCheck>0 && Now>=_speechCheck && !state.IsBuffering && state.AudioCodec.Length>0 &&
            _addingSub==null && _captionReading==null && (_movie?.Origin!=Origin.Personal ||
            _source?.Local!=true || _sidecarSource==_source.Url))
        {
            _speechCheck=0;
            bool Untried(Subtitle file)=>!_badCatalogCaptions.Contains(file.Url) &&
                !_playlistTracks.Any(h=>h.File==file && _badCaptions.Contains(h.Id));
            if(!_subsOff && _chosenSub==null && _manualTrack==null && _manualCaption==null && !AvailableCaptions().Any(Untried) &&
                !state.Tracks.Any(t=>t.Type=="sub"))
                ChooseSpeech(SpeechMode.Ahead,true,false);
        }
        if(_speech==null)return;
        if(_speechTrack!=SelectedAudio || _retryBufferedSpeech && CanListen(state) && state.CacheSeconds>=8)
        {
            StopSpeech();
            BeginSpeech();
            return;
        }
        UpdateSpeechClock(state);
        if(!CanListen(state))
        {
            PauseSpeech();
            return;
        }
        _speech.Listen(true);
        if(_speechUntil>0 && Now>=_speechUntil)
        {
            _engine?.ShowSpeech(null);
            _speechUntil=0;
        }
    }
}
