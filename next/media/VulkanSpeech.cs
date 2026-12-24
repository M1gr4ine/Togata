using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Whisper.net.LibraryLoader;

namespace Togata.Media;

internal sealed class VulkanSpeech(Process worker) : IDisposable
{
    private static readonly UTF8Encoding Utf8 = new(false, true);
    private sealed record Packet(string Language, byte[] Audio);

    public static async Task<VulkanSpeech?> Warm(CancellationToken stop)
    {
        if (Environment.GetEnvironmentVariable("TOGATA_SPEECH_CPU") == "1" ||
            !File.Exists(Path.Combine(Environment.SystemDirectory, "vulkan-1.dll")) ||
            !File.Exists(Path.Combine(AppContext.BaseDirectory, "runtimes", "vulkan", "win-x64", "ggml-vulkan-whisper.dll"))) return null;
        VulkanSpeech? instance = null;
        try
        {
            string executable = Environment.ProcessPath!;
            var options = new ProcessStartInfo(executable)
            {
                UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = AppContext.BaseDirectory,
                RedirectStandardInput = true, RedirectStandardOutput = true,
                StandardInputEncoding = Utf8, StandardOutputEncoding = Utf8
            };
            if (Path.GetFileNameWithoutExtension(executable) == "dotnet") options.ArgumentList.Add(typeof(VulkanSpeech).Assembly.Location);
            options.ArgumentList.Add("--vulkan");
            instance = new VulkanSpeech(Process.Start(options) ?? throw new IOException("没有启动 Vulkan 解码进程。"));
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop);
            timeout.CancelAfter(TimeSpan.FromSeconds(35));
            if (await instance.workerOutput.ReadLineAsync(timeout.Token) != "ready") throw new IOException("Vulkan 解码进程未就绪。");
            return instance;
        }
        catch (Exception e) when (e is IOException or InvalidOperationException or OperationCanceledException or System.ComponentModel.Win32Exception)
        {
            instance?.Dispose();
            if (!stop.IsCancellationRequested) Console.Error.WriteLine($"Vulkan 预热失败，继续使用 CPU：{e.GetType().Name}");
            return null;
        }
    }

    private readonly StreamReader workerOutput = worker.StandardOutput;

    public async Task<Heard> Recognize(float[] samples, string language, CancellationToken token)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(12));
        byte[] audio = MemoryMarshal.AsBytes(samples.AsSpan()).ToArray();
        string request = JsonSerializer.Serialize(new Packet(language, audio));
        await worker.StandardInput.WriteLineAsync(request.AsMemory(), deadline.Token);
        await worker.StandardInput.FlushAsync(deadline.Token);
        string? answer = await workerOutput.ReadLineAsync(deadline.Token);
        if (answer is null || answer.Length > 6000) throw new IOException("Vulkan 解码进程返回异常。");
        try
        {
            return JsonSerializer.Deserialize<Heard>(answer) ?? throw new IOException("Vulkan 解码结果为空。");
        }
        catch (JsonException e) { throw new IOException("Vulkan 解码进程返回异常。", e); }
    }

    public void Dispose()
    {
        try { if (!worker.HasExited) worker.Kill(); }
        catch (InvalidOperationException) { }
        catch (System.ComponentModel.Win32Exception e) { Console.Error.WriteLine($"Vulkan 解码进程退出失败：{e.NativeErrorCode}"); }
        finally { worker.Dispose(); }
    }

    public static async Task<int> Serve()
    {
        if (!Console.IsInputRedirected || !Console.IsOutputRedirected) return 2;
        using var output = new StreamWriter(Console.OpenStandardOutput(), Utf8) { AutoFlush = true };
        using var input = new StreamReader(Console.OpenStandardInput(), Utf8, false);
        Console.SetOut(TextWriter.Null);
        try
        {
            using var model = LocalAi.OpenModel(RuntimeLibrary.Vulkan);
            // Trigger driver compilation once inside the replaceable worker.
            using (var warmup = model.CreateBuilder().WithLanguage("en").WithAudioContextSize(512).Build())
                warmup.Process(new float[16000]);
            await output.WriteLineAsync("ready");
            while (await input.ReadLineAsync() is { Length: > 0 and < 600000 } request)
            {
                var packet = JsonSerializer.Deserialize<Packet>(request);
                if (packet is null || packet.Audio.Length is < 12800 or > 384000 || packet.Audio.Length % 4 != 0) return 3;
                float[] samples = MemoryMarshal.Cast<byte, float>(packet.Audio).ToArray();
                var result = await LocalAi.Decode(model, samples, LocalAi.Normalize(packet.Language), CancellationToken.None);
                await output.WriteLineAsync(JsonSerializer.Serialize(result));
            }
            return 0;
        }
        catch (Exception e)
        {
            Console.Error.WriteLine($"Vulkan 听译进程退出：{e.GetType().Name}");
            return 4;
        }
    }
}
