using Togata.Playback;
using Togata.Translation;

namespace Togata.App;

public partial class PlayerPane
{
    private static async Task ApiPlayerChecks()
    {
        var initial=TranslationApiStore.Current;
        var priorProfiles=TranslationApiStore.Profiles;
        bool originalSupport=Worker.Supported;
        try
        {
            TranslationApiStore.Current=new(true,false,"https://api.example.invalid/v1","test-model","test-key");
            Worker.Supported=false;

            // A readable HLS text track is selected automatically when the
            // viewer enabled API translation and automatic caption selection.
            var foreign=new PlayerPane();foreign.P.TranslateCaptions=true;
            foreign._engine.State=new(){IsPlaying=true,Position=5};
            foreign.PreparePlaylistCaptions([(4,"ja","日本語",false,false,true)]);
            await foreign.StartCaptionsAsync();
            var japanese=foreign._requests.Single();
            Check(japanese.Language=="ja","enabled API chooses an identified Japanese track");
            foreign.Loaded(japanese,1,[11]);
            var first=await Next();
            Check(first.Session.HasApi && first.Session.ApiCaptions && !first.English,
                "Japanese rolling batch uses API even without the local model");
            first.Reply.SetResult([21]);
            await Settled(foreign);
            Check(foreign._engine.Translations.Single().Data[0]==21,"API subtitles reach the player");
            foreign._engine.State=foreign._engine.State with {Position=7};
            foreign.UpdateTranslation();
            var oldPosition=await Next();
            foreign.TranslationSeek();
            await Settled(foreign);
            Check(oldPosition.Token.IsCancellationRequested,"seeking cancels the old paid request");
            foreign._engine.State=foreign._engine.State with {Position=40};
            foreign.UpdateTranslation();
            var newPosition=await Next();
            Check(newPosition.Position==40 && newPosition.Refresh,"seeking requests the new position immediately");
            oldPosition.Reply.SetResult([98]);
            newPosition.Reply.SetResult([23]);
            await Settled(foreign);
            Check(foreign._engine.Translations.Count==2 && foreign._engine.Translations.Last().Data[0]==23,
                "old paid request cannot overwrite the new subtitle position");
            foreign._engine.State=foreign._engine.State with {Position=42};
            foreign.UpdateTranslation();
            var slow=await Next();
            foreign._engine.State=foreign._engine.State with {Position=48};
            slow.Reply.SetResult([25]);
            await Settled(foreign);
            Check(foreign._engine.Translations.Last().Data[0]==25,"a slower API can still supply upcoming lines");
            foreign.ChooseCaptionTrack(null);

            // Chinese already present wins over an available foreign track.
            var chinese=new PlayerPane();chinese.P.TranslateCaptions=true;
            chinese._engine.State=new(){IsPlaying=true,Tracks=[new MediaTrack(8,"sub","简体","zh-Hans",false,false)]};
            chinese.PreparePlaylistCaptions([(2,"ja","日本語",false,false,true)]);
            await chinese.StartCaptionsAsync();
            Check(chinese._engine.Selections.Last()==8 && chinese._requests.Count==0,"Chinese track takes precedence over API translation");

            // A deliberate file choice permits an unlabeled SRT, while auto
            // detection never sends an ambiguous language to the service.
            var manual=new PlayerPane();manual.P.TranslateCaptions=false;
            manual._engine.State=new(){IsPlaying=true};
            Subtitle unknown=new("自选字幕",@"C:\captions\unknown.srt");
            var unmarked=new PlayerPane();unmarked.P.TranslateCaptions=true;
            unmarked._engine.State=new(){IsPlaying=true};
            await unmarked.LoadCaptionAsync(unknown);
            unmarked.Loaded(unknown,12,[18]);
            await NoCall();
            Check(unmarked._manualCaption==null && unmarked.Menu().ContainsKey("提前预译"),
                "unmarked active track can be pretranslated but never auto-sent");
            unmarked.Menu()["提前预译"]();
            var unmarkedBatch=await Next();
            Check(unmarkedBatch.Session.ApiCaptions,"explicit pretranslation uses active text");
            unmarkedBatch.Reply.SetResult([29]);
            await Settled(unmarked);
            unmarked.ChooseCaptionTrack(null);
            manual.ChooseCaptionFile(unknown);manual.Loaded(unknown,3,[12]);
            await NoCall();
            Check(manual.Menu().ContainsKey("提前预译"),"explicit unlabeled subtitle offers API");
            manual.Menu()["提前预译"]();
            var chosen=await Next();
            Check(chosen.Session.HasApi && !chosen.English,"manual unknown subtitle uses API");
            chosen.Reply.SetResult([22]);
            await Settled(manual);
            Check(manual._engine.Translations.Single().Original==3,"manual subtitle translated");
            Check(manual.Menu().ContainsKey("提前预译"),"API translation can be stopped");
            manual.Menu()["提前预译"]();
            Check(manual._engine.Selections.Last()==3 && manual._translation==null,"stop keeps the chosen original");

            var failed=new PlayerPane();failed.P.TranslateCaptions=false;
            failed._engine.State=new(){IsPlaying=true};
            failed.ChooseCaptionFile(unknown);failed.Loaded(unknown,7,[13]);
            failed.Menu()["提前预译"]();
            var bad=await Next();
            bad.Reply.SetException(new CaptionApiException("服务暂不可用"));
            await Until(()=>failed._translation==null);
            Check(failed._chosenSub==unknown && failed._engine.Selections.Last()==7 &&
                failed._engine.Translations.Count==0,"API failure restores source");

            // English can continue locally after a failed API batch. The
            // notification should appear once and the viewer may stop it.
            Worker.Supported=true;
            var fallback=new PlayerPane();fallback.P.TranslateCaptions=false;
            fallback._engine.State=new(){IsPlaying=true};
            Subtitle english=new("English",@"C:\captions\english.srt","en");
            fallback.ChooseCaptionFile(english);fallback.Loaded(english,10,[15]);
            fallback.Menu()["提前预译"]();
            var localFallback=await Next();
            Check(localFallback.English && localFallback.Session.HasApi,"English requests the configured API first");
            localFallback.Session.ApiFailure="服务暂不可用。";
            localFallback.Reply.SetResult([24]);
            await Settled(fallback);
            Check(fallback._engine.Translations.Last().Data[0]==24 &&
                fallback._messages.Count(m=>m.Contains("本片改用本机翻译"))==1,"local fallback is displayed and explained");
            fallback._engine.State=fallback._engine.State with {Position=2};
            fallback.UpdateTranslation();
            var repeated=await Next();
            repeated.Reply.SetResult([25]);
            await Settled(fallback);
            Check(fallback._messages.Count(m=>m.Contains("本片改用本机翻译"))==1,"fallback is not repeatedly announced");
            fallback.ChooseCaptionTrack(null);

            TranslationApiStore.Current=new(false,false,"https://api.example.invalid/v1","test-model","test-key");
            var disabled=new PlayerPane();disabled.P.TranslateCaptions=true;
            disabled._engine.State=new(){IsPlaying=true};
            disabled.PreparePlaylistCaptions([(5,"ja","日本語",false,false,true)]);
            await disabled.StartCaptionsAsync();
            Check(disabled._requests.Count==0,"disabled API preserves the former selection behavior");
            disabled.ChooseCaptionFile(unknown);disabled.Loaded(unknown,9,[14]);
            Check(disabled.Menu().ContainsKey("提前预译"),"manual unlabelled subtitles offer local translation");
            disabled.Menu()["提前预译"]();
            var localOnly=await Next();
            Check(!localOnly.Session.HasApi && localOnly.English,"unknown manual file defaults to local English");
            localOnly.Reply.SetResult([26]);
            await Settled(disabled);
            Check(disabled._engine.Translations.Single().Data[0]==26,"manual local caption is displayed");
            disabled.ChooseCaptionTrack(null);
            var profile=new TranslationApiSettings(false,false,"https://api.example.invalid/v1","test-model","test-key","test-id","我的 API");
            var revoked=new TranslationApiSettings(true,true,profile.Endpoint,"old","old-key")
                {Revoked=new CancellationToken(true)};
            TranslationApiStore.Profiles=[profile,revoked,new(false,false,profile.Endpoint,"draft","")];
            Check(AvailableApiProfiles().SequenceEqual([profile]),"revoked and incomplete profiles cannot be picked");
            var pending=new PlayerPane();pending.P.TranslateCaptions=false;
            pending._engine.State=new(){IsPlaying=true};
            pending.ChooseTranslation(english);
            pending.SetTranslationBackend(profile);
            pending.Loaded(english,12,[17]);
            var pendingApi=await Next();
            Check(pendingApi.Session.ApiCaptions,"backend switch while loading keeps pretranslation enabled");
            pendingApi.Reply.SetResult([27]);
            await Settled(pending);
            pending.ChooseCaptionTrack(null);
            var idle=new PlayerPane();idle.P.TranslateCaptions=false;
            idle._engine.State=new(){IsPlaying=true};
            idle.ChooseCaptionFile(english);idle.Loaded(english,11,[16]);
            idle.SetTranslationBackend(profile);
            await NoCall();
            Check(idle._translation==null,"changing backend does not start inactive subtitles");
            idle.Menu()["提前预译"]();
            var explicitApi=await Next();
            Check(explicitApi.Session.HasApi && explicitApi.Session.ApiCaptions,"explicit API works with automatic switches off");
            idle.SetTranslationBackend(null);
            var backToLocal=await Next();
            Check(explicitApi.Token.IsCancellationRequested && !backToLocal.Session.HasApi && backToLocal.English,
                "switch to local cancels active API and restarts translation");
            explicitApi.Reply.TrySetResult([97]);
            backToLocal.Reply.SetResult([27]);
            await Settled(idle);
            Check(idle._engine.Translations.Single().Data[0]==27,"late API result cannot replace local translation");
            idle._engine.State=idle._engine.State with {Position=2};
            idle.UpdateTranslation();
            var localPending=await Next();
            idle.SetTranslationBackend(profile);
            var switchedApi=await Next();
            Check(localPending.Token.IsCancellationRequested && switchedApi.Session.HasApi && switchedApi.Session.ApiCaptions,
                "switch to API cancels active local work and restarts translation");
            localPending.Reply.TrySetResult([96]);
            switchedApi.Reply.SetResult([28]);
            await Settled(idle);
            Check(idle._engine.Translations.Last().Data[0]==28,"selected API result is displayed");
            idle.ChooseCaptionTrack(null);
            Console.WriteLine("PASS optional API caption selection, preference, manual selection and failure");
        }
        finally
        {
            TranslationApiStore.Current=initial;
            TranslationApiStore.Profiles=priorProfiles;
            Worker.Supported=originalSupport;
        }
    }
}
