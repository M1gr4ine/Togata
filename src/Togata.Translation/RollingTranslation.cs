using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Security.Cryptography;
using System.Text.Json;

[assembly:InternalsVisibleTo("Togata.Translation.Specs")]
namespace Togata.Translation;

// A FilmTranslation belongs to one open film. Source byte arrays are treated as
// immutable. Reuse the same array between polls to avoid hashing or parsing it.
public sealed partial class FilmTranslation : IDisposable
{
    private const int BatchLimit=8, HorizonMs=20_000, RefillMs=8_000, GapMs=6_000, SourceLimit=4;
    private sealed class WindowState(byte[] source,byte[] digest,TimedCaptions cues)
    {
        internal byte[] Source=source;
        internal readonly byte[] Digest=digest;
        internal readonly TimedCaptions Captions=cues;
        internal readonly string?[] Lines=new string?[cues.Cues.Count];
        internal readonly bool[] Attempted=new bool[cues.Cues.Count];
        internal readonly int[] Order=Enumerable.Range(0,cues.Cues.Count).OrderBy(i=>cues.Cues[i].Start).ToArray();
        internal byte[]? Rendered;
    }
    private readonly List<WindowState> _windows=[];
    private readonly SemaphoreSlim _windowGate=new(1,1);
    private readonly CancellationTokenSource _windowLifetime=new();
    private readonly object _sessionLock=new();
    private readonly Func<IReadOnlyList<string>,CancellationToken,Task<string[]>>? _localOverride;
    private TranslationProcess? _windowProcess;
    private bool _disposed;

    public FilmTranslation() { }
    internal FilmTranslation(Func<IReadOnlyList<string>,CancellationToken,Task<string[]>> translate)=>_localOverride=translate;

    /// <summary>Translates one small batch around the current playback position.
    /// A null result means the caller already has the latest rendered captions.
    /// When refresh is true, return a cached rendering even without new work.
    /// Paused playback never starts a new batch.</summary>
    public async Task<byte[]?> TranslateWindowAsync(byte[] source,double positionSeconds,bool playing,
        CancellationToken token,bool refresh=false,bool english=true)
    {
        ArgumentNullException.ThrowIfNull(source);
        token.ThrowIfCancellationRequested();
        using var linked=CancellationTokenSource.CreateLinkedTokenSource(token,_windowLifetime.Token);
        await _windowGate.WaitAsync(linked.Token).ConfigureAwait(false);
        try
        {
            ObjectDisposedException.ThrowIf(_disposed,this);
            if(source.Length is 0 or >TimedCaptions.ByteLimit)throw new InvalidDataException();
            var state=_windows.FirstOrDefault(s=>ReferenceEquals(s.Source,source));
            if(state==null)
            {
                var digest=SHA256.HashData(source);
                state=_windows.FirstOrDefault(s=>digest.AsSpan().SequenceEqual(s.Digest));
                if(state==null)
                {
                    state=new(source,digest,TimedCaptions.Parse(source));
                    _windows.Add(state);
                    if(_windows.Count>SourceLimit)_windows.RemoveAt(0);
                }
                else state.Source=source;
            }
            linked.Token.ThrowIfCancellationRequested();
            if(!playing)return refresh?state.Rendered?.ToArray():null;
            int now=(int)Math.Clamp(double.IsFinite(positionSeconds)?positionSeconds*1000:0,0,86_400_000);
            int limit=Math.Min(86_400_000,now+HorizonMs),lastEnd=now;
            var ids=new List<int>(BatchLimit);
            foreach(int i in state.Order)
            {
                var cue=state.Captions.Cues[i];
                if(cue.End<=now)continue;
                if(cue.Start>limit || cue.Start-lastEnd>GapMs)break;
                lastEnd=Math.Max(lastEnd,cue.End);
                if(state.Attempted[i])continue;
                // Group upcoming lines in a batch. Avoid reloading a long
                // subtitle track each time just one distant cue enters view.
                if(ids.Count==0 && cue.Start>now+RefillMs)break;
                ids.Add(i);
                if(ids.Count==BatchLimit)break;
            }
            if(ids.Count==0)return refresh?state.Rendered?.ToArray():null;
            var words=ids.Select(i=>state.Captions.Cues[i].Text).ToArray();
            var translated=await TranslateBatchAsync(words,english,linked.Token).ConfigureAwait(false);
            linked.Token.ThrowIfCancellationRequested();
            if(translated.Length!=ids.Count)throw new InvalidDataException("Unexpected translation batch length.");
            var candidate=state.Lines.ToArray();
            bool changed=false;
            for(int i=0;i<ids.Count;i++)
            {
                string? line=translated[i];
                var original=state.Captions.Cues[ids[i]].Text;
                candidate[ids[i]]=line is {Length:>0 and <=1280} && !string.IsNullOrWhiteSpace(line) && !line.Contains('\0') && line!=original ? line : null;
                changed|=candidate[ids[i]]!=state.Lines[ids[i]];
            }
            var rendered=changed?state.Captions.Render(candidate):null;
            linked.Token.ThrowIfCancellationRequested();
            for(int i=0;i<ids.Count;i++)
            {
                state.Lines[ids[i]]=candidate[ids[i]];
                state.Attempted[ids[i]]=true;
            }
            if(rendered!=null)state.Rendered=rendered;
            return changed || refresh ? state.Rendered?.ToArray() : null;
        }
        finally{_windowGate.Release();}
    }

