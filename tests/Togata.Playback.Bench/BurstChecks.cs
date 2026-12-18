using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text.Json;
using Togata.Playback;

internal static class BurstChecks
{
    public static async Task RunAsync(string root, int repeat)
    {
        if (repeat is < 1 or > 20) throw new ArgumentOutOfRangeException(nameof(repeat));
        await using var player = new MpvPlayer(0, headless: true);
        var errors = new ConcurrentQueue<string>();
        player.Error += errors.Enqueue;
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        player.PlaybackStarted += _ => started.TrySetResult();
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(60));
        var token = deadline.Token;
        var timeline = new TaskCompletionSource<long>(TaskCreationOptions.RunContinuationsAsynchronously);
        long baseline = 0;
        int frames = 0;
        void Sample(PlayerState state)
        {
            if (!state.IsPlaying || state.Position < 0.5) return;
            if (++frames == 1) baseline = GC.GetAllocatedBytesForCurrentThread();
            if (frames == 21) timeline.TrySetResult(GC.GetAllocatedBytesForCurrentThread() - baseline);
        }
        player.StateChanged += Sample;
        player.Load(Path.Combine(root, "1080p-h264.mp4"));
        await started.Task.WaitAsync(token);
        long workerBytes = await timeline.Task.WaitAsync(token);
        player.StateChanged -= Sample;
        player.Pause();
        while (!player.State.IsPaused) await Task.Delay(5, token);
        var rows = new List<object>();
        const int burst = 256;
        for (int run = 1; run <= repeat; run++)
        {
            double target = run % 2 == 0 ? 1.25 : 6.25;
            var completed = new TaskCompletionSource<double>(TaskCreationOptions.RunContinuationsAsynchronously);
            var watch = Stopwatch.StartNew();
            void Finish(double _)
            {
                if (Math.Abs(player.State.Position - target) < 0.08)
                    completed.TrySetResult(watch.Elapsed.TotalMilliseconds);
            }
            player.SeekCompleted += Finish;
            for (int i = 1; i < burst; i++) player.Seek(2 + 3.0 * i / burst);
            player.Seek(target, exact: true);
            double elapsed = await completed.Task.WaitAsync(token);
            player.SeekCompleted -= Finish;
            if (!errors.IsEmpty || !player.State.IsPaused) throw new InvalidDataException("scrub state");
            rows.Add(new { run, target, elapsed, position = player.State.Position });
            Console.WriteLine($"burst {run} x{burst}, exact {target} s in {elapsed:F1} ms");
        }
        await File.WriteAllTextAsync(Path.Combine(root, "burst.json"),
            JsonSerializer.Serialize(new { CreatedUtc = DateTime.UtcNow, player.Version, burst,
                workerBytesPerTwentyUpdates = workerBytes, rows }, new JsonSerializerOptions { WriteIndented = true }));
        Console.WriteLine($"worker allocation across 20 updates: {workerBytes} bytes");
    }
}
