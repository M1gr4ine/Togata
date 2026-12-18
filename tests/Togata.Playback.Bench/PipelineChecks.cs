using System.Collections.Concurrent;
using System.Diagnostics;
using System.Diagnostics.Tracing;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Threading.Channels;
using Togata.Playback;

internal static class PipelineChecks
{
    // Keep the comparison runner usable with the last pre-change DLL as well.
    [MethodImpl(MethodImplOptions.NoInlining)]
    private static ProgressiveStream? Open(ProgressiveCache cache, string source) => cache.TryOpenForPlayback(source);

    public static async Task RunAsync(string root, int repeat, bool gpu, (string Name, string Url)[] films, bool legacy)
    {
        using var network = new Connections();
        var rows = new List<object>();
        await using var mpv = new MpvPlayer(0, headless: true, headlessGpu: gpu);
        var starts = Channel.CreateUnbounded<PlaybackStart>();
        var seeks = Channel.CreateUnbounded<double>();
        var errors = new ConcurrentQueue<string>();
        mpv.PlaybackStarted += s => starts.Writer.TryWrite(s);
        mpv.SeekCompleted += ms => seeks.Writer.TryWrite(ms);
        mpv.Error += errors.Enqueue;
        for (int run = 1; run <= repeat; run++)
        {
            foreach (int lead in new[] { 2300, 0, 600 })
            {
                var film = films[lead == 600 ? 1 : 0];
                // Use a fresh pool for both Charge runs and prime Spring's pool
                // with another movie's 4 MiB prefix.
                using var cache = new ProgressiveCache(films.Select(f => f.Url));
                if (lead == 600 && !await cache.PreheatAsync(films[0].Url))
                    throw new InvalidOperationException("priming failed");
                using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(30));
                var token = timeout.Token;
                network.Reset();
                var clock = Stopwatch.StartNew();
                async Task<double?> Preheat()
                {
                    if (!await cache.PreheatAsync(film.Url, token)) return null;
                    return clock.Elapsed.TotalMilliseconds;
                }
                var full = Preheat();
                if (lead > 0) await Task.Delay(lead, token);
                double clickedMs = clock.Elapsed.TotalMilliseconds;
                using var lease = legacy ? cache.TryOpen(film.Url) : Open(cache, film.Url);
                mpv.Load(lease?.Url ?? film.Url);
                var start = await starts.Reader.ReadAsync(token);
                double clickToStartMs = clock.Elapsed.TotalMilliseconds - clickedMs;
                var state = mpv.State;
                bool beforeFull = !full.IsCompleted;
                double? completeMs = await full;
                if (completeMs == null && (legacy || lead > 0 || lease != null))
                    throw new InvalidDataException("unexpected preheat failure");
                if (!legacy && lead == 0 && (lease != null || completeMs != null))
                    throw new InvalidDataException("simultaneous request duplicated initial download");
                int bufferingSamples = 0;
                while (mpv.State.Position < 6 || lease?.UpstreamBytes < 65536)
                {
                    if (lease?.IsFaulted == true || !errors.IsEmpty) throw new IOException("playback failed");
                    if (mpv.State.IsBuffering) bufferingSamples++;
                    await Task.Delay(20, token);
                }
                double atSixMs = clock.Elapsed.TotalMilliseconds - clickedMs;
                double position = mpv.State.Position;
                int droppedFrames = mpv.State.DroppedFrames;
                double seekAtMs = clock.Elapsed.TotalMilliseconds;
                mpv.Seek(120, exact: true);
                double seekMs = await seeks.Reader.ReadAsync(token);
                double afterSeek = mpv.State.Position;
                if (Math.Abs(afterSeek - 120) >= 0.5 || lease?.IsFaulted == true || !errors.IsEmpty ||
                    state.Width != (lead == 600 ? 1920 : 3840) || (gpu && state.HardwareDecoder != "d3d11va-copy"))
                    throw new InvalidDataException("unexpected decode or seek result");
                Console.WriteLine($"{film.Name} lead={lead} ms, lease={lease != null}, full={completeMs:F1}, " +
                                  $"click={clickToStartMs:F1}, beforeFull={beforeFull}, seek={seekMs:F1} ms");
                rows.Add(new
                {
                    film.Name, run, lead, clickedMs, viaCache = lease != null, clickToStartMs, beforeFull,
                    completeMs, start.FileLoadedMs, start.RestartMs, atSixMs, position, bufferingSamples, droppedFrames,
                    seekAtMs, seekMs, afterSeek,
                    state.Width, state.Height, state.HardwareDecoder, state.VideoCodec,
                    cached = lease?.CachedBytes, upstream = lease?.UpstreamBytes, network = network.Events.ToArray()
                });
                await File.WriteAllTextAsync(Path.Combine(root, "pipeline.json"),
                    JsonSerializer.Serialize(new { CreatedUtc = DateTime.UtcNow, mpv.Version, repeat, legacy, rows },
                        new JsonSerializerOptions { WriteIndented = true }));
                mpv.Stop();
                while (mpv.State.Source != "") await Task.Delay(10, token);
            }
        }
    }

    private sealed class Connections : EventListener
    {
        private readonly Stopwatch _clock = Stopwatch.StartNew();
        internal ConcurrentQueue<string> Events { get; } = new();
        internal void Reset() { Events.Clear(); _clock.Restart(); }
        protected override void OnEventSourceCreated(EventSource source)
        {
            if (source.Name == "System.Net.Http") EnableEvents(source, EventLevel.Informational);
        }
        protected override void OnEventWritten(EventWrittenEventArgs e)
        {
            string? item = e.EventName switch
            {
                "ConnectionEstablished" => $"HTTP/{e.Payload![0]}.{e.Payload[1]} connection {e.Payload[2]}",
                "ConnectionClosed" => $"closed connection {e.Payload![2]}",
                "RequestHeadersStart" => $"GET on connection {e.Payload![0]}",
                "RequestStop" => $"headers {e.Payload![0]}",
                _ => null
            };
            if (item != null) Events.Enqueue($"{_clock.ElapsedMilliseconds} ms {item}");
        }
    }
}
