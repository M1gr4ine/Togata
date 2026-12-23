global using Togata.Core;
using Togata.Playback;

namespace Togata.App;

// The real PlayerCaptions partial runs here without WPF or a native player.
static class App { public static void Log(string value) => Console.WriteLine(value); }

public partial class PlayerPane
{
    private sealed class Engine
    {
        public PlayerState State=new();
        public readonly List<int> Selections=[];
        public void SelectSubtitle(int id) => Selections.Add(id);
        public int EmbeddedTrack;
        public EmbeddedCaption[] Lines=[];
        public readonly List<(int Id,IReadOnlyList<EmbeddedCaption> Lines)> Overlays=[];
        public void SetEmbeddedTranslation(int id)=>EmbeddedTrack=id;
        public Task<EmbeddedCaption[]> ReadEmbeddedAsync(int id,CancellationToken token)=>
            Task.FromResult(id==EmbeddedTrack?Lines:[]);
        public void ShowEmbeddedTranslations(int id,IReadOnlyList<EmbeddedCaption> lines)=>Overlays.Add((id,lines));
        public readonly List<(int Original,byte[] Data,CancellationToken Token)> Translations=[];
        public TaskCompletionSource<bool>? DelayedTranslation;
        public int Clears;
        public Task<bool> ReplaceTranslationAsync(int original,ReadOnlyMemory<byte> data,CancellationToken token)
        {
            Translations.Add((original,data.ToArray(),token));
            return DelayedTranslation?.Task??Task.FromResult(true);
        }
        public void ClearTranslation()=>Clears++;
    }

    private sealed class Desk { public List<Film> Films=Catalog.Load("content"); }
    private readonly Desk _desk=new();
    private readonly Profile P=new();
    private readonly Engine _engine=new();
    private int _version;
    private readonly CancellationTokenSource _attempt=new();
    private readonly Dictionary<string,int> _loadedSubs=new();
    private bool _subsOff;
    private bool _pauseRequested;
    private double _captionOffset;
    private sealed class ScrubState { public bool HoldsPosition; }
    private readonly ScrubState _scrub=new();
    private readonly bool _playing=true, Busy=true;
    private string? _addingSub;
    private Subtitle? _chosenSub;
    private MovieSource _source=new(){ Url="https://example.invalid/film.mp4" };
    private Film _movie=new(){ Origin=Origin.Personal };
    private readonly List<Subtitle> _requests=[];
    private void UseSubtitle(Subtitle sub) => _requests.Add(sub);

    private static int _checks;
    private static void Check(bool ok,string name)
    {
        if (!ok) throw new InvalidOperationException(name);
        _checks++;
    }

