using System.Buffers.Binary;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using Togata.Core;

internal static class Mp4Checks
{
    private static readonly Uri Url = new("https://films.example/distribution.mp4");
    private static readonly EntityTagHeaderValue Tag = new("\"edition-a\"");

    private static byte[] Box(string type, params byte[][] items)
    {
        byte[] box = new byte[8 + items.Sum(b => b.Length)];
        BinaryPrimitives.WriteInt32BigEndian(box, box.Length);
        Encoding.ASCII.GetBytes(type, box.AsSpan(4));
        int at = 8;
        foreach (var item in items)
        {
            item.CopyTo(box, at);
            at += item.Length;
        }
        return box;
    }

    private static byte[] Track(int width, int height, string codec = "avc1", string kind = "vide")
    {
        byte[] entry = new byte[78];
        BinaryPrimitives.WriteUInt16BigEndian(entry.AsSpan(24), (ushort)width);
        BinaryPrimitives.WriteUInt16BigEndian(entry.AsSpan(26), (ushort)height);
        byte[] stsd = Box("stsd", [0, 0, 0, 0, 0, 0, 0, 1], Box(codec, entry));
        byte[] hdlr = Box("hdlr", new byte[8], Encoding.ASCII.GetBytes(kind), new byte[12]);
        return Box("trak", Box("tkhd", new byte[84]), Box("mdia", hdlr, Box("minf", Box("stbl", stsd))));
    }

    public static async Task Run(Action<bool, string> check)
    {
        byte[] ftyp = Box("ftyp", "isom"u8.ToArray(), new byte[4]);
        byte[] audio = Track(7680, 4320, kind: "soun");
        foreach (var (w,h,tier) in new (int,int,int)[] { (7680,3200,4320), (3840,1608,2160), (2880,2160,2160),
            (2560,1440,1440), (2580,1080,1080), (1440,1072,1080), (1920,804,1080), (1280,536,720),
            (960,720,720), (854,480,480) })
        {
            byte[] head = [..ftyp, ..Box("moov", audio, Track(w,h))];
            var size = Mp4Probe.Dimensions(head);
            check(size is { } measured && measured == (w,h) && VideoQuality.Tier(measured.Width, measured.Height) == tier,
                $"MP4 video track and common tier {w}x{h} -> {tier}");
        }
        check(VideoQuality.Tier(0,0) == 0 && VideoQuality.Tier(640,0) == 480, "no dimensions vs known SD width");
        byte[] valid = Box("moov", Track(3840,1608,"hvc1"));
        check(Mp4Probe.Dimensions([..ftyp, ..Box("mdat", valid)]) == null &&
              Mp4Probe.Dimensions([..ftyp, ..Box("moov", audio)]) == null &&
              Mp4Probe.Dimensions([..ftyp, ..Box("moov", Track(1920,1080,"mp4a"))]) == null &&
              Mp4Probe.Dimensions([..ftyp, ..Box("moov", Track(65535,1))]) == null,
              "ignore moov inside media, audio, nonvisual descriptions and implausible sizes");

        byte[] shortParent = valid.ToArray();
        BinaryPrimitives.WriteInt32BigEndian(shortParent, 32);
        check(Mp4Probe.Dimensions([..ftyp, ..shortParent]) == null &&
              Mp4Probe.Dimensions([..ftyp, ..valid[..110]]) == null,
              "reject truncated sample descriptions and boxes past parent boundary");
        byte[] padded = Box("moov", Box("free", new byte[100000]), Track(2560,1440,"av01"));
        byte[] prefix = new byte[4096];
        ftyp.CopyTo(prefix, 0);
        var large = Box("mdat", new byte[8]);
        BinaryPrimitives.WriteInt32BigEndian(large, 1);
        long offset = 5L * 1024 * 1024 * 1024;
        BinaryPrimitives.WriteInt64BigEndian(large.AsSpan(8), offset - ftyp.Length);
        large.CopyTo(prefix, ftyp.Length);
        var ranges = new Ranges(offset, padded);
        using var client = new HttpClient(ranges);
        long total = offset + padded.Length;
        var result = await Mp4Probe.DimensionsAsync(client, Url, prefix, total, default, Tag);
        check(result == (2560,1440) && ranges.Starts.SequenceEqual([offset, offset + 100016]),
            "skip a 64-bit mdat and large metadata using only two validated ranges");

        int count = ranges.Starts.Count;
        check(await Mp4Probe.DimensionsAsync(client, Url, (byte[])[..ftyp, ..valid], 500000, default) == (3840,1608)
            && await Mp4Probe.DimensionsAsync(client, Url, prefix, null, default) == null &&
            await Mp4Probe.DimensionsAsync(client, Url, prefix, 20000, default) == null &&
            ranges.Starts.Count == count, "no network for fast-start, unknown length or impossible file bounds");
        foreach (string unsafeUrl in new[] { "https://127.0.0.1/x", "http://films.example/x", "https://device.local/x",
            "https://user@films.example/x", "https://films.example:4433/x" })
            check(await Mp4Probe.DimensionsAsync(client, new Uri(unsafeUrl), prefix, total, default) == null &&
                  ranges.Starts.Count == count, "no MP4 range on " + unsafeUrl);

        foreach (string fault in new[] { "redirect", "ignored", "range", "length", "entity", "truncated", "error" })
        {
            ranges.Fault = fault;
            count = ranges.Starts.Count;
            check(await Mp4Probe.DimensionsAsync(client, Url, prefix, total, default, Tag) == null &&
                  ranges.Starts.Count == count + 1, "no MP4 size from bad range " + fault);
        }
        byte[] many = Box("moov", Box("free", new byte[20000]), Box("free", new byte[20000]),
            Box("free", new byte[20000]), Track(3840,2160));
        var capped = new Ranges(offset, many);
        using var limited = new HttpClient(capped);
        check(await Mp4Probe.DimensionsAsync(limited, Url, prefix, offset + many.Length, default, Tag) == null &&
            capped.Starts.Count == 3, "three-request hard cap, no fallback full download");
        ranges.Fault = "wait";
        using var cancel = new CancellationTokenSource();
        var pending = Mp4Probe.DimensionsAsync(client, Url, prefix, total, cancel.Token, Tag);
        await ranges.Started.Task.WaitAsync(TimeSpan.FromSeconds(2));
        cancel.Cancel();
        try { await pending; throw new Exception("ignored cancellation"); }
        catch (OperationCanceledException) { check(true, "caller cancellation stops in-flight MP4 range"); }
    }

