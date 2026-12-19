using System.Net;
using System.Net.Http.Headers;
using Togata.Streaming;

// Real local AVC samples, padded only with null TS packets. No external traffic.
internal static class LargePartChecks
{
    private const string Url = "https://films.example/large.m3u8";
    private const string Tag = "\"fixture\"";
    private const int MiB = 1024 * 1024, Probe = 64 * 1024;
    private static readonly TimeSpan Timeout = TimeSpan.FromSeconds(5);

    internal static async Task Run(HttpClient local, Dictionary<int,byte[]> samples, byte[] wide, Action<bool,string> check)
    {
        byte[] noSps = [0x47, 0x41, 0, 0x10, 0, 0, 1, 0xe0, ..new byte[180]];
        foreach (var (label, sample, size) in new[]
        {
            ("unmeasured UHD claim", noSps, 12 * MiB + 1),
            ("1080p SPS behind a UHD claim", samples[1080], 12 * MiB + 1),
            ("real UHD above 32 MiB", samples[2160], 32 * MiB + 1)
        })
        {
            int calls = 0;
            using var http = new HttpClient(new Fixture((_, request) =>
            {
                calls++;
                return Partial(Pad(sample, Probe + 188), 0, Probe, size);
            }));
            using var buffer = new HlsBuffer(http);
            check(!await buffer.PreheatAsync(Url) && buffer.TryOpen(Url) == null && calls == 1,
                $"large first part rejected after one bounded probe: {label}");
        }

        foreach (var (label, first, next, size, expectedRead) in new[]
        {
            ("low SPS rendition", samples[720], samples[2160], 13 * MiB, 0),
            ("unmeasured rendition", Pad(noSps, 188 * 3), samples[2160], 13 * MiB, 0),
            ("resolution dropped", samples[2160], samples[1080], 13 * MiB, Probe),
            ("missing SPS", samples[2160], noSps, 13 * MiB, Probe),
            ("oversized second part", samples[2160], samples[2160], 32 * MiB + 1, 0)
        })
        {
            int reads = 0;
            using var http = new HttpClient(new Fixture((index, _) =>
            {
                if (index == 0) return Full(first);
                var stream = new MeasuredBody(Pad(next, Probe + 188), n => reads += n);
                return new(HttpStatusCode.OK) { Content = new StreamContent(stream) { Headers = { ContentLength = size } } };
            }));
            using var buffer = new HlsBuffer(http);
            await buffer.CheckAsync(Url);
            string? reason = null;
            check(!await buffer.PreheatAsync(Url, onFailure: r => reason = r) && reason?.Contains("过大") == true &&
                  reads == expectedRead,
                $"large later part rejected before reading its body past the SPS check: {label}");
        }

        await TransferAndSeek(local, samples[2160], check);
        await SplitRange(samples[1440], check);
        await WideAndFallback(wide, samples[1080], check);
        await Budget(check);
    }

