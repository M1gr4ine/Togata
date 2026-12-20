using System.Net;
using System.Net.Http.Headers;
using System.Text;

namespace Togata.Streaming;

internal sealed record Sample(byte[] Data, EntityTagHeaderValue? StrongTag, long Size)
{
    private readonly ((int Width, int Height)? Size,string Codec) _video = Inspect(Data);
    private static ((int,int)?,string) Inspect(byte[] data) => (Transport.Dimensions(data,out var codec),codec);
    internal (int Width, int Height)? Dimensions => _video.Size;
    internal string Codec => _video.Codec;
    internal bool HighResolution => IsHighResolution(Dimensions);
    internal static bool IsHighResolution((int Width, int Height)? size) =>
        size is { Height: >= 1440 } or { Width: >= 3840 };
}

/// The injected handler enforces public DNS destinations at connection time, disables
/// automatic redirects, and has no cookies or credentials. URI checks are additional.
internal sealed class Origin(HttpClient http)
{
    internal const int MaxPart = 12 * 1024 * 1024;
    private const int MaxHighPart = 32 * 1024 * 1024;
    private const int ProbeSize = 64 * 1024;

    internal static Uri Resolve(string value, Uri? basis = null)
    {
        if (string.IsNullOrEmpty(value) || value.Length > 4096 || value.Any(char.IsControl)
            || value.Contains('\\') || value.Contains('#') || value.Contains("{$")
            || !Uri.TryCreate(basis, value, out var uri) || uri.Scheme != Uri.UriSchemeHttps
            || !uri.IsDefaultPort || uri.UserInfo.Length != 0 || uri.IsLoopback || uri.AbsoluteUri.Length > 4096
            || Uri.UnescapeDataString(uri.AbsoluteUri).Any(char.IsControl))
            throw new InvalidDataException("播放源仅支持公开 HTTPS 链接。");
        // No literal IPs. Avoid odd numeric IPv4 formats, local suffixes and LAN hostnames.
        string host = uri.IdnHost.TrimEnd('.');
        if (uri.HostNameType != UriHostNameType.Dns || !host.Contains('.')
            || host.Split('.').Any(x => x.Length == 0)
            || host.Split('.')[^1] is "local" or "localhost" or "internal" or "lan" or "home" or "arpa"
            || IPAddress.TryParse(host, out _))
            throw new InvalidDataException("播放源必须使用公网域名。");
        return uri;
    }

