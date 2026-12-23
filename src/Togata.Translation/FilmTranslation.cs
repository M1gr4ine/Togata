using System.Security.Cryptography;

namespace Togata.Translation;

// Scoped to one open film. Decoder track IDs change on every load, but the
// English text and its cue times can be identical across renditions.
public sealed partial class FilmTranslation
{
    private sealed record Completed(byte[] Digest, byte[] Cues);
    private volatile Completed? _last;

    public async Task<byte[]> TranslateAsync(byte[] source, double position, CancellationToken token,
        Func<byte[],Task>? preview = null)
    {
        token.ThrowIfCancellationRequested();
        if (source.Length is 0 or > TimedCaptions.ByteLimit) throw new InvalidDataException();
        var digest = SHA256.HashData(source);
        if (_last is { } previous && digest.AsSpan().SequenceEqual(previous.Digest))
        {
            token.ThrowIfCancellationRequested();
            return previous.Cues.ToArray();
        }

        var complete = await LocalTranslation.TranslateAsync(source, position, token, preview).ConfigureAwait(false);
        token.ThrowIfCancellationRequested();
        // Never reuse partial previews or retain the source file/path on disk.
        if (complete.Length <= TimedCaptions.ByteLimit)
            _last = new(digest, complete.ToArray());
        return complete;
    }
}
