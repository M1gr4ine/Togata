using System.Threading.Channels;
using Togata.Playback;
using Togata.Translation;

namespace Togata.Translation
{
    // No native model, network, GUI or process. Tests release preview and final
    // results independently, including callbacks already queued when cancelled.
    static class Worker { public static bool Supported { get; set; }=true; }
    static class LocalTranslation
    {
        internal sealed record Call(byte[] Input, CancellationToken Token, Func<byte[],Task> Preview)
        {
            public readonly TaskCompletionSource<byte[]> Reply=new(TaskCreationOptions.RunContinuationsAsynchronously);
        }
        internal static readonly Channel<Call> Calls=Channel.CreateUnbounded<Call>();
        public static Task<byte[]> TranslateAsync(byte[] data,double position,CancellationToken token,Func<byte[],Task>? preview)
        {
            var call=new Call(data,token,preview??(_=>Task.CompletedTask));
            Calls.Writer.TryWrite(call);
            return call.Reply.Task;
        }
    }
}

namespace Togata.App
{
    public partial class PlayerPane
    {
        private sealed class Queue
        {
            public bool Delay;
            public Action? Next;
            public Task InvokeAsync(Action action)
            {
                if (Delay) Next=action; else action();
                return Task.CompletedTask;
            }
        }
        private readonly Queue Dispatcher=new();
        private PlayerState _state=>_engine.State;
        private readonly List<string> _messages=[];
        private readonly Dictionary<string,Action> _options=[];
        private void Option(string name,Action click,bool active=false,string? detail=null)=>_options.Add(name,click);
        private void Caption(string value)=>_messages.Add(value);
        private void InfoMessage(string value)=>_messages.Add(value);
        private Dictionary<string,Action> Menu()
        {
            _options.Clear(); TranslationMenu();
            return _options;
        }

        private sealed record Run(Hold Context,LocalTranslation.Call Call)
        {
            public async Task Finish(bool fail=false)
            {
                if (fail) Call.Reply.SetException(new InvalidDataException());
                else Call.Reply.SetResult([42]);
                var dispatch=await Context.Posted.Task.WaitAsync(TimeSpan.FromSeconds(5));
                dispatch();
            }
        }

        private static async Task<Run> Launch(Action select)
        {
            var hold=new Hold();
            var prior=SynchronizationContext.Current;
            SynchronizationContext.SetSynchronizationContext(hold);
            try { select(); }
            finally { SynchronizationContext.SetSynchronizationContext(prior); }
            var call=await LocalTranslation.Calls.Reader.ReadAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(5));
            return new(hold,call);
        }
        private void Loaded(Subtitle file,int id,byte marker) =>
            CaptionLoaded(file,id,file.Url,[marker],_version,_attempt.Token);

