using Togata.Playback;
using Togata.Translation;

namespace Togata.Translation
{
    static class Worker { public static bool Supported { get; set; }=true; }
}

namespace Togata.App
{
    public partial class PlayerPane
    {
        private readonly List<string> _messages=[];
        private readonly Dictionary<string,Action> _options=[];
        private readonly List<string> _active=[];
        private void Option(string name,Action click,bool active=false,string? detail=null)
        {
            _options.Add(name,click);
            if(active)_active.Add(name);
        }
        private void Caption(string value)=>_messages.Add(value);
        private void InfoMessage(string value)=>_messages.Add(value);
        private Dictionary<string,Action> Menu()
        {
            _options.Clear(); TranslationMenu();
            return _options;
        }
        private void Loaded(Subtitle file,int id,byte[] bytes)=>CaptionLoaded(file,id,file.Url,bytes,_version,_attempt.Token);
        private static async Task<FilmTranslation.Call> Next() =>
            await FilmTranslation.Calls.Reader.ReadAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(5));
        private static async Task Until(Func<bool> ready)
        {
            for(int i=0;i<500 && !ready();i++)await Task.Delay(10);
            if(!ready())throw new TimeoutException("translation did not settle");
        }
        private static async Task Settled(PlayerPane p)=>await Until(()=>!p._translatingBatch);
        private static async Task NoCall()
        {
            await Task.Delay(40);
            Check(!FilmTranslation.Calls.Reader.TryPeek(out _),"unexpected rolling batch");
        }

