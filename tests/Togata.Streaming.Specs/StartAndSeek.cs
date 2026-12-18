using System.Net;
using Togata.Streaming;

internal static class StartAndSeek
{
    private const string Source = "https://films.example/start.m3u8";
    private static readonly TimeSpan Limit = TimeSpan.FromSeconds(3);

    internal static async Task Run(HttpClient local, byte[][] chunks, string list, Action<bool, string> check)
    {
        await Hints(local, chunks, list, check);
        await SupersededFailure(local, chunks, list, check);
        foreach (var scenario in new[] { "open", "transfer", "seek", "corrupt" })
        {
            var origin = new Controlled(chunks, list, scenario == "corrupt", scenario == "transfer");
            using var http = new HttpClient(origin);
            using var cache = new HlsBuffer(http);
            await cache.CheckAsync(Source);
            if (scenario == "open")
            {
                using var stream = cache.TryOpen(Source)!;
                await origin.Gates[0].Started.Task.WaitAsync(Limit);
                check(origin.Hits[0] == 1 && origin.Hits[1] == 0, "open overlaps player initialization, first segment only");
                stream.Dispose();
                await origin.Gates[0].Cancelled.Task.WaitAsync(Limit);
                check(!stream.IsFaulted, "close before playlist GET cancels speculative transfer");
                continue;
            }

            var warm = cache.PreheatAsync(Source);
            await Task.WhenAll(origin.Gates.Select(g => g.Started.Task)).WaitAsync(Limit);
            check(origin.Hits[2] == 0 && origin.Hits[3] == 0, $"overlap limited to two startup requests ({scenario})");
            if (scenario == "corrupt")
            {
                origin.Gates[0].Release.TrySetResult();
                check(!await warm.WaitAsync(Limit), "damaged first tail rejects warm-up");
                await origin.Gates[1].Cancelled.Task.WaitAsync(Limit);
                using var bad = cache.TryOpen(Source)!;
                using var reply = await local.GetAsync(new Uri(new Uri(bad.Url), "0.ts"));
                check(reply.StatusCode == HttpStatusCode.BadGateway && bad.IsFaulted,
                    "no bytes of corrupt segment are served after speculative overlap");
                continue;
            }

            using var active = cache.TryOpen(Source)!;
            var root = new Uri(active.Url);
            if (scenario == "transfer")
            {
                check(origin.Gates[0].Remaining < chunks[0].Length / 4, "slow first body narrows overlap window");
                cache.CancelPreheat();
                check(!await warm.WaitAsync(Limit), "cancel hover after playback takes ownership");
                foreach (var gate in origin.Gates) gate.Release.TrySetResult();
                byte[] zero = await local.GetByteArrayAsync(new Uri(root, "0.ts"));
                byte[] one = await local.GetByteArrayAsync(new Uri(root, "1.ts"));
                check(zero.SequenceEqual(chunks[0]) && one.SequenceEqual(chunks[1])
                    && origin.Hits[0] == 1 && origin.Hits[1] == 1
                    && origin.Gates.All(g => !g.Cancelled.Task.IsCompleted) && !active.IsFaulted,
                    "in-flight startup pair survives focus cancellation without redownload");
            }
            else
            {
                byte[] next = await local.GetByteArrayAsync(new Uri(root, "2.ts"));
                await Task.WhenAll(origin.Gates.Select(g => g.Cancelled.Task)).WaitAsync(Limit);
                check(!await warm.WaitAsync(Limit) && next.SequenceEqual(chunks[2]) && !active.IsFaulted,
                    "direct seek retires both startup transfers and preserves selected segment");
            }
        }
    }

