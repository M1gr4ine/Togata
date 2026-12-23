namespace Togata.Translation;

public sealed partial class FilmTranslation
{
    private const int EmbeddedInputLimit=256,EmbeddedCacheLimit=4096;
    private readonly record struct EmbeddedKey(int Start,int End,string Text,bool English,string Track);
    // Null records a failed line so repeatedly observed bad output does not
    // trigger a paid request on every playback update.
    private readonly Dictionary<EmbeddedKey,string?> _embedded=new();
    private readonly Queue<EmbeddedKey> _embeddedOrder=new();

    /// <summary>
    /// Translate one bounded window of extracted text subtitles. Results use
    /// the exact source timestamps. Missing translations are omitted.
    /// </summary>
    public async Task<IReadOnlyList<TimedCaptions.Cue>> TranslateEmbeddedAsync(
        IReadOnlyList<TimedCaptions.Cue> cues,double positionSeconds,bool playing,CancellationToken token,
        bool english=true,string trackKey="")
    {
        ArgumentNullException.ThrowIfNull(cues);
        if(cues.Count>EmbeddedInputLimit)throw new ArgumentException("字幕窗口过大。",nameof(cues));
        if(trackKey==null || trackKey.Length>128 || trackKey.Any(char.IsControl))
            throw new ArgumentException("字幕轨道标识无效。",nameof(trackKey));
        token.ThrowIfCancellationRequested();
        int now=(int)Math.Clamp(double.IsFinite(positionSeconds)?positionSeconds*1000:0,0,86_400_000);
        int until=Math.Min(86_400_000,now+HorizonMs);
        // Snapshot and validate before yielding. The decoder may update its
        // sliding window while model inference is in progress.
        var window=cues.Where(c=>c!=null && c.Start>=0 && c.End>c.Start && c.End<=86_400_000 &&
                c.End>now && c.Start<=until && c.Text is {Length:>0 and <=640} &&
                !string.IsNullOrWhiteSpace(c.Text) && !c.Text.Any(ch=>char.IsControl(ch) && ch is not ('\n' or '\r' or '\t')))
            .Select(c=>new EmbeddedKey(c.Start,c.End,c.Text,english,trackKey))
            .Distinct().OrderBy(c=>c.Start).ThenBy(c=>c.End).ToArray();
        using var linked=CancellationTokenSource.CreateLinkedTokenSource(token,_windowLifetime.Token);
        await _windowGate.WaitAsync(linked.Token).ConfigureAwait(false);
        try
        {
            ObjectDisposedException.ThrowIf(_disposed,this);
            var batch=new List<EmbeddedKey>(BatchLimit);
            if(playing)
            {
                int lastEnd=now;
                foreach(var cue in window)
                {
                    if(cue.Start-lastEnd>GapMs)break;
                    lastEnd=Math.Max(lastEnd,cue.End);
                    if(_embedded.ContainsKey(cue))continue;
                    batch.Add(cue);
                    if(batch.Count==BatchLimit)break;
                }
            }
            if(batch.Count>0)
            {
                var translated=await TranslateBatchAsync(batch.Select(c=>c.Text).ToArray(),english,linked.Token).ConfigureAwait(false);
                linked.Token.ThrowIfCancellationRequested();
                if(translated.Length!=batch.Count)throw new InvalidDataException("Unexpected translation batch length.");
                for(int i=0;i<batch.Count;i++)
                {
                    string? text=translated[i];
                    bool valid=!string.IsNullOrWhiteSpace(text) && text.Length<=1280 &&
                        !text.Any(ch=>char.IsControl(ch) && ch is not ('\n' or '\r' or '\t'));
                    _embedded.Add(batch[i],valid?text:null);
                    _embeddedOrder.Enqueue(batch[i]);
                    if(_embeddedOrder.Count>EmbeddedCacheLimit)_embedded.Remove(_embeddedOrder.Dequeue());
                }
            }
            linked.Token.ThrowIfCancellationRequested();
            return Array.AsReadOnly(window.Where(c=>_embedded.TryGetValue(c,out var text) && text!=null)
                .Select(c=>new TimedCaptions.Cue(c.Start,c.End,_embedded[c]!)).ToArray());
        }
        finally {_windowGate.Release();}
    }
}
