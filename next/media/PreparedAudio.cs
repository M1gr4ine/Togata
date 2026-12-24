using System.Collections.Concurrent;
using System.Diagnostics;
using System.Globalization;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.RegularExpressions;

namespace Togata.Media;

internal sealed record TimedSpeech(double Start, double End, string Text, string Language, bool Pivot);

internal sealed class PreparedAudio(LocalAi ai, CancellationToken lifetime) : IDisposable
{
    private const int SampleRate = 16000;
    private const int CacheLimit = 32 << 20;
    private const int MaxCacheDecode = 37;
    private readonly ConcurrentDictionary<string, Job> jobs = new();

    private sealed class Job(string? file, double start, double seconds, int audio, string language,
        NamedPipeServerStream? pipe, CancellationToken lifetime)
    {
        public readonly CancellationTokenSource Stop = CancellationTokenSource.CreateLinkedTokenSource(lifetime);
        public string? File { get; } = file;
        public double Start { get; } = start;
        public double Seconds { get; } = seconds;
        public int Audio { get; } = audio;
        public string Language { get; } = language;
        public NamedPipeServerStream? Pipe { get; } = pipe;
        public Task? Connection { get; set; }
        private int claimed;
        private bool closed;

        public bool TryClaim() => Interlocked.Exchange(ref claimed, 1) == 0;
        public void Cancel()
        {
            lock (Stop) if (!closed) Stop.Cancel();
        }
        public void Close()
        {
            lock (Stop)
            {
                Stop.Cancel();
                Pipe?.Dispose();
                Stop.Dispose();
                closed = true;
            }
        }
    }

    public object Prepare(string? file, double start, double seconds, int audio, string language, string format)
    {
        if (!double.IsFinite(start) || start is < 0 or > 10_000_000 || !double.IsFinite(seconds) || seconds is < .2 or > 6 || audio is < 0 or > 4095)
            throw new InvalidDataException("预读位置、长度或音轨编号无效。");
        if (jobs.Count >= 4) throw new InvalidOperationException("还有未完成的听译预读。");
        if (format is not ("mkv" or "ts")) throw new InvalidDataException("只支持已有的 Matroska 或 MPEG-TS 播放缓存。");
        if (file is not null) file = LocalFile(file);
        string handle = Convert.ToHexString(RandomNumberGenerator.GetBytes(16));
        string? pipeName = file is null ? "togata-ahead-" + handle + "." + format : null;
        var pipe = pipeName is null ? null : new NamedPipeServerStream(pipeName, PipeDirection.In, 1, PipeTransmissionMode.Byte,
            PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
        var job = new Job(file, start, seconds, audio, language, pipe, lifetime);
        jobs[handle] = job;
        job.Stop.CancelAfter(TimeSpan.FromSeconds(22));
        if (pipe is not null) job.Connection = pipe.WaitForConnectionAsync(job.Stop.Token);
        _ = Expire(handle, job);
        return new { job = handle, pipe = pipeName is null ? null : @"\\.\pipe\" + pipeName };
    }

    private async Task Expire(string handle, Job job)
    {
        try { await Task.Delay(Timeout.Infinite, job.Stop.Token); }
        catch (OperationCanceledException) { }
        if (job.TryClaim()) Forget(handle, job);
    }

    private void Forget(string handle, Job job)
    {
        jobs.TryRemove(handle, out _);
        job.Close();
    }

    public void Cancel(string handle)
    {
        if (!jobs.TryGetValue(handle, out var job)) return;
        job.Cancel();
        if (job.TryClaim()) Forget(handle, job);
    }

    public async Task<object> Read(string handle, double? anchor, CancellationToken cancellation)
    {
        if (!jobs.TryGetValue(handle, out var job) || !job.TryClaim()) throw new InvalidDataException("预读任务已取消、过期或被读取。");
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation, job.Stop.Token);
            byte[] pcm;
            if (job.File is { } file)
            {
                LocalFile(file);
                (pcm, _) = await Decode(file, null, job.Start, job.Seconds, job.Audio, timeout.Token);
            }
            else
            {
                if (anchor is null || !double.IsFinite(anchor.Value) || anchor < 0 || anchor > job.Start + .25 || job.Start - anchor > 30)
                    throw new InvalidDataException("缓存缺少可用的起点关键帧。");
                byte[] cache;
                using (var receive = CancellationTokenSource.CreateLinkedTokenSource(timeout.Token))
                {
                    receive.CancelAfter(TimeSpan.FromSeconds(4));
                    try
                    {
                        await job.Connection!.WaitAsync(receive.Token);
                        cache = await ReadBounded(job.Pipe!, CacheLimit, receive.Token);
                    }
                    catch (OperationCanceledException) when (!timeout.IsCancellationRequested)
                    { throw new TimeoutException("播放器没有在时限内导出已有音频缓存。"); }
                }
                var (decoded, alignment) = await Decode(null, cache, 0, MaxCacheDecode, 0, timeout.Token);
                double skip = job.Start - anchor.Value - alignment;
                if (skip is < -1 or > 30 || !double.IsFinite(skip)) throw new InvalidDataException("缓存音轨与影片时间对不上。");
                int wanted = (int)Math.Round(job.Seconds * SampleRate);
                int discard = (int)Math.Round(Math.Max(0, skip) * SampleRate);
                int padding = (int)Math.Round(Math.Max(0, -skip) * SampleRate);
                if (decoded.Length <= discard * 2 || padding >= wanted) throw new InvalidDataException("播放器缓存没有覆盖目标片段。");
                int take = Math.Min(wanted - padding, decoded.Length / 2 - discard);
                pcm = new byte[(take + padding) * 2];
                decoded.AsSpan(discard * 2, take * 2).CopyTo(pcm.AsSpan(padding * 2));
            }

            double seconds = pcm.Length / 2d / SampleRate;
            if (seconds < .2) throw new InvalidDataException("选中音轨的预读数据不足。");
            if (seconds < job.Seconds - .16) throw new InvalidDataException("选中音轨还没有缓存完整请求范围。");
            var segments = new List<TimedSpeech>();
            foreach (var (start, end) in Voices(pcm))
            {
                timeout.Token.ThrowIfCancellationRequested();
                var voice = pcm.AsSpan(start * 2, (end - start) * 2).ToArray();
                var heard = await ai.Transcribe(voice, job.Language, timeout.Token);
                if (heard.Text.Length > 0)
                    segments.Add(new(job.Start + start / (double)SampleRate, job.Start + end / (double)SampleRate,
                        heard.Text, heard.Language, heard.Pivot));
            }
            return new
            {
                text = string.Join(' ', segments.Select(segment => segment.Text)),
                language = segments.Count > 0 ? segments[0].Language : LocalAi.Normalize(job.Language),
                pivot = segments.Exists(segment => segment.Pivot),
                seconds,
                segments
            };
        }
        finally { Forget(handle, job); }
    }

