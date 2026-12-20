using Togata.Playback;
using Togata.Speech;

namespace Togata.App;

public partial class PlayerPane
{
    private string? _speechMode;
    private CancellationTokenSource? _speechLifetime;
    private LiveSpeech? _speech;
    private long _speechUntil,_speechCheck;
    private int _speechTrack;
    private bool _speechAutomatic;

    private void SpeechMenu()
    {
        if(!SpeechWorker.Supported)
        {
            Caption("Whisper 听译需要新版 Windows、AVX2 和完整的本机模型。");
            return;
        }
        Option("Whisper 实时听译",()=>ChooseSpeech("auto"),_speechMode=="auto","多语种 → 中文 · 只处理本播放器的声音");
        Option("Whisper 英语听译",()=>ChooseSpeech("en"),_speechMode=="en","英语 → 中文 · 跳过语种检测");
        Option("Whisper 中文听写",()=>ChooseSpeech("zh"),_speechMode=="zh","中文原声 · 直接转写");
    }

    private void ChooseSpeech(string mode,bool automatic=false)
    {
        if(!_playing || _attempt==null){InfoMessage("请在开播后开启听译");return;}
        ChooseCaptionTrack(null);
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
        _speech=null;
        _speechLifetime?.Cancel();
        _speechLifetime=null;
    }

    private void StartSpeechForRoute()
    {
        if(_speechAutomatic)
        {
            // A new cut may have real subtitles. Let the normal selector win.
            _speechMode=null;
            _speechAutomatic=false;
            _subsOff=!P.ShowChineseSubtitles;
        }
        _speechCheck=_speechMode==null && !_subsOff && P.AutoSpeech && SpeechWorker.Supported ? Now+1800 : 0;
        if(_speechMode!=null)BeginSpeech();
    }

    private int SelectedAudio=>_state.Tracks.FirstOrDefault(t=>t.Type=="audio" && t.IsSelected)?.Id??0;

    private async void BeginSpeech()
    {
        if(!_playing || _attempt==null || _speechMode==null || _speech!=null)return;
        var mode=_speechMode;
        var audio=_state.Tracks.FirstOrDefault(t=>t.Type=="audio" && t.IsSelected);
        _speechTrack=audio?.Id??0;
        if(mode=="auto")
        {
            var hint=audio?.Language.ToLowerInvariant() switch
            {
                "eng"=>"en","chi" or "zho"=>"zh","fra" or "fre"=>"fr","rus"=>"ru","bul"=>"bg",
                "jpn"=>"ja","kor"=>"ko","spa"=>"es","deu" or "ger"=>"de",
                null or "" or "und"=>_state.Tracks.Count(t=>t.Type=="audio")<=1?_movie?.Language:"auto",
                var lang=>lang
            };
            if(hint!=null && SpeechWorker.ValidMode(hint))mode=hint;
        }
        var session=_speech=new LiveSpeech();
        using var lifetime=_speechLifetime=CancellationTokenSource.CreateLinkedTokenSource(_attempt.Token);
        var token=lifetime.Token;
        InfoMessage("正在启动本机 Whisper…");
        void Post(Action callback)
        {
            if(!token.IsCancellationRequested && !Dispatcher.HasShutdownStarted)
                _=Dispatcher.InvokeAsync(()=>{if(_speech==session && _playing && !token.IsCancellationRequested)callback();});
        }
        try
        {
            await Task.Run(()=>session.RunAsync(mode,
                ()=>Post(()=>InfoMessage(_state.IsMuted || _state.Volume<=0?"取消静音后开始听译":"Whisper 已开启 · 听译会延迟几秒")),
                (line,tag)=>Post(()=>
                {
                    if(!session.Current(tag) || _scrub.HoldsPosition || _pauseRequested)return;
                    _engine?.ShowSpeech(line.Chinese);
                    _speechUntil=Now+Math.Clamp(line.Chinese.Length*170,2600,5400);
                }),token),token);
        }
        catch(Exception e)
        {
            if(_speech!=session || token.IsCancellationRequested)return;
            App.Log("Whisper "+e.GetType().Name);
            CancelSpeechChoice();
            InfoMessage("听译已停止，请检查音频输出和本机模型，可在字幕菜单重试");
        }
    }

    private void UpdateSpeech(PlayerState state)
    {
        if(_speechCheck>0 && Now>=_speechCheck && !state.IsBuffering && _addingSub==null && _captionReading==null)
        {
            _speechCheck=0;
            bool Untried(Subtitle file)=>!_badCatalogCaptions.Contains(file.Url) &&
                !_playlistTracks.Any(h=>h.File==file && _badCaptions.Contains(h.Id));
            if(!_subsOff && _chosenSub==null && _manualTrack==null && _manualCaption==null && !AvailableCaptions().Any(Untried) &&
                !state.Tracks.Any(t=>t.Type=="sub") && state.AudioCodec.Length>0)
                ChooseSpeech("auto",true);
        }
        if(_speech==null)return;
        if(_speechTrack!=SelectedAudio)
        {
            StopSpeech();
            BeginSpeech();
            return;
        }
        if(state.IsMuted || state.Volume<=0 || state.IsPaused || state.IsBuffering || _pauseRequested || _scrub.HoldsPosition)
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
