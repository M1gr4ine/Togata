using System.Runtime.Intrinsics.X86;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text.RegularExpressions;
using System.Threading.Channels;
using BergamotTranslatorSharp;
using NAudio.CoreAudioApi;
using NAudio.Wave;
using Whisper.net;
using Whisper.net.LibraryLoader;
using Whisper.net.Logger;

namespace Togata.Media;

internal sealed record Heard(string Text, string Language, bool Pivot, float Confidence);

internal sealed class LocalAi : IAsyncDisposable
{
    private readonly SemaphoreSlim translate = new(1);
    private readonly SemaphoreSlim decode = new(1);
    private BlockingService? translator;
    private WhisperFactory? model;
    private Task<VulkanSpeech?>? acceleration;
    private readonly CancellationTokenSource stopAcceleration = new();
    internal string Backend { get; private set; } = "cpu";

    public async Task<string[]> Translate(string[] lines, CancellationToken token)
    {
        if (lines.Length is < 1 or > 64 || lines.Any(line => line.Length is < 1 or > 1200 || line.Contains('\0')))
            throw new InvalidDataException("译文请求须含 1 到 64 条有效台词。");
        RequireAvx2();
        await translate.WaitAsync(token);
        try
        {
            string config = Path.Combine(AppContext.BaseDirectory, "translation", "enzh", "config.txt");
            if (!File.Exists(config)) throw new FileNotFoundException("本地英中翻译模型未安装。");
            // Bergamot resolves relative assets at model construction. This sidecar uses absolute paths for its own files.
            if (translator is null)
            {
                string previous = Directory.GetCurrentDirectory();
                try
                {
                    Directory.SetCurrentDirectory(Path.GetDirectoryName(config)!);
                    translator = new BlockingService(Path.GetFileName(config));
                }
                finally { Directory.SetCurrentDirectory(previous); }
            }
            token.ThrowIfCancellationRequested();
            string[] result = translator.Translate(lines).ToArray();
            token.ThrowIfCancellationRequested();
            if (result.Length != lines.Length || result.Any(text => string.IsNullOrWhiteSpace(text)))
                throw new InvalidDataException("英中模型的返回条数或内容不正确。");
            return result;
        }
        finally { translate.Release(); }
    }

    public Task<Heard> Transcribe(byte[] pcm, string language, CancellationToken token)
    {
        if (pcm.Length is < 6400 or > 192_000 || pcm.Length % 2 != 0)
            throw new InvalidDataException("Whisper 需要 0.2 至 6 秒的 16kHz 单声道 PCM。");
        var shorts = MemoryMarshal.Cast<byte, short>(pcm);
        float[] values = new float[shorts.Length];
        for (int i = 0; i < values.Length; i++) values[i] = shorts[i] / 32768f;
        return Recognize(values, Normalize(language), token);
    }

    public async Task<Heard> Recognize(float[] samples, string language, CancellationToken token)
    {
        RequireAvx2();
        await decode.WaitAsync(token);
        try
        {
            acceleration ??= VulkanSpeech.Warm(stopAcceleration.Token);
            if (acceleration.IsCompletedSuccessfully && acceleration.Result is { } gpu)
            {
                try
                {
                    var result = await gpu.Recognize(samples, language, token);
                    Backend = "vulkan";
                    return result;
                }
                catch (Exception e) when (e is IOException or InvalidDataException or OperationCanceledException or InvalidOperationException)
                {
                    gpu.Dispose();
                    acceleration = token.IsCancellationRequested ? null : Task.FromResult<VulkanSpeech?>(null);
                    token.ThrowIfCancellationRequested();
                    Console.Error.WriteLine("Vulkan 听译不可用，已切换到 CPU。");
                }
            }
            Backend = "cpu";
            model ??= OpenModel(RuntimeLibrary.Cpu);
            return await Decode(model, samples, language, token);
        }
        finally { decode.Release(); }
    }

    internal static WhisperFactory OpenModel(RuntimeLibrary backend)
    {
        string path = Path.Combine(AppContext.BaseDirectory, "speech", "ggml-small-q5_1.bin");
        if (!File.Exists(path)) throw new FileNotFoundException("本地 Whisper 模型未安装。");
        RuntimeOptions.ForcedRuntimeLibrary = backend;
        LogProvider.AddLogger((level, message) => Console.Error.Write($"[{level}] {message}"));
        return WhisperFactory.FromPath(path);
    }

