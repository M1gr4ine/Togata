using Togata.Playback;
using Togata.Translation;

namespace Togata.App;

public partial class PlayerPane
{
    private static async Task EmbeddedPlayerChecks()
    {
        static async Task<FilmTranslation.EmbeddedCall> NextEmbedded()=>
            await FilmTranslation.EmbeddedCalls.Reader.ReadAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(5));
        var first=new MediaTrack(1,"sub","English","eng",true,false){Codec="subrip"};
        var other=first with {Id=2,IsSelected=false,Codec="ass"};
        var jp=other with {Id=3,Language="jpn",Title="日本語"};
        var image=other with {Id=4,Codec="hdmv_pgs_subtitle"};
        var chinese=other with {Id=5,Language="zh-Hans",Title="简体中文"};
        var file=other with {Id=6,IsExternal=true,Title="duplicate external"};
        var unlabeled=other with {Id=7,Language="und",Title=""};
        var audio=first with {Type="audio",Title="audio"};
        var p=new PlayerPane();
        p._engine.State=new(){IsPlaying=true,Tracks=[first,other,jp,image,chinese,file,unlabeled,audio]};
        p.PreparePlaylistCaptions([(9,"eng","HLS English",false,false,true)]);
        var hls=p._playlistTracks.Single().File;
        p._loadedSubs[hls.Url]=file.Id;
        p._loadedSubs["old"]=first.Id;
        p.CaptionTrackOptions(p._engine.State.Tracks,false);
        Check(p._options.Count==8 && p._options.ContainsKey(hls.Label) && p._options.ContainsKey("关闭字幕") &&
            p._messages.Contains("内置字幕") && p._messages.Contains("随片字幕"),"track selection has no duplicate external or audio rows");
        Check(p._active.SequenceEqual([SubtitleTrackName(first)]) && p._options.ContainsKey(SubtitleTrackName(other)) &&
            SubtitleTrackName(unlabeled).Contains("未标注语言"),"same language and anonymous tracks remain individually visible");
        Check(!file.EmbeddedText && !image.EmbeddedText && !audio.EmbeddedText && EmbeddedChinese(chinese) &&
            !EmbeddedEnglish(jp) && EmbeddedEnglish(unlabeled),"embedded text and language eligibility");
        p._options[SubtitleTrackName(image)]();
        Check(p._engine.Selections.Last()==4 && p._translation==null,"PGS can be displayed directly");
        p._options["关闭字幕"]();
        Check(p._engine.Selections.Last()==0 && p._subsOff,"off from main subtitle menu");

        p._engine.Lines=[new(3000,4000,"Hello.")];
        p._engine.State=p._engine.State with {IsPaused=true};
        p.ChooseEmbeddedTranslation(image);
        p.ChooseEmbeddedTranslation(chinese);
        Check(p._embeddedSource==null,"picture and Chinese tracks are not sent for translation");
        p.ChooseEmbeddedTranslation(first);
        Check(p._engine.EmbeddedTrack==1 && !FilmTranslation.EmbeddedCalls.Reader.TryPeek(out _),"no requests on pause");
        p._engine.State=p._engine.State with {IsPaused=false,Position=1.5};
        p._captionOffset=.5;
        p.UpdateTranslation();
        var local=await NextEmbedded();
        Check(local.Position==1 && local.English && !local.Session.HasApi && local.Cues.Single().Start==3000,
            "local embedded English respects subtitle offset and preserves timestamps");
        local.Reply.SetResult([new(3000,4000,"你好")]);
        await Settled(p);
        Check(p._engine.Overlays.Single().Lines.Single()==new EmbeddedCaption(3000,4000,"你好"),"timed translation submitted");
        var profile=new TranslationApiSettings(false,false,"https://example.invalid/v1","sample","synthetic");
        p.SetTranslationBackend(profile);
        var paid=await NextEmbedded();
        Check(paid.Session.ApiCaptions && paid.English,"changing backend restarts selected embedded translation");
        p.ChooseEmbeddedTranslation(jp);
        var japanese=await NextEmbedded();
        Check(paid.Token.IsCancellationRequested && japanese.TrackKey!=paid.TrackKey && !japanese.English,
            "switching text tracks cancels old request and isolates language cache");
        paid.Reply.SetResult([new(3000,4000,"旧轨")]);
        p.TranslationSeek();
        Check(japanese.Token.IsCancellationRequested,"seek cancels embedded API batch");
        japanese.Reply.SetResult([new(3000,4000,"旧位置")]);
        await Settled(p);
        p.UpdateTranslation();
        var final=await NextEmbedded();
        p._options[SubtitleTrackName(other)]();
        final.Reply.SetResult([new(3000,4000,"迟到的译文")]);
        await Task.Delay(50);
        Check(p._engine.Overlays.Count==1 && p._engine.Selections.Last()==other.Id && p._engine.EmbeddedTrack==0 &&
            p._translation==null && !p._manualEmbedded,"manual original wins against all late responses");
        p.ChooseEmbeddedTranslation(jp);
        var failed=await NextEmbedded();
        failed.Reply.SetException(new InvalidDataException());
        await Until(()=>p._translation==null && p._engine.EmbeddedTrack==0);
        Check(p._engine.Selections.Last()==jp.Id,"failure restores the selected original track");
        p.ResetCaptions();
        Console.WriteLine("PASS direct subtitle track selection and explicit rolling embedded translation");
    }
}