    private static async Task Hints(HttpClient local, byte[][] chunks, string list, Action<bool, string> check)
    {
        var origin = new Controlled(chunks, list, false, false);
        using var http = new HttpClient(origin);
        using var cache = new HlsBuffer(http);
        await cache.CheckAsync(Source);
        using var active = cache.TryOpen(Source)!;
        check(HlsStream.Find(active.Url) == active && HlsStream.Find(active.Url + "?copy") == null &&
              HlsStream.Find(Source) == null, "only a live exact lease URL can receive a seek hint");
        await origin.Gates[0].Started.Task.WaitAsync(Limit);
        active.PrepareSeek(6.1, outsideCache: false);
        active.PrepareSeek(-.1, outsideCache: true);
        active.PrepareSeek(8, outsideCache: true);
        active.PrepareSeek(double.NaN, outsideCache: true);
        active.PrepareSeek(2, outsideCache: true);
        await origin.Gates[1].Started.Task.WaitAsync(Limit);
        await origin.Gates[0].Cancelled.Task.WaitAsync(Limit);
        check(origin.Hits[3] == 0 && origin.Hits[1] == 1, "ignore cached and invalid hints, map exact segment start");
        active.PrepareSeek(2.8, outsideCache: true);
        active.PrepareSeek(6.25, outsideCache: true);
        await origin.Gates[1].Cancelled.Task.WaitAsync(Limit);
        var root = new Uri(active.Url);
        var last = await local.GetByteArrayAsync(new Uri(root, "3.ts"));
        check(last.SequenceEqual(chunks[3]) && origin.Hits[1] == 1 && origin.Hits[2] == 0 &&
              origin.Hits[3] == 1 && !active.IsFaulted, "latest target wins and hands one verified segment to GET");
        active.Dispose();
        check(HlsStream.Find(active.Url) == null, "closing a lease removes its seek route");
    }

    private static async Task SupersededFailure(HttpClient local, byte[][] chunks, string list, Action<bool, string> check)
    {
        var origin = new Controlled(chunks, list, false, false) { HoldLast = true };
        using var http = new HttpClient(origin);
        using var cache = new HlsBuffer(http);
        await cache.CheckAsync(Source);
        using var active = cache.TryOpen(Source)!;
        var root = new Uri(active.Url);
        int faults = 0;
        active.Faulted += () => Interlocked.Increment(ref faults);
        var old = local.GetAsync(new Uri(root, "1.ts"));
        await origin.Gates[1].Started.Task.WaitAsync(Limit);
        active.PrepareSeek(6.25, outsideCache: true);
        await origin.Last.Started.Task.WaitAsync(Limit);
        origin.Gates[1].Release.SetException(new IOException("old request failed first"));
        using var failed = await old.WaitAsync(Limit);
        check(failed.StatusCode == HttpStatusCode.BadGateway && !active.IsFaulted && faults == 0,
              "a connected older GET can fail before the seek target without killing playback");
        origin.Last.Release.SetException(new IOException("current target unavailable"));
        using var current = await local.GetAsync(new Uri(root, "3.ts")).WaitAsync(Limit);
        check(current.StatusCode == HttpStatusCode.BadGateway && active.IsFaulted && faults == 1,
              "actual GET for the failed target still signals exactly one fault");
    }

    private sealed class Gate
    {
        public int Remaining;
        public readonly TaskCompletionSource Started = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource Release = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource Cancelled = new(TaskCreationOptions.RunContinuationsAsynchronously);
    }

    private sealed class Controlled(byte[][] chunks, string list, bool corrupt, bool slow) : HttpMessageHandler
    {
        public readonly Gate[] Gates = [new(), new()];
        public readonly Gate Last = new();
        public bool HoldLast { get; init; }
        public readonly int[] Hits = new int[4];

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            var path = request.RequestUri!.AbsolutePath;
            if (path == "/start.m3u8")
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(list) });
            int index = int.Parse(Path.GetFileNameWithoutExtension(path));
            byte[] data = chunks[index];
            HttpContent content = new ByteArrayContent(data);
            if (request.Headers.Range == null)
            {
                Interlocked.Increment(ref Hits[index]);
                if (index == 0 && corrupt)
                {
                    data = data.ToArray();
                    data[^188] = 0;
                }
                if (index < 2)
                    content = new StreamContent(new HeldBody(data, Gates[index], slow && index == 0)) { Headers = { ContentLength = data.Length } };
                if (index == 3 && HoldLast)
                    content = new StreamContent(new HeldBody(data, Last, false)) { Headers = { ContentLength = data.Length } };
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = content });
        }
    }

    private sealed class HeldBody(byte[] data, Gate gate, bool slow) : MemoryStream(data, writable: false)
    {
        public override async ValueTask<int> ReadAsync(Memory<byte> destination, CancellationToken token = default)
        {
            if (Position + destination.Length < Length)
            {
                if (slow && Position == 0) await Task.Delay(260, token);
                return await base.ReadAsync(destination, token);
            }
            gate.Remaining = destination.Length;
            gate.Started.TrySetResult();
            try
            {
                await gate.Release.Task.WaitAsync(TimeSpan.FromSeconds(6), token);
                return await base.ReadAsync(destination, token);
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested)
            {
                gate.Cancelled.TrySetResult();
                throw;
            }
        }
    }
}