    private async Task<HttpResponseMessage> GetAsync(Uri uri, CancellationToken token,
        RangeHeaderValue? range = null, EntityTagHeaderValue? tag = null, bool segment = false)
    {
        for (int hops = 0; ; hops++)
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, uri);
            req.Headers.AcceptEncoding.ParseAdd("identity");
            req.Headers.Range = range;
            if (tag != null) req.Headers.IfRange = new RangeConditionHeaderValue(tag);
            var response = await http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, token)
                .ConfigureAwait(false);
            try
            {
                if ((int)response.StatusCode is 301 or 302 or 303 or 307 or 308)
                {
                    if (hops >= 3 || response.Headers.Location is not { } next)
                        throw new InvalidDataException("播放源重定向过多或缺少目的地址。");
                    uri = Resolve(next.OriginalString, uri);
                    response.Dispose();
                    continue;
                }
                response.EnsureSuccessStatusCode();
                response.RequestMessage ??= req;
                if (response.StatusCode != HttpStatusCode.OK &&
                    !(response.StatusCode == HttpStatusCode.PartialContent && (range != null || segment)))
                    throw new InvalidDataException("播放源返回了意外的 HTTP 状态。");
                if (response.Content.Headers.ContentType?.MediaType?.ToLowerInvariant() is
                    "text/html" or "application/xhtml+xml" or "application/json")
                    throw new InvalidDataException("播放源返回登录页面或错误信息。");
                return response;
            }
            catch
            {
                response.Dispose();
                throw;
            }
        }
    }

    internal async Task<(Uri Url, string Text)> ManifestAsync(Uri url, CancellationToken token)
    {
        using var response = await GetAsync(url, token).ConfigureAwait(false);
        var bytes = await ReadAsync(response.Content, 1024 * 1024, false, token).ConfigureAwait(false);
        return (response.RequestMessage?.RequestUri ?? url, new UTF8Encoding(false, true).GetString(bytes).TrimStart('\uFEFF'));
    }

    internal async Task<(Uri Url, string Text, int Bytes)> CaptionAsync(Uri url, int cap, CancellationToken token)
    {
        if (cap <= 0) throw new InvalidDataException("字幕超出大小限制。");
        using var response = await GetAsync(url, token).ConfigureAwait(false);
        if (response.Content.Headers.ContentRange != null)
            throw new InvalidDataException("不支持不完整的字幕。");
        var data = await ReadAsync(response.Content, cap, false, token).ConfigureAwait(false);
        return (response.RequestMessage?.RequestUri ?? url,
            new UTF8Encoding(false, true).GetString(data).TrimStart('\uFEFF'), data.Length);
    }

    internal async Task<Sample> ProbeAsync(Uri url, CancellationToken token)
    {
        using var response = await GetAsync(url, token, new RangeHeaderValue(0, ProbeSize - 1)).ConfigureAwait(false);
        long size = response.Content.Headers.ContentLength ?? -1;
        bool partial = response.StatusCode == HttpStatusCode.PartialContent;
        var r = response.Content.Headers.ContentRange;
        if (partial)
        {
            if (r?.From != 0 || r.To is null or >= ProbeSize || r.Unit != "bytes")
                throw new InvalidDataException("首分片范围异常。");
            size = r.Length ?? -1;
        }
        if (size > MaxHighPart) throw new InvalidDataException("首分片过大。");
        var data = await ReadAsync(response.Content, ProbeSize, true, token).ConfigureAwait(false);
        if (partial && data.Length != r!.To + 1 || size >= 0 && data.Length != Math.Min(size, ProbeSize))
            throw new InvalidDataException("首分片截断。");
        Transport.Verify(data, whole: size == data.Length, requireVideo: true);
        var tag = response.Headers.ETag;
        var sample = new Sample(data, partial && tag is { IsWeak: false } && tag.Tag != "*" ? tag : null, size);
        if (size > MaxPart && !sample.HighResolution) throw new InvalidDataException("首分片过大。");
        return sample;
    }

    internal async Task<byte[]> SegmentAsync(Uri uri, Sample? first, CancellationToken token, Action? onTail,
        bool highResolution = false)
    {
        int limit = (first?.HighResolution ?? highResolution) ? MaxHighPart : MaxPart;
        if (first?.Size > limit) throw new InvalidDataException("首分片过大。");
        if (first != null && first.Size == first.Data.Length) return first.Data;
        int offset = first is { StrongTag: not null, Size: > 0 } ? first.Data.Length : 0;
        EntityTagHeaderValue? tag = first?.StrongTag;
        long total = first?.Size ?? -1;
        byte[] data = offset == 0 ? [] : first!.Data;

        // Some CDNs respond to a normal GET with a bounded prefix (206).
        // Never expose it alone. Continue only with exact, versioned ranges,
        // within this segment's existing time, size and concurrency limits.
        const int maxResponses = 8;
        for (int attempt = 0; ; attempt++)
        {
            token.ThrowIfCancellationRequested();
            if (attempt == maxResponses) throw new InvalidDataException("分片续传次数超限。");
            using var response = await GetAsync(uri, token, offset > 0 ? new RangeHeaderValue(offset, null) : null,
                offset > 0 ? tag : null, segment: true).ConfigureAwait(false);
            var headers = response.Content.Headers;
            if (response.StatusCode == HttpStatusCode.OK)
            {
                // If a server ignores Range it must return a complete body.
                // Discard the old prefix instead of appending the response.
                if (headers.ContentRange != null || (total > 0 && headers.ContentLength is long n && n != total))
                    throw new InvalidDataException("分片总长度不一致。");
                data = [];
                long length200 = headers.ContentLength ?? total;
                if (length200 > limit) throw new InvalidDataException("播放源内容过大。");
                if (length200 < 0)
                {
                    // Chunked, unknown-size bodies keep the original growth limit.
                    data = await ReadAsync(response.Content, MaxPart, false, token).ConfigureAwait(false);
                    break;
                }
                await using var body = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
                data = await ReadPartAsync(body, data, 0, (int)length200, (int)length200, token, onTail)
                    .ConfigureAwait(false);
                if (!headers.ContentLength.HasValue && await body.ReadAsync(new byte[1], token).ConfigureAwait(false) != 0)
                    throw new InvalidDataException("分片长度超出约定范围。");
                break;
            }

            var r = headers.ContentRange;
            if (r?.Unit != "bytes" || r.From is not long from || r.To is not long end ||
                r.Length is not long size || size <= 0 || size > limit || end >= size || end < from ||
                (total > 0 && total != size) || (headers.ContentLength is long length && length != end - from + 1))
                throw new InvalidDataException("分片范围或总长度异常。");
            bool whole = from == 0 && end == size - 1;
            var received = response.Headers.ETag;
            if ((!whole && from != offset) || (tag != null && !tag.Equals(received)) ||
                (!whole && (received is not { IsWeak: false } || received.Tag == "*")))
                throw new InvalidDataException("分片续传校验失败。");

            total = size;
            tag = received;
            if (whole)
            {
                offset = 0;
                data = [];
            }
            int next = (int)end + 1;
            await using var stream = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
            data = await ReadPartAsync(stream, data, offset, next, (int)size, token,
                next == size ? onTail : null).ConfigureAwait(false);
            if (await stream.ReadAsync(new byte[1], token).ConfigureAwait(false) != 0)
                throw new InvalidDataException("分片长度超出约定范围。");
            offset = next;
            if (offset == size) break;
        }
        if (first != null && !data.AsSpan().StartsWith(first.Data))
            throw new InvalidDataException("首分片与探测样本不一致。");
        Transport.Verify(data);
        return data;
    }

    // A verified rendition may still change resolution. For each oversized
    // segment verify its own SPS before allocating or reading beyond 64 KiB.
    // Tiny versioned ranges can supply this prefix over several responses.
    private static async ValueTask<byte[]> ReadPartAsync(Stream stream, byte[] data, int offset, int next, int size,
        CancellationToken token, Action? onTail)
    {
        if (size > MaxPart && data.Length <= ProbeSize)
        {
            Array.Resize(ref data, ProbeSize);
            int stop = Math.Min(ProbeSize, next);
            await stream.ReadExactlyAsync(data.AsMemory(offset, stop - offset), token).ConfigureAwait(false);
            if (stop < ProbeSize) return data;
            Transport.Verify(data, whole: false, requireVideo: true);
            if (!Sample.IsHighResolution(Transport.Dimensions(data)))
                throw new InvalidDataException("分片过大且无法确认高清尺寸。");
            offset = stop;
        }
        token.ThrowIfCancellationRequested();
        Array.Resize(ref data, size);
        await ReadExactAsync(stream, data.AsMemory(offset, next - offset), token, onTail).ConfigureAwait(false);
        return data;
    }

    private static async ValueTask ReadExactAsync(Stream stream, Memory<byte> destination, CancellationToken token,
        Action? onTail)
    {
        if (onTail != null && destination.Length > 1)
        {
            // Only overlap the last half (at most 2 MiB). On a slow link,
            // narrow that window to about 100 ms at the observed body rate.
            int lead = destination.Length - Math.Min(destination.Length / 2, 2 * 1024 * 1024);
            long start = Environment.TickCount64;
            await stream.ReadExactlyAsync(destination[..lead], token).ConfigureAwait(false);
            destination = destination[lead..];
            long elapsed = Math.Max(1, Environment.TickCount64 - start);
            int wait = destination.Length - (int)Math.Min(destination.Length, lead * 100L / elapsed);
            if (wait > 0)
            {
                await stream.ReadExactlyAsync(destination[..wait], token).ConfigureAwait(false);
                destination = destination[wait..];
            }
            onTail();
        }
        await stream.ReadExactlyAsync(destination, token).ConfigureAwait(false);
    }

    private static async Task<byte[]> ReadAsync(HttpContent content, int cap, bool prefix, CancellationToken token)
    {
        var length = content.Headers.ContentLength;
        if (!prefix && length > cap) throw new InvalidDataException("播放源内容过大。");
        await using var stream = await content.ReadAsStreamAsync(token).ConfigureAwait(false);
        if (length.HasValue)
        {
            var exact = new byte[(int)Math.Min(cap, length.Value)];
            await stream.ReadExactlyAsync(exact, token).ConfigureAwait(false);
            return exact;
        }
        using var result = new MemoryStream(16384);
        byte[] scratch = new byte[16384];
        while (!prefix || result.Length < cap)
        {
            int available = (int)Math.Min(scratch.Length, cap - result.Length + (prefix ? 0 : 1));
            int n = await stream.ReadAsync(scratch.AsMemory(0, available), token).ConfigureAwait(false);
            if (n == 0) break;
            if (result.Length + n > cap) throw new InvalidDataException("播放源数据超出大小限制。");
            result.Write(scratch, 0, n);
        }
        return result.ToArray();
    }
}