    private sealed class Ranges(long offset, byte[] tail) : HttpMessageHandler
    {
        public List<long> Starts { get; } = [];
        public string? Fault;
        public readonly TaskCompletionSource Started = new(TaskCreationOptions.RunContinuationsAsynchronously);
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            if (request.RequestUri != Url || request.Method != HttpMethod.Get ||
                request.Headers.Range?.Ranges.Single() is not { From: long start, To: long end } ||
                start < offset || end >= offset + tail.Length || end - start >= 16384 ||
                !Tag.Equals(request.Headers.IfRange?.EntityTag)) throw new Exception("unexpected MP4 request");
            Starts.Add(start);
            if (Fault == "wait")
            {
                Started.TrySetResult();
                await Task.Delay(Timeout.Infinite, token);
            }
            if (Fault == "error") throw new HttpRequestException();
            var code = Fault switch
            {
                "redirect" => HttpStatusCode.Redirect,
                "ignored" => HttpStatusCode.OK,
                _ => HttpStatusCode.PartialContent
            };
            var response = new HttpResponseMessage(code)
            {
                Content = new ByteArrayContent(tail, (int)(start - offset), (int)(end - start + (Fault == "truncated" ? 0 : 1)))
            };
            response.Content.Headers.ContentRange = new(start + (Fault == "range" ? 1 : 0), end,
                offset + tail.Length + (Fault == "length" ? 1 : 0));
            response.Headers.ETag = Fault == "entity" ? new("\"edition-b\"") : Tag;
            if (Fault == "redirect") response.Headers.Location = new("https://127.0.0.1/x");
            return response;
        }
    }
}