    internal static async Task<Heard> Decode(WhisperFactory model, float[] samples, string language, CancellationToken token)
    {
        if (samples.All(sample => Math.Abs(sample) <= .001f)) return new("", language == "auto" ? "en" : language, false, 0);
        WhisperProcessorBuilder builder = model.CreateBuilder()
            .WithThreads(Math.Clamp(Environment.ProcessorCount / 2, 2, 6)).WithAudioContextSize(512)
            .WithNoContext().WithSingleSegment().WithTemperature(0).WithTemperatureInc(0)
            .WithMaxTokensPerSegment(80).WithNoSpeechThreshold(.55f).WithProbabilities();
        string source = language;
        if (source == "auto")
        {
            using var detector = builder.WithLanguage("en").Build();
            var (guess, probability) = detector.DetectLanguageWithProbability(samples);
            source = probability >= .60f && !string.IsNullOrWhiteSpace(guess) ? guess : "en";
        }
        bool pivot = source is not ("en" or "zh");
        builder.WithLanguage(source);
        if (pivot) builder.WithTranslate();
        using var processor = builder.Build();
        var units = new List<string>(2);
        float confidence = 0;
        await foreach (var segment in processor.ProcessAsync(samples, token))
        {
            string words = Regex.Replace(segment.Text, @"\s+", " ").Trim();
            if (segment.Probability < .35f || !float.IsFinite(segment.Probability) || words.Length > 550 ||
                !words.Any(char.IsLetterOrDigit) || Regex.IsMatch(words, @"^(\[.*\]|\(.*\)|subtitles by .*|thank(s| you) for watching[!.]*)$", RegexOptions.IgnoreCase)) continue;
            units.Add(words);
            confidence = Math.Max(confidence, segment.Probability);
        }
        return new(string.Join(' ', units), source, pivot, confidence);
    }

    public static string Normalize(string language)
    {
        string tag = language.Trim().ToLowerInvariant().Split(['-', '_'])[0];
        return tag switch
        {
            "eng" => "en", "zho" or "chi" or "cmn" => "zh", "jpn" => "ja", "kor" => "ko", "rus" => "ru", "bul" => "bg",
            "fre" or "fra" => "fr", "deu" or "ger" => "de", "ita" => "it", "por" => "pt", "spa" => "es",
            "en" or "zh" or "ja" or "ko" or "ru" or "bg" or "fr" or "de" or "it" or "pt" or "es" => tag,
            _ => "auto"
        };
    }

    private static void RequireAvx2()
    {
        if (!Avx2.IsSupported) throw new PlatformNotSupportedException("本地 AI 模型需要支持 AVX2 的 x64 处理器。");
    }

    public async ValueTask DisposeAsync()
    {
        stopAcceleration.Cancel();
        try
        {
            if (acceleration is not null) (await acceleration)?.Dispose();
        }
        finally
        {
            stopAcceleration.Dispose();
            translator?.Dispose();
            model?.Dispose();
            translate.Dispose();
            decode.Dispose();
        }
    }
}

internal sealed class ProcessListening
{
    private const int FrameSamples = 320;
    private const int PauseFrames = 17;
    private const int PreviewFrames = 90;
    private const int FinalFrames = 212;
    private const int LeadFrames = 8;
    private sealed record Utterance(float[] Audio, bool Preview, long End);
    private readonly Channel<Utterance> queue = Channel.CreateBounded<Utterance>(new BoundedChannelOptions(2)
    {
        SingleReader = true, SingleWriter = true, FullMode = BoundedChannelFullMode.DropOldest
    });
    private readonly Queue<float[]> preceding = [];
    private readonly List<float> voiced = new(16000 * 5);
    private readonly float[] frame = new float[FrameSamples];
    private int captured, silence, spoken;
    private float background = .001f;
    private bool previewSent;
    private bool previews = true;

