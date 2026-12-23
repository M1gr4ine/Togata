namespace Togata.Translation;

public sealed partial class FilmTranslation
{
    private readonly CaptionApi? _api;
    private readonly bool _apiCaptions,_apiSpeech;
    private readonly CancellationToken _revoked;
    private readonly SemaphoreSlim _apiGate=new(1,1);
    private readonly Dictionary<string,string> _spoken=new(StringComparer.Ordinal);
    private volatile string? _apiFailure;
    public string? ApiFailure=>_apiFailure;

    // The film owns the client. A replaced or removed configuration revokes
    // the old credentials even if a background task still holds this session.
    public FilmTranslation(CaptionApi api,bool captions,bool speech,CancellationToken revoked)
    {
        _api=api;
        _apiCaptions=captions;
        _apiSpeech=speech;
        _revoked=revoked;
    }

    // Keep the local timed cue if the network is unavailable or too slow.
    public Task<string[]?> TranslateSpeechAsync(IReadOnlyList<string> lines,CancellationToken token)=>
        _apiSpeech?RequestApiAsync(lines,token,speech:true):Task.FromResult<string[]?>(null);

    private async Task<string[]?> RequestApiAsync(IReadOnlyList<string> lines,CancellationToken token,bool speech=false)
    {
        if(_api==null || _apiFailure!=null || _revoked.IsCancellationRequested)return null;
        using var limit=CancellationTokenSource.CreateLinkedTokenSource(token,_windowLifetime.Token,_revoked);
        try
        {
            await _apiGate.WaitAsync(limit.Token).ConfigureAwait(false);
            try
            {
                if(_apiFailure!=null)return null;
                limit.Token.ThrowIfCancellationRequested();
                // Subtitle files already deduplicate by cue index. Speech has
                // no file index, so remember identical transcriptions on replay.
                if(!speech)return await _api.TranslateAsync(lines,limit.Token).ConfigureAwait(false);
                var missing=lines.Where(s=>!_spoken.ContainsKey(s)).Distinct(StringComparer.Ordinal).ToArray();
                if(missing.Length!=0)
                {
                    var result=await _api.TranslateAsync(missing,limit.Token).ConfigureAwait(false);
                    limit.Token.ThrowIfCancellationRequested();
                    for(int i=0;i<missing.Length;i++)_spoken[missing[i]]=result[i];
                }
                var answers=lines.Select(s=>_spoken[s]).ToArray();
                if(_spoken.Count>2048)_spoken.Clear();
                return answers;
            }
            catch(CaptionApiException e)
            {
                // One failed request disables automatic calls for this film.
                // A new film or explicitly saved settings create a new session.
                _apiFailure=e.Message;
                return null;
            }
            finally{_apiGate.Release();}
        }
        catch(OperationCanceledException) when(_revoked.IsCancellationRequested && !token.IsCancellationRequested)
        {
            return null;
        }
    }
}
