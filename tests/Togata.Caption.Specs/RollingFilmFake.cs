using System.Threading.Channels;

namespace Togata.Translation;

// Controlled worker. Tests decide when each request completes, even when the
// caller has already cancelled it, to exercise late-result handling.
public sealed class FilmTranslation : IDisposable
{
    public sealed record Call(FilmTranslation Session,byte[] Input,double Position,bool Playing,CancellationToken Token,bool Refresh,bool English)
    {
        public readonly TaskCompletionSource<byte[]?> Reply=new(TaskCreationOptions.RunContinuationsAsynchronously);
    }
    public static readonly Channel<Call> Calls=Channel.CreateUnbounded<Call>();
    public sealed record EmbeddedCall(FilmTranslation Session,TimedCaptions.Cue[] Cues,double Position,
        CancellationToken Token,bool English,string TrackKey)
    {
        public readonly TaskCompletionSource<IReadOnlyList<TimedCaptions.Cue>> Reply=new(TaskCreationOptions.RunContinuationsAsynchronously);
    }
    public static readonly Channel<EmbeddedCall> EmbeddedCalls=Channel.CreateUnbounded<EmbeddedCall>();
    public Task<IReadOnlyList<TimedCaptions.Cue>> TranslateEmbeddedAsync(IReadOnlyList<TimedCaptions.Cue> cues,
        double position,bool playing,CancellationToken token,bool english,string trackKey)
    {
        var call=new EmbeddedCall(this,cues.ToArray(),position,token,english,trackKey);
        EmbeddedCalls.Writer.TryWrite(call);
        // Model an uncooperative service that can reply after cancellation.
        return call.Reply.Task;
    }
    public bool Disposed { get; private set; }
    public string? ApiFailure { get; set; }
    public bool HasApi { get; }
    public bool ApiCaptions { get; }
    public bool ApiSpeech { get; }
    public CancellationToken Revoked { get; }
    public FilmTranslation() { }
    public FilmTranslation(CaptionApi api,bool captions,bool speech,CancellationToken revoked)
    {
        ArgumentNullException.ThrowIfNull(api);
        HasApi=true;
        ApiCaptions=captions;
        ApiSpeech=speech;
        Revoked=revoked;
    }
    public Task<byte[]?> TranslateWindowAsync(byte[] input,double position,bool playing,CancellationToken token,bool refresh=false,bool english=true)
    {
        var call=new Call(this,input,position,playing,token,refresh,english);
        Calls.Writer.TryWrite(call);
        return call.Reply.Task.WaitAsync(token);
    }
    public void Dispose()=>Disposed=true;
}

public sealed class CaptionApi(string endpoint,string model,string apiKey) : IDisposable
{
    public string Endpoint { get; }=endpoint;
    public string Model { get; }=model;
    public string ApiKey { get; }=apiKey;
    public void Dispose() { }
}

public sealed class CaptionApiException(string message) : Exception(message);