    [SupportedOSPlatform("windows10.0.20348")]
    public async Task Run(int pid, string language, LocalAi ai, Action ready, Action<Heard, bool, long> publish, CancellationToken token)
    {
        using var recorder = await OpenRecorder(pid, token);
        recorder.DataAvailable += (bytes, flags, _, _) => Feed(bytes, (flags & AudioClientBufferFlags.Silent) != 0);
        recorder.RecordingStopped += (_, args) => queue.Writer.TryComplete(args.Exception ?? new IOException("播放器进程音频已停止。"));
        token.ThrowIfCancellationRequested();
        recorder.StartRecording();
        try
        {
            ready();
            string observation = "";
            await foreach (var unit in queue.Reader.ReadAllAsync(token))
            {
                long now = Environment.TickCount64;
                if (now - unit.End > (unit.Preview ? 420 : 2500)) continue;
                var heard = await ai.Recognize(unit.Audio, language, token);
                long duration = Environment.TickCount64 - now;
                if (duration > 950) Volatile.Write(ref previews, false);
                if (duration < 700) Volatile.Write(ref previews, true);
                if (string.IsNullOrWhiteSpace(heard.Text) || unit.Preview &&
                    (queue.Reader.TryPeek(out _) || heard.Confidence < .65f || heard.Text.Count(char.IsLetterOrDigit) < 4)) continue;
                if (!unit.Preview && language == "auto" && heard.Confidence >= .60f && unit.Audio.Length >= 16000)
                {
                    if (observation == heard.Language) language = heard.Language;
                    observation = heard.Language;
                }
                publish(heard, unit.Preview, unit.End);
            }
        }
        finally { recorder.StopRecording(); }
    }

    [SupportedOSPlatform("windows10.0.20348")]
    private static async Task<WasapiRecorder> OpenRecorder(int pid, CancellationToken token)
    {
        var activation = new WasapiRecorderBuilder()
            .WithProcessLoopback(checked((uint)pid), ProcessLoopbackMode.IncludeTargetProcessTree)
            .WithFormat(new WaveFormat(16000, 16, 1)).BuildAsync();
        try { return await activation.WaitAsync(TimeSpan.FromSeconds(8), token); }
        catch (Exception e) when (e is TimeoutException or OperationCanceledException)
        {
            // WASAPI activation has no cancellation API. Release a recorder returned after the request is gone.
            _ = activation.ContinueWith(task =>
            {
                if (task.IsCompletedSuccessfully) task.Result.Dispose();
                else if (task.Exception is { } failure) Console.Error.WriteLine($"音频捕获后台激活结束：{failure.GetBaseException().GetType().Name}");
            }, TaskScheduler.Default);
            if (e is TimeoutException) throw new TimeoutException("播放器进程音频启动超时。", e);
            throw;
        }
    }

    private void Feed(ReadOnlySpan<byte> bytes, bool quiet)
    {
        foreach (short value in MemoryMarshal.Cast<byte, short>(bytes))
        {
            frame[captured++] = quiet ? 0 : value / 32768f;
            if (captured != FrameSamples) continue;
            captured = 0;
            AnalyzeFrame();
        }
    }

    private void AnalyzeFrame()
    {
        float energy = 0;
        foreach (float sample in frame) energy += sample * sample;
        float rms = MathF.Sqrt(energy / frame.Length);
        bool active = rms > Math.Max(.0055f, 3.6f * background);
        if (voiced.Count == 0 && !active)
        {
            background = .95f * background + .05f * rms;
            if (preceding.Count == LeadFrames) preceding.Dequeue();
            preceding.Enqueue(frame.ToArray());
            return;
        }

        if (voiced.Count == 0)
        {
            while (preceding.TryDequeue(out var pre)) voiced.AddRange(pre);
        }
        voiced.AddRange(frame);
        if (active) { spoken++; silence = 0; }
        else silence++;
        int frames = voiced.Count / FrameSamples;
        if (silence >= PauseFrames || frames >= FinalFrames)
        {
            if (spoken >= 8 && voiced.Count >= 3200)
                queue.Writer.TryWrite(new(voiced.ToArray(), false, Environment.TickCount64));
            voiced.Clear();
            spoken = silence = 0;
            previewSent = false;
        }
        else if (!previewSent && frames >= PreviewFrames && spoken >= 20 && Volatile.Read(ref previews) && !queue.Reader.TryPeek(out _))
        {
            previewSent = true;
            queue.Writer.TryWrite(new(voiced.ToArray(), true, Environment.TickCount64));
        }
    }
}