    private static async Task TransferAndSeek(HttpClient local, byte[] sample, Action<bool,string> check)
    {
        var body = Pad(sample, 32 * MiB);
        int probes = 0, starts = 0, seconds = 0, targets = 0;
        var held = new HeldBody(body);
        using var http = new HttpClient(new Fixture((index, request) =>
        {
            if (index == 0)
            {
                var range = request.Headers.Range?.Ranges.Single();
                if (range is { From: 0, To: Probe - 1 })
                {
                    Interlocked.Increment(ref probes);
                    return Partial(body, 0, Probe, body.Length);
                }
                if (range is not { From: Probe, To: null } || request.Headers.IfRange?.EntityTag?.Tag != Tag)
                    throw new Exception("missing validated large continuation");
                Interlocked.Increment(ref starts);
                return Partial(body, Probe, body.Length - Probe, body.Length);
            }
            if (index == 1)
            {
                Interlocked.Increment(ref seconds);
                return new(HttpStatusCode.OK) { Content = new StreamContent(held) { Headers = { ContentLength = body.Length } } };
            }
            Interlocked.Increment(ref targets);
            return Full(body);
        }));
        using var buffer = new HlsBuffer(http);
        check(await buffer.PreheatAsync(Url).WaitAsync(Timeout) && probes == 1 && starts == 1 && seconds == 0,
            "nearly 32 MiB measured UHD preheats one part without evicting its own start");
        using var stream = buffer.TryOpen(Url)!;
        var root = new Uri(stream.Url);
        async Task<bool> ReadRange(int index, int from, int count)
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, new Uri(root, $"{index}.ts"));
            req.Headers.Range = new RangeHeaderValue(from, from + count - 1);
            using var reply = await local.SendAsync(req).WaitAsync(Timeout);
            var actual = await reply.Content.ReadAsByteArrayAsync();
            return reply.StatusCode == HttpStatusCode.PartialContent && reply.Content.Headers.ContentRange?.Length == body.Length &&
                   actual.AsSpan().SequenceEqual(body.AsSpan(from, count));
        }
        check(await ReadRange(0, body.Length - 188, 188) && starts == 1,
            "large verified If-Range continuation reaches the last TS packet without refetch");
        await held.Started.Task.WaitAsync(Timeout);
        stream.PrepareSeek(4.5, outsideCache: true);
        await held.Cancelled.Task.WaitAsync(Timeout);
        check(await ReadRange(2, 0, sample.Length) && seconds == 1 && targets == 1 && !stream.IsFaulted,
            "large speculative body cancelled when seeking, full 200 target served once");
        using var header = await local.SendAsync(new HttpRequestMessage(HttpMethod.Head, new Uri(root, "0.ts"))).WaitAsync(Timeout);
        check(header.StatusCode == HttpStatusCode.OK && header.Content.Headers.ContentLength == body.Length &&
              probes == 1 && starts == 2 && !stream.IsFaulted, "two 32 MiB parts cannot coexist in 48 MiB cache");
    }

    private static async Task SplitRange(byte[] sample, Action<bool,string> check)
    {
        byte[] body = Pad(sample, 13 * MiB);
        int calls = 0;
        using var http = new HttpClient(new Fixture((index, req) =>
        {
            if (index == 0) return Full(sample);
            calls++;
            return req.Headers.Range == null ? Partial(body, 0, 188, body.Length) :
                Partial(body, 188, body.Length - 188, body.Length);
        }));
        using var buffer = new HlsBuffer(http);
        var info = await buffer.CheckAsync(Url);
        check(info is { Measured:true, Height:1440 } && await buffer.PreheatAsync(Url) && calls == 2,
            "measured 2K admits a 13 MiB second part whose SPS spans two versioned replies");
    }

    private static async Task WideAndFallback(byte[] sample, byte[] downgraded, Action<bool,string> check)
    {
        var body = Pad(sample, 13 * MiB);
        foreach (string scenario in new[] { "wide", "corrupt", "downgrade", "chunked" })
        {
            int calls = 0;
            using var http = new HttpClient(new Fixture((index, req) =>
            {
                calls++;
                if (scenario == "chunked")
                    return new(HttpStatusCode.OK) { Content = new StreamContent(new UnknownLength(body)) };
                if (calls == 1) return Partial(body, 0, Probe, body.Length);
                if (calls == 2) return Partial(body, Probe, Probe, body.Length);
                if (scenario == "corrupt") body[^188] = 0;
                if (scenario == "downgrade") return Full(Pad(downgraded, body.Length));
                return Full(body);
            }));
            using var buffer = new HlsBuffer(http);
            var info = await buffer.CheckAsync(Url);
            bool warm = await buffer.PreheatAsync(Url);
            check(info is { Measured:true, Height:1280, Width:3840 } && warm == (scenario == "wide") &&
                  calls == (scenario == "chunked" ? 2 : 3), $"large 3840-wide part with 200 fallback: {scenario}");
            body[^188] = 0x47;
        }
    }

    private sealed class UnknownLength(byte[] body) : MemoryStream(body, writable:false)
    {
        public override bool CanSeek => false;
    }

    private static async Task Budget(Action<bool,string> check)
    {
        var cache = new Shared<int,string>(4, 3, 90, 22, default, static value => value.Length, 48);
        Task<string> Add(int i, int size) => cache.GetAsync(i, _ => Task.FromResult(new string('a', size)), default);
        for (int i = 0; i < 4; i++) await Add(i, 12);
        check(cache.Peek(0) != null && cache.Peek(3) != null, "weighted cache still holds four ordinary parts");
        await Add(4, 32);
        await Add(5, 4);
        check(cache.Peek(2) == null && cache.Peek(3) != null && cache.Peek(4) != null && cache.Peek(5) != null,
            "weighted cache evicts several old parts and keeps exactly 48 cost units");
        await Add(6, 49);
        check(cache.Peek(6) == null && cache.Peek(3) != null, "weighted cache rejects a single over-budget result");
    }

    private static byte[] Pad(byte[] source, int size)
    {
        var data = new byte[size / 188 * 188];
        source.CopyTo(data, 0);
        for (int i = source.Length; i < data.Length; i += 188)
        {
            data[i] = 0x47;
            data[i + 1] = 0x1f;
            data[i + 2] = 0xff;
            data[i + 3] = 0x10;
        }
        return data;
    }

    private static HttpResponseMessage Full(byte[] data) => new(HttpStatusCode.OK) { Content = new ByteArrayContent(data) };
    private static HttpResponseMessage Partial(byte[] data, int offset, int count, int total)
    {
        var reply = new HttpResponseMessage(HttpStatusCode.PartialContent) { Content = new ByteArrayContent(data, offset, count) };
        reply.Headers.ETag = EntityTagHeaderValue.Parse(Tag);
        reply.Content.Headers.ContentRange = new ContentRangeHeaderValue(offset, offset + count - 1, total);
        return reply;
    }

    private sealed class MeasuredBody(byte[] body, Action<int> read) : MemoryStream(body, writable:false)
    {
        public override async ValueTask<int> ReadAsync(Memory<byte> destination, CancellationToken token = default)
        {
            int count = await base.ReadAsync(destination, token);
            read(count);
            return count;
        }
    }

    private sealed class HeldBody(byte[] body) : MemoryStream(body, writable:false)
    {
        public readonly TaskCompletionSource Started = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource Cancelled = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public override async ValueTask<int> ReadAsync(Memory<byte> destination, CancellationToken token = default)
        {
            if (Position < Probe) return await base.ReadAsync(destination, token);
            Started.TrySetResult();
            try { await Task.Delay(Timeout, token); }
            catch (OperationCanceledException) { Cancelled.TrySetResult(); throw; }
            throw new TimeoutException();
        }
    }

    private sealed class Fixture(Func<int,HttpRequestMessage,HttpResponseMessage> send) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            string path = request.RequestUri!.AbsolutePath;
            return Task.FromResult(path switch
            {
                "/large.m3u8" => new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=38000000,RESOLUTION=3840x2160\nv.m3u8\n")
                },
                "/v.m3u8" => new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\n0.ts\n#EXTINF:2,\n1.ts\n#EXTINF:2,\n2.ts\n#EXT-X-ENDLIST")
                },
                _ => send(int.Parse(Path.GetFileNameWithoutExtension(path)), request)
            });
        }
    }
}
