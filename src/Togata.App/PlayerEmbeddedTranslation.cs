using Togata.Playback;
using Togata.Translation;

namespace Togata.App;

public partial class PlayerPane
{
    private MediaTrack? _embeddedSource;
    private bool _manualEmbedded;

    private static bool EmbeddedChinese(MediaTrack track)=>
        CaptionChoice.Rank(track.Language,track.Title)>=300 || CaptionChoice.Rank(track.Language,"")>=300;

    private static bool EmbeddedEnglish(MediaTrack track)
    {
        var file=new Subtitle(track.Title,"",track.Language);
        return CaptionChoice.English(file) || CaptionChoice.English(file with {Label=""}) ||
            (string.IsNullOrWhiteSpace(track.Language) || track.Language=="und") && !CaptionChoice.ApiLanguage(file);
    }

    private void ChooseEmbeddedTranslation(MediaTrack track)
    {
        if(!_playing || !track.EmbeddedText || EmbeddedChinese(track) || _engine==null ||
            !_engine.State.Tracks.Any(t=>t.EmbeddedText && t.Id==track.Id))return;
        ChooseCaptionTrack(track);
        if(_filmTranslation?.ApiFailure!=null)ReleaseTranslation();
        BeginEmbeddedTranslation(track);
    }

    private void BeginEmbeddedTranslation(MediaTrack track)
    {
        if(_attempt==null || _engine==null || !track.EmbeddedText || EmbeddedChinese(track) || _translation!=null)return;
        if(!CaptionViaApi && (!EmbeddedEnglish(track) || !Worker.Supported))
        {
            _manualEmbedded=false;
            InfoMessage(Worker.Supported?"本地预译支持英语，其他外语请切换到 API。已保留原字幕。":
                "本地翻译模型不可用，已保留原字幕。");
            return;
        }
        _manualEmbedded=true;
        _embeddedSource=track;
        _translation=CancellationTokenSource.CreateLinkedTokenSource(_attempt.Token);
        _refreshTranslation=true;
        _engine.SetEmbeddedTranslation(track.Id);
        InfoMessage(CaptionViaApi?"内置字幕预译 · API 按播放进度翻译":"内置字幕预译 · 本地英译中");
        UpdateEmbeddedTranslation();
    }

    private async void UpdateEmbeddedTranslation()
    {
        if(_translation is not {} job || _translatingBatch || job.IsCancellationRequested ||
            _embeddedSource is not {} track || _engine is not {} engine || !_playing || _subsOff)return;
        bool Moving()=>!_pauseRequested && !_scrub.HoldsPosition &&
            engine.State is {IsPlaying:true,IsPaused:false,IsBuffering:false};
        if(!Moving())return;
        double position=Math.Max(0,engine.State.Position-_captionOffset);
        if(!_refreshTranslation && Math.Abs(_translationPosition-position)<.75)return;
        _translationPosition=position;
        _refreshTranslation=false;
        _translatingBatch=true;
        using var batch=_batch=CancellationTokenSource.CreateLinkedTokenSource(job.Token);
        var token=batch.Token;
        bool Current()=>_translation==job && !token.IsCancellationRequested && _embeddedSource==track &&
            _playing && !_subsOff && _manualTrack?.Id==track.Id;
        try
        {
            var lines=await engine.ReadEmbeddedAsync(track.Id,token);
            if(!Current() || !Moving() || lines.Length==0)return;
            var cues=lines.Select(c=>new TimedCaptions.Cue(c.Start,c.End,c.Text)).ToArray();
            var session=TranslationForFilm();
            string key=$"{_version}/{track.Id}";
            var translated=await Task.Run(()=>session.TranslateEmbeddedAsync(cues,position,true,token,EmbeddedEnglish(track),key),token);
            if(!Current())return;
            if(session.ApiFailure!=null)ShowApiFallback(session);
            if(translated.Count>0)
                engine.ShowEmbeddedTranslations(track.Id,translated.Select(c=>new EmbeddedCaption(c.Start,c.End,c.Text)).ToArray());
        }
        catch(Exception e)
        {
            if(!Current())return;
            App.Log("embedded subtitle fallback "+e.GetType().Name);
            StopTranslating(false);
            InfoMessage((_filmTranslation?.ApiFailure??"内置字幕预译暂时不可用。")+" 已保留原文字幕。");
            RefreshSubtitleOptions();
        }
        finally
        {
            if(_batch==batch)_batch=null;
            if(_translation==job)_translatingBatch=false;
        }
    }
}