    private async Task<string[]> TranslateBatchAsync(string[] words,bool english,CancellationToken token)
    {
        if(_apiCaptions)
        {
            var translated=await RequestApiAsync(words,token).ConfigureAwait(false);
            if(translated!=null)return translated;
        }
        if(!english)throw new CaptionApiException(ApiFailure??"当前语种需要启用字幕翻译 API。");
        token.ThrowIfCancellationRequested();
        if(_localOverride!=null)return await _localOverride(words,token).ConfigureAwait(false);
        TranslationProcess process;
        lock(_sessionLock)
        {
            ObjectDisposedException.ThrowIf(_disposed,this);
            process=_windowProcess??=new TranslationProcess();
        }
        try{return await process.TranslateAsync(words,token).ConfigureAwait(false);}
        catch
        {
            lock(_sessionLock)if(ReferenceEquals(_windowProcess,process))_windowProcess=null;
            process.Dispose();
            throw;
        }
    }

    public void Dispose()
    {
        lock(_sessionLock)
        {
            if(_disposed)return;
            _disposed=true;
            _windowLifetime.Cancel();
            _api?.Dispose();
            _windowProcess?.Dispose();
            _windowProcess=null;
        }
    }
}

// Only caption text crosses the pipes. A cancelled batch kills the child so a
// late response cannot be mistaken for the next batch's result.
internal sealed class TranslationProcess : IDisposable
{
    private readonly Process _process;
    private int _disposed;
    internal TranslationProcess()
    {
        if(!Worker.Supported)throw new PlatformNotSupportedException();
        _process=Process.Start(LocalTranslation.Command())??throw new IOException();
        try
        {
            _process.ErrorDataReceived+=(_,_)=>{};
            _process.BeginErrorReadLine();
        }
        catch{Dispose();throw;}
        try{_process.PriorityClass=ProcessPriorityClass.BelowNormal;}
        catch(Exception ex) when(ex is InvalidOperationException or System.ComponentModel.Win32Exception){}
    }
    internal async Task<string[]> TranslateAsync(string[] words,CancellationToken token)
    {
        using var limit=CancellationTokenSource.CreateLinkedTokenSource(token);
        limit.CancelAfter(TimeSpan.FromSeconds(30));
        var json=JsonSerializer.Serialize(words);
        await _process.StandardInput.WriteLineAsync(json.AsMemory(),limit.Token).ConfigureAwait(false);
        string reply=await _process.StandardOutput.ReadLineAsync(limit.Token).ConfigureAwait(false)??throw new EndOfStreamException();
        if(reply.Length>32_000)throw new InvalidDataException();
        return JsonSerializer.Deserialize<string[]>(reply)??throw new InvalidDataException();
    }
    public void Dispose()
    {
        if(Interlocked.Exchange(ref _disposed,1)!=0)return;
        try{if(!_process.HasExited)_process.Kill();}
        catch(Exception ex) when(ex is InvalidOperationException or System.ComponentModel.Win32Exception){}
        _process.Dispose();
    }
}