        private static async Task TranslationChecks()
        {
            var p=new PlayerPane();
            p.P.TranslateCaptions=false;
            Subtitle a=new("English A",@"C:\captions\a.en.vtt","en");
            Subtitle b=new("English B",@"C:\captions\b.en.vtt","en");
            p.ChooseCaptionFile(a);p.Loaded(a,1,11);
            p.ChooseCaptionFile(b);p.Loaded(b,2,22);
            p.ChooseCaptionFile(a);
            Check(p.TranslationSource()==a && p._engine.Selections.Last()==1,"return from B to cached A");
            var first=await Launch(p.Menu()["翻成简体中文"]);
            Check(first.Call.Input.SequenceEqual(new byte[]{11}),"uses original A bytes");
            await first.Call.Preview([55]);
            var oldPreview=p._requests.Last();
            p.Loaded(oldPreview,3,55);
            Check(p.Menu().ContainsKey("停止翻译，保留英文"),"cancel available in preview");
            p.Menu()["停止翻译，保留英文"]();
            Check(first.Call.Token.IsCancellationRequested && p._preview==null && p._engine.Selections.Last()==1 &&
                p.Menu().Keys.SequenceEqual(["翻成简体中文"]),"cancel restores English and removes stale preview");
            int requests=p._requests.Count;
            await first.Finish();
            Check(p._requests.Count==requests && p._chosenSub==a,"no delayed completion over stop");

            var retry=await Launch(p.Menu()["翻成简体中文"]);
            await retry.Call.Preview([56]);
            Check(p._requests.Last().Url!=oldPreview.Url,"retry never selects previous partial preview");
            await retry.Finish();
            var fullA=p._requests.Last();
            p.Loaded(fullA,4,42);
            Check(p.Menu().ContainsKey("简体中文 · 本机翻译"),"complete track for A");
            p.ChooseCaptionFile(b);
            Check(p.Menu().Keys.SequenceEqual(["翻成简体中文"]),"A translation not offered for B");
            var second=await Launch(p.Menu()["翻成简体中文"]);
            Check(second.Call.Input.SequenceEqual(new byte[]{22}),"uses original B bytes");
            await second.Finish();
            var fullB=p._requests.Last();
            p.Loaded(fullB,5,42);
            p.ChooseCaptionFile(a);p.Menu()["简体中文 · 本机翻译"]();
            Check(p._engine.Selections.Last()==4 && p._chosenSub==fullA && p._manualTranslation,"cached A selected after B");
            p.ChooseCaptionFile(b);p.Menu()["简体中文 · 本机翻译"]();
            Check(p._engine.Selections.Last()==5 && p._chosenSub==fullB,"B keeps its own translated track");

            p.StopTranslating(true);p._version++;p._loadedSubs.Clear();
            await p.StartCaptionsAsync();
            Check(p._requests.Last()==b && p._manualTranslation,"same movie quality change reloads B");
            var hold=new Hold();
            var prior=SynchronizationContext.Current;
            SynchronizationContext.SetSynchronizationContext(hold);
            try { p.Loaded(b,8,22); }
            finally { SynchronizationContext.SetSynchronizationContext(prior); }
            if (p._translation!=null)
            {
                var dispatch=await hold.Posted.Task.WaitAsync(TimeSpan.FromSeconds(5));
                dispatch();
            }
            var replay=p._requests.Last();
            Check(!LocalTranslation.Calls.Reader.TryPeek(out _) && replay.Label=="简体中文 · 本机翻译" &&
                replay.Url!=fullB.Url && p._machineCues[replay.Url].SequenceEqual(new byte[]{42}),
                "same bytes on a new rendition reuse the finished translation with a fresh native track");
            p.Loaded(replay,10,42);
            p.StopTranslating(true);p._version++;p._loadedSubs.Clear();
            await p.StartCaptionsAsync();
            var switched=await Launch(()=>p.Loaded(b,9,99));
            Check(switched.Call.Input.SequenceEqual(new byte[]{99}),"translation requested again using new lease");
            p.Dispatcher.Delay=true;
            await switched.Call.Preview([25]);
            p.ChooseCaptionTrack(null);
            requests=p._requests.Count;
            p.Dispatcher.Next!();
            await switched.Finish();
            Check(p._subsOff && p._requests.Count==requests && p._engine.Selections.Last()==0 &&
                p._preview==null && !p._manualTranslation,"queued preview and completion cannot override off");
            await p.StartCaptionsAsync();
            Check(p._engine.Selections.Last()==0 && p._requests.Count==requests,"off survives another switch");

            p.Dispatcher.Delay=false;
            p.ChooseCaptionFile(b);
            var mixed=await Launch(p.Menu()["翻成简体中文"]);
            await mixed.Call.Preview([32]);
            var pending=p._requests.Last();
            p.ChooseCaptionFile(a);p.Loaded(a,10,17);
            p.Loaded(pending,11,32);
            await mixed.Finish();
            Check(p._chosenSub==a && p._engine.Selections.Last()==10 &&
                p.Menu().Keys.SequenceEqual(["翻成简体中文"]),"late native and worker completion restore A");
            var failing=await Launch(p.Menu()["翻成简体中文"]);
            await failing.Call.Preview([16]);
            await failing.Finish(true);
            Check(p._chosenSub==a && p._engine.Selections.Last()==10 && p._preview==null &&
                p.Menu().Keys.SequenceEqual(["翻成简体中文"]),"worker failure selects original and offers retry");
            var oldVideo=await Launch(p.Menu()["翻成简体中文"]);
            int version=p._version++;
            p.ResetCaptions();p._loadedSubs.Clear();
            p._movie=new Film {Id="new-film"};
            p._chosenSub=null;
            p.CaptionLoaded(a,7,a.Url,[123],version,p._attempt.Token);
            await oldVideo.Finish();
            Check(p._chosenSub==null && p._filmTranslation==null && p._englishTracks.Count==0 && p._loadedSubs.Count==0 &&
                !p._manualTranslation && p.Menu().Count==0,"old video cannot set captions on the next");

            var h=new PlayerPane();h.P.TranslateCaptions=false;
            h.PreparePlaylistCaptions([(1,"en","Original",true,false,true)]);
            var original=h._playlistTracks.Single().File;
            h.ChooseCaptionFile(original);h.Loaded(original,1,8);
            var current=await Launch(h.Menu()["翻成简体中文"]);
            h.StopTranslating(true);h._version++;h._loadedSubs.Clear();
            h.PreparePlaylistCaptions([(1,"es","Otro",true,false,true),(3,"en","Original",true,false,true)]);
            await h.StartCaptionsAsync();
            var replacement=h._playlistTracks.Single(t=>t.Id==3).File;
            Check(h._manualCaption==replacement && h._manualTranslation,"HLS translates matching label, not reused ID");
            var fresh=await Launch(()=>h.Loaded(replacement,2,9));
            await current.Finish();
            Check(h._translation!=null && h._chosenSub==replacement && fresh.Call.Input[0]==9,"old lease cannot end new translation");
            await fresh.Finish();
            Check(h._chosenSub?.Label=="简体中文 · 本机翻译","correct HLS translation after switch");
            Check(h.RestoreAfterTranslationError(h._chosenSub!) && h._engine.Selections.Last()==2 &&
                h.Menu().Keys.SequenceEqual(["翻成简体中文"]),"failed full subtitle add restores exact original and allows retry");
            var recovering=await Launch(h.Menu()["翻成简体中文"]);
            await recovering.Call.Preview([85]);
            Check(h.RestoreAfterTranslationError(h._chosenSub!) && h._chosenSub==replacement &&
                h._translation!=null,"failed preview retains English until the full translation is ready");
            var stop=h.Menu()["停止翻译，保留英文"];
            await recovering.Finish();
            Check(h._chosenSub?.Label=="简体中文 · 本机翻译","preview failure does not discard the complete result");
            var final=h._chosenSub!;
            stop();
            h.Loaded(final,22,80);
            Check(h._engine.Selections.Last()==2 && !h._manualTranslation && h._chosenSub==replacement,
                "stop from an open menu wins over late final add");
            h.ChooseCaptionFile(replacement);
            Check(h._chosenSub==replacement && !h._manualTranslation && h._engine.Selections.Last()==2,
                "selecting the original clears manual translation intent");
            var automatic=new PlayerPane();
            automatic.PreparePlaylistCaptions([(4,"en","English",true,false,true)]);
            await automatic.StartCaptionsAsync();
            var autoSource=automatic._requests.Single();
            var auto=await Launch(()=>automatic.Loaded(autoSource,1,71));
            await auto.Call.Preview([33]);
            automatic.ChooseCaptionTrack(new MediaTrack(5,"sub","简体","zh-Hans",false,false));
            await auto.Finish();
            Check(automatic._engine.Selections.Last()==5 && automatic._preview==null && automatic.Menu().Count==0,
                "manual embedded Chinese wins over pending automatic translation");
            Check(!LocalTranslation.Calls.Reader.TryPeek(out _),"no unintended translation job");
        }
    }
}
