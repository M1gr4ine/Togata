using System.Buffers.Binary;
using System.Net;
using System.Net.Http.Headers;

namespace Togata.Core;

/// A bounded ISO BMFF probe. Use the first video's sample description for
/// coded dimensions. Track transforms and poster artwork can be misleading.
public static class Mp4Probe
{
    public static (int Width, int Height)? Dimensions(ReadOnlySpan<byte> head) =>
        new Reader(head, [], long.MaxValue).VideoSize();

    // The caller already checked the file header using the application's guarded
    // client. Fetch only missing box headers/fields, never the entire moov or mdat.
    public static async Task<(int Width, int Height)?> DimensionsAsync(HttpClient client, Uri url,
        ReadOnlyMemory<byte> head, long? length, CancellationToken token, EntityTagHeaderValue? entityTag = null)
    {
        token.ThrowIfCancellationRequested();
        if (length < head.Length) return null;
        var chunks = new List<Chunk>();
        var tag = entityTag is { IsWeak: false } && entityTag.Tag != "*" ? entityTag : null;
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        try
        {
            for (int count = 0; ; count++)
            {
                token.ThrowIfCancellationRequested();
                var reader = new Reader(head.Span, chunks, length ?? long.MaxValue);
                var result = reader.VideoSize();
                if (result != null || reader.Missing is not long start || length is not long size ||
                    count >= 3 || !url.IsAbsoluteUri || url.Scheme != Uri.UriSchemeHttps ||
                    !Links.IsPublicWeb(url.OriginalString)) return result;

                if (count == 0) timeout.CancelAfter(TimeSpan.FromSeconds(2));
                int bytes = (int)Math.Min(16 * 1024, size - start);
                long end = start + bytes - 1;
                using var request = new HttpRequestMessage(HttpMethod.Get, url);
                request.Headers.Range = new(start, end);
                request.Headers.AcceptEncoding.ParseAdd("identity");
                if (tag != null) request.Headers.IfRange = new(tag);
                using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead,
                    timeout.Token).ConfigureAwait(false);
                var headers = response.Content.Headers;
                var range = headers.ContentRange;
                if (response.StatusCode != HttpStatusCode.PartialContent || range?.Unit != "bytes" ||
                    range.From != start || range.To != end || range.Length != size ||
                    headers.ContentLength is long n && n != bytes || headers.ContentEncoding.Count != 0 ||
                    tag != null && !tag.Equals(response.Headers.ETag)) return null;
                if (response.Headers.ETag is { IsWeak: false } received && received.Tag != "*") tag = received;
                await using var stream = await response.Content.ReadAsStreamAsync(timeout.Token).ConfigureAwait(false);
                var data = new byte[bytes];
                await stream.ReadExactlyAsync(data, timeout.Token).ConfigureAwait(false);
                if (await stream.ReadAsync(new byte[1], timeout.Token).ConfigureAwait(false) != 0) return null;
                chunks.Add(new(start, data));
            }
        }
        catch (Exception e) when (e is OperationCanceledException or HttpRequestException or IOException or InvalidDataException)
        {
            token.ThrowIfCancellationRequested();
            return null;
        }
    }

    private readonly record struct Chunk(long Start, byte[] Data);
    private readonly record struct Box(long Body, long End, uint Type);

    // Restart from the root after a sparse read. A box size can skip gigabytes
    // without allocating a corresponding buffer. Every child stays inside its parent.
    private ref struct Reader(ReadOnlySpan<byte> prefix, List<Chunk> chunks, long length)
    {
        private readonly ReadOnlySpan<byte> head = prefix;
        private int _boxes;
        public long? Missing { get; private set; }

        private ReadOnlySpan<byte> Read(long offset, int bytes)
        {
            if (offset <= head.Length - bytes) return head.Slice((int)offset, bytes);
            foreach (var chunk in chunks)
            {
                long relative = offset - chunk.Start;
                if (relative >= 0 && relative <= chunk.Data.Length - bytes)
                    return chunk.Data.AsSpan((int)relative, bytes);
            }
            Missing ??= offset;
            return [];
        }

        private static uint Uint(ReadOnlySpan<byte> data) => BinaryPrimitives.ReadUInt32BigEndian(data);

        private bool Next(ref long at, long limit, out Box box)
        {
            box = default;
            long available = limit - at;
            if (Missing != null || available < 8 || ++_boxes > 512) return false;
            var header = Read(at, 8);
            if (header.IsEmpty) return false;
            long size = Uint(header), bytes = 8;
            if (size == 1)
            {
                if (available < 16) return false;
                var large = Read(at + 8, 8);
                if (large.IsEmpty) return false;
                size = BinaryPrimitives.ReadInt64BigEndian(large);
                bytes = 16;
            }
            else if (size == 0) size = available;
            if (size < bytes || size > available) return false;
            box = new Box(at + bytes, at + size, Uint(header[4..]));
            at += size;
            return true;
        }

        private bool Find(Box parent, ReadOnlySpan<byte> type, out Box found)
        {
            long at = parent.Body;
            while (Next(ref at, parent.End, out found))
                if (found.Type == Uint(type)) return true;
            return false;
        }

        public (int Width, int Height)? VideoSize()
        {
            long at = 0;
            if (head.Length < 16 || !Next(ref at, length, out var file) || file.Type != Uint("ftyp"u8) ||
                file.End - file.Body < 8 || !Find(new(at, length, 0), "moov"u8, out var movie)) return null;
            at = movie.Body;
            while (Next(ref at, movie.End, out var track))
            {
                if (track.Type != Uint("trak"u8) || !Find(track, "mdia"u8, out var media) ||
                    !Find(media, "hdlr"u8, out var handler) || handler.End - handler.Body < 12 ||
                    !Read(handler.Body + 8, 4).SequenceEqual("vide"u8)) continue;
                if (!Find(media, "minf"u8, out var info) || !Find(info, "stbl"u8, out var table) ||
                    !Find(table, "stsd"u8, out var descriptions) || descriptions.End - descriptions.Body < 8)
                    return null;
                var fields = Read(descriptions.Body, 8);
                if (fields.IsEmpty || Uint(fields) != 0 || Uint(fields[4..]) == 0) return null;
                long entry = descriptions.Body + 8;
                if (!Next(ref entry, descriptions.End, out var sample) || sample.End - sample.Body < 78 ||
                    !Visual(sample.Type)) return null;
                var size = Read(sample.Body + 24, 4);
                if (size.IsEmpty) return null;
                int width = BinaryPrimitives.ReadUInt16BigEndian(size);
                int height = BinaryPrimitives.ReadUInt16BigEndian(size[2..]);
                return width is >= 16 and <= 16384 && height is >= 16 and <= 16384 ? (width, height) : null;
            }
            return null;
        }

        private static bool Visual(uint type) =>
            type == Uint("avc1"u8) || type == Uint("avc3"u8) || type == Uint("hvc1"u8) ||
            type == Uint("hev1"u8) || type == Uint("av01"u8) || type == Uint("vp09"u8) ||
            type == Uint("vp08"u8) || type == Uint("mp4v"u8);
    }
}