    private static List<(int Start, int End)> Voices(byte[] pcm)
    {
        var samples = MemoryMarshal.Cast<byte, short>(pcm);
        var ranges = new List<(int, int)>();
        const int frame = 320;
        int first = -1, last = -1, active = 0;
        for (int at = 0; at + frame <= samples.Length; at += frame)
        {
            long energy = 0;
            foreach (int value in samples.Slice(at, frame)) energy += value * value;
            if (energy > 48L * 48 * frame)
            {
                if (first < 0) first = at;
                last = at + frame;
                active++;
            }
            if (first < 0 || at - last < 16 * frame && at - first < 188 * frame) continue;
            if (active >= 8) ranges.Add((Math.Max(0, first - 3 * frame), Math.Min(samples.Length, last + 5 * frame)));
            first = last = -1;
            active = 0;
        }
        if (first >= 0 && active >= 8) ranges.Add((Math.Max(0, first - 3 * frame), Math.Min(samples.Length, last + 5 * frame)));
        return ranges;
    }

    private static string LocalFile(string file)
    {
        if (file.Length < 4 || !char.IsAsciiLetter(file[0]) || file[1] != ':' || file[2] is not ('/' or '\\') ||
            file.AsSpan(2).Contains(':') || file.Any(char.IsControl))
            throw new InvalidDataException("预读只接受本机磁盘文件，远程媒体必须使用现有缓存。");
        string path = Path.GetFullPath(file);
        string root = Path.GetPathRoot(path)!;
        if (new DriveInfo(root).DriveType is not (DriveType.Fixed or DriveType.Removable or DriveType.CDRom or DriveType.Ram))
            throw new InvalidDataException("不从网络磁盘预读音频。");
        string current = root;
        foreach (string part in path[root.Length..].Split(Path.DirectorySeparatorChar, StringSplitOptions.RemoveEmptyEntries))
        {
            current = Path.Combine(current, part);
            if ((File.GetAttributes(current) & FileAttributes.ReparsePoint) != 0)
                throw new InvalidDataException("不从重解析路径预读音频。");
        }
        if (!File.Exists(path)) throw new InvalidDataException("本机媒体文件不存在。");
        return path;
    }