    public static async Task Main()
    {
        ApiLanguageChecks.Run();
        int simplified=CaptionChoice.Rank("zh-CN","");
        int chinese=CaptionChoice.Rank("chi","中文字幕");
        int traditional=CaptionChoice.Rank("zh-TW","");
        int cc=CaptionChoice.Rank("eng","English CC");
        Check(simplified>chinese && chinese>traditional && traditional>cc && cc>0,"language order");
        foreach (string tag in new[]{"CHS","zhs","zh_Hans","zho-Hans","cmn-Hans-CN","ZH-cn","zh-SG","zh-Hans-TW"})
            Check(CaptionChoice.Rank(tag,"")==simplified,tag);
        foreach (string title in new[]{"简体中文","中简","简英双语 ASS","Chinese (Simplified)","中文字幕 CHS"})
            Check(CaptionChoice.Rank("zh",title)==simplified,title);
        foreach (string tag in new[]{"cht","zh_Hant","zh-HK","zh-hant-cn","yue","zh-MO"})
            Check(CaptionChoice.Rank(tag,"")==traditional,tag);
        foreach (string title in new[]{"繁體中文","繁中","繁英雙語","Chinese (Traditional)"})
            Check(CaptionChoice.Rank("zho",title)==traditional,title);
        foreach (string title in new[]{"SDH","Closed Captions","English [CC]","听障","closed-captions","eia_608","Hearing Impaired"})
            Check(CaptionChoice.Rank("und",title)==cc,title);
        foreach (string title in new[]{"Russian","Children","Account","Français","","English","Spanish (Latin America)","English (Simplified)","Traditional Spanish"})
            Check(CaptionChoice.Rank("und",title)==0,title);
        Check(CaptionChoice.Rank("zh","简中 Forced")<traditional,"prefer full dialogue");
        Check(CaptionChoice.Rank("zh-Hans","SDH")>simplified,"prefer CC when same language");

        string dir=Path.Combine(AppContext.BaseDirectory,"caption-spec-files");
        Directory.CreateDirectory(Path.Combine(dir,"subs"));
        string stem=Path.Combine(dir,"[2025] 开场.CC");
        string video=stem+".mkv";
        string[] accepted=[".zh-CN.SRT",".chs.ass",".Zh_Hans.VTT",".cht.SSA",".zh.vtt",".cc.srt",".en.sdh.srt",".srt"];
        string[] rejected=[".mkv","1.zh.srt",".episode2.cht.ass",".zh.vtt.exe",".zh.notes.srt",".txt",".exe.srt",
            ".release.cc.srt","..srt",".en.srt.tmp",".mp4.zh.srt"];
        foreach (var suffix in accepted.Concat(rejected)) File.WriteAllText(stem+suffix,"fixture");
        File.WriteAllText(Path.Combine(dir,"subs",Path.GetFileName(stem)+".chs.srt"),"nested");
        var found=CaptionChoice.FindSidecars(video,default);
        Check(found.Select(s=>s.Url).ToHashSet().SetEquals(accepted.Select(s=>stem+s)),"exact sidecars and no recursion");
        Check(found.Any(s=>s.Label.StartsWith("同名字幕")),"unlabelled same name");
        foreach (string url in new[]{@"\\host\share\movie.mkv","//host/share/movie.mkv",@"\\?\C:\movie.mkv",
            "https://example.invalid/movie.mkv","file:///C:/movie.mkv","movie.mkv","C:movie.mkv",@"C:\file:stream.mkv"})
            Check(CaptionChoice.FindSidecars(url,default).Count==0,"reject before filesystem "+url);
        try { CaptionChoice.FindSidecars(video,new CancellationToken(true)); Check(false,"not cancelled"); }
        catch(OperationCanceledException) { Check(true,"cancelled"); }

        MediaTrack english=new(1,"sub","English (CC)","eng",true,false);
        MediaTrack zh=new(2,"sub","简体","chi",false,false);
        MediaTrack tw=new(3,"sub","繁體","zho",false,false);
        MediaTrack audio=new(4,"audio","简体 CC","chi",false,false);
        var remote=new PlayerPane();
        remote._engine.State=new() { Tracks=[audio,english,tw,zh] };
        await remote.StartCaptionsAsync();
        Check(remote._engine.Selections.SequenceEqual([2]),"Chinese wins; audio was ignored");
        remote.ChooseCaptionTrack(english);
        remote._source=new() {Url="https://example.invalid/other.mkv"};
        remote._engine.State=new() { Tracks=[zh with { Id=1 },english with { Id=7 }] };
        await remote.StartCaptionsAsync();
        Check(remote._engine.Selections.SequenceEqual([2,1,7]),"manual follows label, not recycled ID");
        remote._engine.State=new() { Tracks=[zh with { Id=1 }] };
        await remote.StartCaptionsAsync();
        Check(remote._engine.Selections.Last()==0,"manual track absent");
        remote.ChooseCaptionTrack(null);
        await remote.StartCaptionsAsync();
        Check(remote._engine.Selections.Last()==0 && remote._subsOff,"manual off persists");
        remote.ResetCaptions();
        remote._subsOff=false;
        remote._engine.State=new() { Tracks=[audio,english with { IsSelected=false }] };
        remote._movie=new() { Subtitles=[new("简体中文","https://example.invalid/test.vtt")] };
        await remote.StartCaptionsAsync();
        Check(remote._engine.Selections.Last()==1 && remote._requests.Count==0,"CC fallback; no remote fetch");
        var bundled=new Subtitle("简体中文",stem+".zh-CN.SRT");
        remote._movie=new() { Subtitles=[bundled] };
        await remote.StartCaptionsAsync();
        Check(remote._requests.Single()==bundled,"bundled subtitle priority");

        var local=new PlayerPane { _source=new(){ Url=video } };
        local._engine.State=new() { Tracks=[tw] };
        await local.StartCaptionsAsync();
        Check(local._requests.Count==1 && CaptionChoice.Rank("",local._requests[0].Label)==simplified,"local before traditional");
        Check(local.AvailableCaptions().Count()==accepted.Length,"menu shows sidecars once");
        local.ChooseCaptionFile(new("user",bundled.Url));
        await local.StartCaptionsAsync();
        Check(local._requests.Last().Url==bundled.Url && local.AvailableCaptions().Count()==accepted.Length,"manual persists without duplicate");
        local.ChooseCaptionTrack(null);
        int before=local._requests.Count;
        await local.StartCaptionsAsync();
        Check(local._requests.Count==before && local.AvailableCaptions().Any(),"off still lists files");
        local.ResetCaptions();
        Check(!local.AvailableCaptions().Any(),"reset sidecar list");

        // Simulate UI input between discovery and its continuation.
        await Race(video,p=>p.ChooseCaptionTrack(tw),p=>p._engine.Selections.SequenceEqual([3]) && p._requests.Count==0,"manual");
        await Race(video,p=>p.ChooseCaptionTrack(null),p=>p._engine.Selections.SequenceEqual([0]) && p._requests.Count==0,"off");
        await Race(video,p=>p.ChooseCaptionFile(bundled),p=>p._requests.SequenceEqual([bundled]),"file");
        await Race(video,p=>p._version++,p=>!p.AvailableCaptions().Any() && p._requests.Count==0,"route changed");
        await Race(video,p=>p._attempt.Cancel(),p=>!p.AvailableCaptions().Any() && p._requests.Count==0,"cancelled");
        var pending=new PlayerPane { _addingSub=bundled.Url };
        pending.ChooseCaptionTrack(null);
        pending._subsOff=false;
        var again=pending.LoadCaptionAsync(bundled);
        pending._loadedSubs[bundled.Url]=8;
        pending._addingSub=null;
        await again;
        Check(pending._requests.Count==0 && pending._engine.Selections.Last()==8,"off to on resolves pending file");
        pending._requests.Clear();
        pending._loadedSubs.Clear();
        pending._addingSub=bundled.Url;
        var failed=pending.LoadCaptionAsync(bundled);
        pending._addingSub=null;
        await failed;
        Check(pending._requests.Count==0,"no retry loop on failure");
        pending._addingSub=bundled.Url;
        var second=new Subtitle("other",stem+".chs.ass");
        var third=new Subtitle("third",stem+".cht.SSA");
        var b=pending.LoadCaptionAsync(second);
        var c=pending.LoadCaptionAsync(third);
        pending._addingSub=null;
        await Task.WhenAll(b,c);
        Check(pending._requests.SequenceEqual([third]),"latest request wins");
        pending._addingSub=bundled.Url;
        var stopped=pending.LoadCaptionAsync(second);
        pending.ChooseCaptionTrack(null);
        pending._addingSub=null;
        await stopped;
        Check(pending._requests.SequenceEqual([third]),"off supersedes queued file");
        var stream=new PlayerPane();
        stream._engine.State=new() {Tracks=[english with {IsSelected=false},tw]};
        stream.PreparePlaylistCaptions([(0,"en","English",true,false,true),(1,"zh-Hans","普通话",false,false,false)]);
        await stream.StartCaptionsAsync();
        var s1=stream._playlistTracks.Single(x=>x.Id==1).File;
        Check(stream._requests.Single()==s1,"automatic simplified HLS group");
        Check(stream._engine.Selections.SequenceEqual([3]),"embedded Chinese stays visible while playlist loads");
        Check(stream.AvailableCaptions().Count()==2 && !Links.IsPublicWeb(s1.Url),"playlist entries have no public URI");
        stream._badCaptions.Add(1);
        await stream.StartCaptionsAsync();
        Check(stream._requests.Count==1 && stream._engine.Selections.Last()==3,"optional playlist error keeps embedded captions");
        stream.ChooseCaptionFile(s1);
        stream._requests.Clear();
        stream._version++;
        stream.PreparePlaylistCaptions([(1,"en","English",true,false,true),(3,"zh-Hans","普通话",false,false,false)]);
        await stream.StartCaptionsAsync();
        Check(stream._requests.Single().Url==HlsTrackPrefix+stream._version+"/3","manual HLS group keeps exact label when changing lines");
        stream.PreparePlaylistCaptions([(3,"es","Spanish",false,false,true)]);
        await stream.StartCaptionsAsync();
        Check(stream._requests.Count==1 && stream._engine.Selections.Last()==0,"manual HLS group never aliases a reused ID");
        stream.ChooseCaptionTrack(null);
        stream.PreparePlaylistCaptions([(0,"zh-Hans","普通话",false,false,true)]);
        await stream.StartCaptionsAsync();
        Check(stream._requests.Count==1 && stream._engine.Selections.Last()==0,"manual off stays off across HLS lines");
        var lease=new CancellationTokenSource();
        stream._addingSub="in flight";
        stream._captionReading=lease;
        stream.ChooseCaptionTrack(null);
        Check(lease.IsCancellationRequested && stream._addingSub==null,"closing cancels pending subtitle download");
        var other=new PlayerPane();
        other.PreparePlaylistCaptions([(0,"en","Songs",false,false,true),(1,"fr","Audio",false,false,false)]);
        await other.StartCaptionsAsync();
        Check(other._requests.Count==0,"no automatic network download of an unlabelled foreign track");
        other.PreparePlaylistCaptions([(2,"en","English",true,false,false)]);
        await other.StartCaptionsAsync();
        Check(other._requests.Count==1 && other._requests.Single().Label.Contains("CC"),"playlist CC fallback");
        var catalog=new PlayerPane();
        var trusted=catalog._desk.Films.SelectMany(f=>f.Subtitles.Select(sub=>(f,sub)))
            .Where(z=>Links.IsPublicWeb(z.sub.Url)).ToArray();
        Check(trusted.Length>=20,"trusted subtitle fixtures");
        foreach(var (film,sub) in trusted)
        {
            Check(CaptionChoice.Trusted(film,sub,catalog._desk.Films),"shipped "+film.Id);
            Check(!CaptionChoice.Trusted(film with {Origin=Origin.Personal},sub,catalog._desk.Films),"personal copy");
            Check(!CaptionChoice.Trusted(film,sub with {Url=sub.Url+"?changed"},catalog._desk.Films),"foreign URL");
        }
        var movie=trusted.First(x=>x.f.Subtitles.Length==1 && x.sub.Language=="en").f;
        catalog._movie=movie;
        catalog._source=movie.Sources[0];
        await catalog.StartCaptionsAsync();
        Check(catalog._requests.Last().Language=="en","English trusted caption fallback");
        catalog._engine.State=new(){Tracks=[zh]};
        await catalog.StartCaptionsAsync();
        Check(catalog._requests.Count==1 && catalog._engine.Selections.Last()==2,"Chinese before automatic translation");
        var bilingual=trusted.First(x=>x.sub.Language=="zh").f;
        catalog._movie=bilingual;
        catalog._source=bilingual.Sources[0];
        catalog._engine.State=new();
        await catalog.StartCaptionsAsync();
        Check(catalog._requests.Last().Language=="zh","prefer published Chinese to machine translation");
        await TranslationChecks();
        await ApiPlayerChecks();
        await EmbeddedPlayerChecks();
        Console.WriteLine($"PASS {_checks} caption checks");
    }

    private sealed class Hold : SynchronizationContext
    {
        public readonly TaskCompletionSource<Action> Posted=new(TaskCreationOptions.RunContinuationsAsynchronously);
        public override void Post(SendOrPostCallback d,object? state) => Posted.TrySetResult(()=>d(state));
    }

    private static async Task Race(string video,Action<PlayerPane> input,Func<PlayerPane,bool> verify,string label)
    {
        for (int i=0;i<10;i++)
        {
            var p=new PlayerPane { _source=new(){ Url=video },_addingSub=null };
            var hold=new Hold();
            var prior=SynchronizationContext.Current;
            Task task;
            SynchronizationContext.SetSynchronizationContext(hold);
            try { task=p.StartCaptionsAsync(); }
            finally { SynchronizationContext.SetSynchronizationContext(prior); }
            if (task.IsCompleted) continue;
            var done=await hold.Posted.Task.WaitAsync(TimeSpan.FromSeconds(5));
            input(p);
            done();
            await task;
            Check(verify(p),"late discovery after "+label);
            return;
        }
        throw new InvalidOperationException("Could not suspend discovery");
    }
}