        private static async Task TranslationChecks()
        {
            byte[] aBytes=[11], bBytes=[22];
            Subtitle a=new("English A",@"C:\captions\a.en.vtt","en");
            Subtitle b=new("English B",@"C:\captions\b.en.vtt","en");
            var p=new PlayerPane();
            p.P.TranslateCaptions=false;
            p._engine.State=new(){IsPlaying=true,Position=11.5};
            p._captionOffset=1.5;
            p.ChooseCaptionFile(a);p.Loaded(a,1,aBytes);
            Check(p.TranslationSource()==a && p.Menu().ContainsKey("提前预译"),"English translation offered");
            p.Menu()["提前预译"]();
            var first=await Next();
            Check(first.Input.SequenceEqual(aBytes) && first.Position==10 && first.Playing && first.Refresh,"first batch uses adjusted position");
            Check(p.Menu().ContainsKey("提前预译"),"active translation can stop");
            first.Reply.SetResult([55]);
            await Settled(p);
            Check(p._engine.Translations.Count==1 && p._engine.Translations[0].Original==1 &&
                p._engine.Translations[0].Data.SequenceEqual(new byte[]{55}) && p._chosenSub==a,"replace translation against original track");
            p.UpdateTranslation();
            await NoCall();
            p._engine.State=p._engine.State with {Position=13,IsPaused=true};p.UpdateTranslation();
            p._engine.State=p._engine.State with {IsPaused=false,IsBuffering=true};p.UpdateTranslation();
            p._engine.State=p._engine.State with {IsBuffering=false,IsPlaying=false};p.UpdateTranslation();
            p._engine.State=p._engine.State with {IsPlaying=true};
            p._pauseRequested=true;p.UpdateTranslation();p._pauseRequested=false;
            p._scrub.HoldsPosition=true;p.UpdateTranslation();p._scrub.HoldsPosition=false;
            await NoCall();
            p.UpdateTranslation();
            var second=await Next();
            Check(second.Position==11.5 && !second.Refresh,"progress starts next bounded batch");
            second.Reply.SetResult(null);
            await Settled(p);
            Check(p._engine.Translations.Count==1,"unchanged result avoided refresh");
            p._engine.State=p._engine.State with {Position=14};p.UpdateTranslation();
            var seek=await Next();
            p._engine.State=p._engine.State with {Position=41.5};
            seek.Reply.SetResult([56]);
            await Settled(p);
            Check(p._engine.Translations.Count==1,"in-flight old-position result not displayed");
            p.UpdateTranslation();
            var moved=await Next();
            Check(moved.Position==40 && moved.Refresh,"seek requests current position with cache refresh");
            moved.Reply.SetResult([57]);
            await Settled(p);
            Check(p._engine.Translations.Count==2 && p._engine.Translations.Last().Data[0]==57,"seek result displayed");
            p._engine.State=p._engine.State with {Position=43};p.UpdateTranslation();
            var stopping=await Next();
            int clearBefore=p._engine.Clears, displays=p._engine.Translations.Count;
            p.Menu()["提前预译"]();
            Check(stopping.Token.IsCancellationRequested && p._engine.Clears>clearBefore && p._chosenSub==a &&
                p._engine.Selections.Last()==1 && p.Menu().ContainsKey("提前预译"),"stop restores English");
            stopping.Reply.SetResult([58]);
            await Task.Delay(50);
            Check(p._engine.Translations.Count==displays,"late stopped job did not display");

            p.Menu()["提前预译"]();
            var old=await Next();
            p.ChooseCaptionFile(b);p.Loaded(b,2,bBytes);
            Check(old.Token.IsCancellationRequested && p._chosenSub==b,"changing caption cancels old translation");
            p.Menu()["提前预译"]();
            var newCaption=await Next();
            Check(newCaption.Input.SequenceEqual(bBytes),"new subtitle input");
            old.Reply.SetResult([60]);
            newCaption.Reply.SetResult([61]);
            await Settled(p);
            Check(p._chosenSub==b && p._engine.Translations.Last().Original==2 && p._engine.Translations.Last().Data[0]==61,
                "old subtitle result cannot override new selection");

            var session=newCaption.Session;
            p.StopTranslating(true);p._version++;p._loadedSubs.Clear();
            await p.StartCaptionsAsync();
            Check(p._requests.Last()==b && p._manualTranslation,"quality change reloads selected English subtitle");
            p.Loaded(b,8,bBytes.ToArray());
            var quality=await Next();
            Check(quality.Session==session && quality.Refresh && quality.Input.SequenceEqual(bBytes),"quality change reuses film session");
            quality.Reply.SetResult([62]);
            await Settled(p);
            Check(p._engine.Translations.Last().Original==8,"quality change uses new track id");
            p._engine.State=p._engine.State with {Position=45};p.UpdateTranslation();
            var oldFilm=await Next();
            p._version++;p.ResetCaptions();p._loadedSubs.Clear();p._chosenSub=null;
            Check(oldFilm.Token.IsCancellationRequested && session.Disposed && p._filmTranslation==null,"new film releases old translation");
            p.CaptionLoaded(a,7,a.Url,[123],p._version-1,p._attempt.Token);
            Check(p._translationTracks.Count==0 && p._loadedSubs.Count==0,"late caption load from old film ignored");
            displays=p._engine.Translations.Count;
            oldFilm.Reply.SetResult([63]);
            await Task.Delay(50);
            Check(p._chosenSub==null && p._engine.Translations.Count==displays,"old movie cannot set captions");

            var f=new PlayerPane();f.P.TranslateCaptions=false;f._engine.State=new(){IsPlaying=true};
            f.ChooseCaptionFile(a);f.Loaded(a,4,aBytes);f.Menu()["提前预译"]();
            var fail=await Next();
            fail.Reply.SetException(new InvalidDataException());
            await Until(()=>f._translation==null);
            Check(f._chosenSub==a && f._engine.Selections.Last()==4 && f.Menu().ContainsKey("提前预译"),"failure restores original and offers retry");
            f.Menu()["提前预译"]();
            var retry=await Next();
            f.ChooseCaptionTrack(null);
            Check(retry.Token.IsCancellationRequested && f._subsOff && f._engine.Selections.Last()==0,"turning captions off cancels translation");
            retry.Reply.SetResult([64]);
            await Task.Delay(50);
            Check(f._engine.Translations.Count==0 && f._subsOff,"late result cannot restore subtitles");

            var h=new PlayerPane();h.P.TranslateCaptions=false;h._engine.State=new(){IsPlaying=true};
            h.PreparePlaylistCaptions([(1,"en","Original",true,false,true)]);
            var original=h._playlistTracks.Single().File;
            h.ChooseCaptionFile(original);h.Loaded(original,1,[8]);h.Menu()["提前预译"]();
            var prior=await Next();
            h.StopTranslating(true);h._version++;h._loadedSubs.Clear();
            h.PreparePlaylistCaptions([(1,"es","Otro",true,false,true),(3,"en","Original",true,false,true)]);
            await h.StartCaptionsAsync();
            var replacement=h._playlistTracks.Single(t=>t.Id==3).File;
            Check(h._manualCaption==replacement && h._manualTranslation,"HLS follows label rather than reused id");
            h.Loaded(replacement,2,[9]);
            var current=await Next();
            Check(current.Input.SequenceEqual(new byte[]{9}) && prior.Token.IsCancellationRequested,"HLS new lease uses new bytes");
            prior.Reply.SetResult([65]);current.Reply.SetResult([66]);
            await Settled(h);
            Check(h._chosenSub==replacement && h._engine.Translations.Single().Original==2 &&
                h._engine.Translations.Single().Data[0]==66,"old HLS result cannot override new lease");
            h.ChooseCaptionTrack(new MediaTrack(5,"sub","简体","zh-Hans",false,false));
            Check(h._translation==null && h._engine.Selections.Last()==5,"manual embedded Chinese wins");
            var startupPaused=new PlayerPane();startupPaused.P.TranslateCaptions=false;
            startupPaused._engine.State=new(){IsPlaying=true,IsPaused=true,Position=20};
            startupPaused.ChooseCaptionFile(a);startupPaused.Loaded(a,7,aBytes);
            startupPaused.Menu()["提前预译"]();
            await NoCall();
            startupPaused._engine.State=startupPaused._engine.State with {IsPaused=false};
            startupPaused.UpdateTranslation();
            var resumed=await Next();
            Check(resumed.Position==20 && resumed.Refresh,"paused start begins only after resuming");
            resumed.Reply.SetResult([69]);
            await Settled(startupPaused);
            startupPaused.ChooseCaptionTrack(null);
            var delayed=new PlayerPane();delayed.P.TranslateCaptions=false;delayed._engine.State=new(){IsPlaying=true};
            delayed.ChooseCaptionFile(a);delayed.Loaded(a,3,aBytes);delayed.Menu()["提前预译"]();
            var pending=await Next();
            var replace=new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            delayed._engine.DelayedTranslation=replace;
            pending.Reply.SetResult([70]);
            await Until(()=>delayed._engine.Translations.Count==1);
            delayed.ChooseCaptionTrack(null);
            replace.SetResult(false);
            await Task.Delay(50);
            Check(delayed._subsOff && delayed._translation==null && delayed._engine.Selections.Last()==0 &&
                !delayed._messages.Any(m=>m.Contains("翻译暂时不可用")),"late native replacement after off does not restore or report failure");

            var automatic=new PlayerPane();automatic.P.TranslateCaptions=true;automatic._engine.State=new(){IsPlaying=true};
            automatic.PreparePlaylistCaptions([(4,"en","English",true,false,true)]);
            await automatic.StartCaptionsAsync();
            var autoSource=automatic._requests.Single();
            automatic.Loaded(autoSource,1,[71]);
            var auto=await Next();
            automatic.ChooseCaptionTrack(new MediaTrack(5,"sub","简体","zh-Hans",false,false));
            auto.Reply.SetResult([72]);
            await Task.Delay(50);
            Check(auto.Token.IsCancellationRequested && automatic._engine.Selections.Last()==5 &&
                automatic._engine.Translations.Count==0 && automatic.Menu().Count==0,"manual Chinese overrides pending automatic translation");

            Worker.Supported=false;
            var unsupported=new PlayerPane();unsupported.P.TranslateCaptions=false;unsupported._engine.State=new(){IsPlaying=true};
            unsupported.ChooseCaptionFile(a);unsupported.Loaded(a,1,aBytes);
            Check(!unsupported.Menu().ContainsKey("提前预译") && unsupported._messages.Any(m=>m.Contains("AVX2")),"unavailable local model is explained");
            Worker.Supported=true;
            await NoCall();
        }
    }
}