    private static async Task<(byte[] Pcm, double Alignment)> Decode(string? path, byte[]? cache, double start, double seconds, int audio,
        CancellationToken cancellation)
    {
        string ffmpeg = Path.Combine(AppContext.BaseDirectory, "ffmpeg.exe");
        if (!File.Exists(ffmpeg)) throw new FileNotFoundException("预读音频组件 FFmpeg 未安装。");
        var options = new ProcessStartInfo(ffmpeg)
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true,
            RedirectStandardOutput = true, RedirectStandardError = true, WorkingDirectory = AppContext.BaseDirectory,
            StandardInputEncoding = new System.Text.UTF8Encoding(false)
        };
        void Add(params string[] args) { foreach (string arg in args) options.ArgumentList.Add(arg); }
        string Number(double value) => value.ToString("R", CultureInfo.InvariantCulture);
        Add("-hide_banner", "-nostdin", "-nostats", "-loglevel", cache is null ? "error" : "info",
            "-max_alloc", "268435456", "-probesize", "2097152", "-analyzeduration", "1200000", "-threads", "1");
        if (cache is null)
            Add("-protocol_whitelist", "file,pipe", "-format_whitelist", "mov,matroska,webm,avi,mpegts,flv,mp3,flac,ogg,wav,aac",
                "-ss", Number(start), "-i", path!, "-map", $"0:{audio}", "-vn", "-sn", "-dn",
                "-af", "aresample=16000:async=1:first_pts=0");
        else
        {
            string format = cache.AsSpan().StartsWith(new byte[] { 0x1A, 0x45, 0xDF, 0xA3 }) ? "matroska" : "mpegts";
            if (format == "mpegts" && (cache.Length < 564 || cache[0] != 0x47 || cache[188] != 0x47 || cache[376] != 0x47))
                throw new InvalidDataException("缓存数据不是 Matroska 或 MPEG-TS 媒体。");
            Add("-copyts", "-protocol_whitelist", "pipe", "-f", format, "-i", "pipe:0", "-map", "0:a:0",
                "-vn", "-sn", "-dn", "-af", "ashowinfo,asetpts=PTS-STARTPTS,aresample=16000:async=1:first_pts=0");
        }
        Add("-t", Number(seconds), "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", "-f", "s16le", "pipe:1");
        if (cache is not null) Add("-map", "0:v:0", "-an", "-sn", "-dn", "-frames:v", "1", "-vf", "showinfo", "-f", "null", "-");

        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        timeout.CancelAfter(TimeSpan.FromSeconds(12));
        var token = timeout.Token;
        using var process = Process.Start(options) ?? throw new IOException("无法启动预读音频组件。");
        Task<(int Tracks, double Audio, double Video)> metadata = ReadTiming(process.StandardError, token);
        Task<byte[]> audioRead = ReadBounded(process.StandardOutput.BaseStream, (int)(seconds * SampleRate * 2) + 640, token);
        try
        {
            if (cache is not null) await process.StandardInput.BaseStream.WriteAsync(cache, token);
            process.StandardInput.Close();
            byte[] result = await audioRead;
            var times = await metadata;
            await process.WaitForExitAsync(token);
            if (process.ExitCode != 0 || result.Length == 0 || result.Length % 2 != 0)
                throw new InvalidDataException("FFmpeg 没有读出选中音轨的 PCM。");
            if (cache is not null && (times.Tracks != 1 || !double.IsFinite(times.Audio) || !double.IsFinite(times.Video)))
                throw new InvalidDataException("缓存必须包含选中的单条音轨和起始画面。");
            return (result, cache is null ? 0 : times.Audio - times.Video);
        }
        catch (OperationCanceledException) when (!cancellation.IsCancellationRequested)
        { throw new TimeoutException("FFmpeg 预读音频超时。"); }
        finally
        {
            if (!process.HasExited)
            {
                try { process.Kill(); }
                catch (InvalidOperationException) when (process.HasExited) { }
                await process.WaitForExitAsync();
            }
        }
    }

    private static async Task<(int Tracks, double Audio, double Video)> ReadTiming(StreamReader log, CancellationToken token)
    {
        int tracks = 0;
        double audio = double.NaN, video = double.NaN;
        bool mapStarted = false;
        while (await log.ReadLineAsync(token) is { } line)
        {
            if (line.StartsWith("Stream mapping:", StringComparison.Ordinal)) mapStarted = true;
            if (!mapStarted && line.AsSpan().TrimStart().StartsWith("Stream #0:", StringComparison.Ordinal) &&
                line.Contains(": Audio:", StringComparison.Ordinal)) tracks++;
            bool audioLine = line.StartsWith("[Parsed_ashowinfo_", StringComparison.Ordinal);
            bool videoLine = line.StartsWith("[Parsed_showinfo_", StringComparison.Ordinal);
            if ((!audioLine || !double.IsNaN(audio)) && (!videoLine || !double.IsNaN(video))) continue;
            var match = Regex.Match(line, @"\bpts_time:(?<time>[-+0-9.eE]+)");
            if (!match.Success || !double.TryParse(match.Groups["time"].ValueSpan, NumberStyles.Float, CultureInfo.InvariantCulture, out double pts)) continue;
            if (audioLine) audio = pts;
            else video = line.Contains("iskey:1", StringComparison.Ordinal) ? pts : double.PositiveInfinity;
        }
        return (tracks, audio, video);
    }

    private static async Task<byte[]> ReadBounded(Stream source, int limit, CancellationToken token)
    {
        using var bytes = new MemoryStream();
        byte[] buffer = new byte[65536];
        while (true)
        {
            int count = await source.ReadAsync(buffer, token);
            if (count == 0) return bytes.ToArray();
            if (bytes.Length + count > limit) throw new InvalidDataException("预读数据量超过限制。");
            bytes.Write(buffer, 0, count);
        }
    }

    public void Dispose()
    {
        foreach (string handle in jobs.Keys) Cancel(handle);
    }
}
