using System.Net;
using System.Net.Http.Headers;
using Togata.Streaming;

// Only generated fixtures and an in-process handler are used.
internal static class RangeChecks
{
    private const string Tag = "\"revision\"";
    private static readonly Uri Segment = new("https://media.example/0.ts");

    internal static async Task Run(byte[] source, Action<bool, string> check)
    {
        // The observed 240 KiB response ends inside a TS packet. Check
        // alignment only after assembling the complete segment.
        const int prefix = 245760, total = 759708;
        var bytes = new byte[total];
        for (int i = 0; i < bytes.Length; i += 188)
            Array.Copy(source, i % source.Length, bytes, i, 188);

        HttpResponseMessage Part(int from, int count, string? tag = Tag, long size = total)
        {
            var message = new HttpResponseMessage(HttpStatusCode.PartialContent)
            {
                Content = new ByteArrayContent(bytes, from, count)
            };
            message.Content.Headers.ContentRange = new ContentRangeHeaderValue(from, from + count - 1, size);
            if (tag != null) message.Headers.ETag = EntityTagHeaderValue.Parse(tag);
            return message;
        }

        async Task Test(string label, bool success, int calls, Func<int, HttpResponseMessage> reply, Sample? sample = null)
        {
            var mock = new Replies(reply);
            using var http = new HttpClient(mock);
            var origin = new Origin(http);
            try
            {
                var actual = await origin.SegmentAsync(Segment, sample, CancellationToken.None, null);
                check(success && actual.SequenceEqual(bytes) && mock.Count == calls, label);
            }
            catch (Exception ex) when (ex is InvalidDataException or IOException or HttpRequestException)
            {
                check(!success && mock.Count == calls, label);
            }
        }

        await Test("206 prefix from ordinary GET and verified If-Range tail", true, 2,
            i => i == 0 ? Part(0, prefix) : Part(prefix, total - prefix));
        await Test("one complete 206 does not require splicing", true, 1, _ => Part(0, total, null));
        await Test("bounded four-response transfer", true, 4,
            i => Part(i * prefix, Math.Min(prefix, total - i * prefix)));
        await Test("200 after If-Range replaces the partial body", true, 2,
            i => i == 0 ? Part(0, prefix) : new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(bytes) });
        await Test("reject a weak partial validator", false, 1, _ => Part(0, prefix, "W/" + Tag));
        await Test("reject a missing partial validator", false, 1, _ => Part(0, prefix, null));
        await Test("reject an unversioned tail", false, 2,
            i => i == 0 ? Part(0, prefix) : Part(prefix, total - prefix, null));
        await Test("reject tail after ETag change", false, 2,
            i => i == 0 ? Part(0, prefix) : Part(prefix, total - prefix, "\"different\""));
        await Test("reject an overlapping range from a stale cache", false, 2, _ => Part(0, prefix));
        await Test("reject a gap", false, 2,
            i => i == 0 ? Part(0, prefix) : Part(prefix + 1, total - prefix - 1));
        await Test("reject a changed total", false, 2,
            i => i == 0 ? Part(0, prefix) : Part(prefix, total - prefix, size: total + 188));
        await Test("reject a partial response over the original cap", false, 1,
            _ => Part(0, prefix, size: 12 * 1024 * 1024 + 1));
        await Test("reject a misleading Content-Length", false, 1, _ =>
        {
            var r = Part(0, prefix);
            r.Content.Headers.ContentLength = prefix - 1;
            return r;
        });
        await Test("reject premature EOF even with matching headers", false, 1, _ =>
        {
            var r = Part(0, prefix);
            r.Content.Headers.ContentLength = prefix + 1;
            r.Content.Headers.ContentRange = new ContentRangeHeaderValue(0, prefix, total);
            return r;
        });
        await Test("reject endless tiny 206 responses after eight", false, 8, i => Part(i * 188, 188));
        await Test("do not retry authorization failures", false, 1, _ => new HttpResponseMessage(HttpStatusCode.Forbidden));
        await Test("reject mismatching probe content", false, 1, _ => Part(0, total),
            new Sample(new byte[1024], null, total));
        await Test("require intact TS after successful range assembly", false, 2, i =>
        {
            if (i == 1) bytes[^188] = 0;
            return i == 0 ? Part(0, prefix) : Part(prefix, total - prefix);
        });

        using var playlist = new HttpClient(new Replies(_ => Part(0, total)));
        try
        {
            await new Origin(playlist).ManifestAsync(Segment, CancellationToken.None);
            check(false, "no partial manifest");
        }
        catch (InvalidDataException) { check(true, "manifest still rejects unsolicited 206"); }
    }

    private sealed class Replies(Func<int, HttpResponseMessage> reply) : HttpMessageHandler
    {
        public int Count;
        private long? _next;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            var range = request.Headers.Range?.Ranges.Single();
            if (request.RequestUri != Segment || request.Method != HttpMethod.Get ||
                range?.From != _next || range?.To != null ||
                (_next != null && request.Headers.IfRange?.EntityTag?.Tag != Tag))
                throw new Exception("invalid continuation request");
            var response = reply(Count++);
            _next = response.Content.Headers.ContentRange?.To + 1;
            return Task.FromResult(response);
        }
    }
}
