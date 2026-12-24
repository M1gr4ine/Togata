using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Togata.Media;

internal static class Program
{
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);
    private static readonly UTF8Encoding Utf8 = new(false, true);

    public static async Task<int> Main(string[] args)
    {
        if (args is ["--self-test"]) return await MediaChecks.Run();
        if (args is ["--vulkan"]) return await VulkanSpeech.Serve();
        if (args.Length != 0 || !Console.IsInputRedirected || !Console.IsOutputRedirected) return 2;
        using var outgoing = new StreamWriter(Console.OpenStandardOutput(), Utf8) { AutoFlush = true };
        using var incoming = new StreamReader(Console.OpenStandardInput(), Utf8, false);
        Console.SetOut(TextWriter.Null);
        var session = new Session(outgoing);
        return await session.Run(incoming);
    }

    private sealed class Session
    {
        private const int MaximumRequest = 12_000_000;
        private readonly CancellationTokenSource lifetime = new();
        private readonly ConcurrentDictionary<int, Work> inFlight = new();
        private readonly ConcurrentDictionary<string, TorrentTransfer> torrents = new();
        private readonly RecentTorrents cache = new();
        private readonly LocalAi ai = new();
        private readonly PreparedAudio prepared;
        private readonly StreamWriter output;
        private readonly SemaphoreSlim listenGate = new(1);
        private (CancellationTokenSource Stop, Task Worker)? listening;
        private readonly object outputGate = new();

        public Session(StreamWriter output)
        {
            this.output = output;
            prepared = new(ai, lifetime.Token);
        }

        private sealed class Work(CancellationToken parent) : IDisposable
        {
            private readonly CancellationTokenSource cancel = CancellationTokenSource.CreateLinkedTokenSource(parent);
            private bool disposed;
            public CancellationToken Token => cancel.Token;
            public TaskCompletionSource Done { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
            public void Cancel() { lock (cancel) { if (!disposed) cancel.Cancel(); } }
            public void Dispose() { lock (cancel) { disposed = true; cancel.Dispose(); } }
        }

        public async Task<int> Run(StreamReader incoming)
        {
            try
            {
                while (await incoming.ReadLineAsync() is { } line)
                {
                    if (line.Length > MaximumRequest)
                    {
                        Write(new { id = 0, error = "媒体请求超过大小上限。" });
                        continue;
                    }
                    int id = 0;
                    try
                    {
                        using var document = JsonDocument.Parse(line);
                        var request = document.RootElement;
                        id = request.GetProperty("id").GetInt32();
                        string operation = RequiredText(request, "op");
                        if (operation == "shutdown")
                        {
                            Write(new { id, result = new { } });
                            break;
                        }
                        if (operation == "cancel")
                        {
                            if (inFlight.TryGetValue(request.GetProperty("request").GetInt32(), out var target)) target.Cancel();
                            Write(new { id, result = new { } });
                            continue;
                        }
                        if (inFlight.Count >= 32)
                        {
                            Write(new { id, error = "并发媒体请求过多。" });
                            continue;
                        }
                        var work = new Work(lifetime.Token);
                        if (!inFlight.TryAdd(id, work))
                        {
                            work.Dispose();
                            Write(new { id, error = "请求编号已在处理中。" });
                            continue;
                        }
                        var clone = request.Clone();
                        _ = Task.Run(() => Dispatch(id, operation, clone, work));
                    }
                    catch (Exception e) when (e is JsonException or FormatException or KeyNotFoundException or InvalidOperationException or InvalidDataException)
                    {
                        Write(new { id, error = "媒体请求格式不正确。" });
                    }
                }
                return 0;
            }
            catch (IOException)
            {
                return 3;
            }
            finally
            {
                lifetime.Cancel();
                await Task.WhenAll(inFlight.Values.Select(job => job.Done.Task));
                await StopListening();
                await Task.WhenAll(torrents.Values.Select(CloseOnExit));
                prepared.Dispose();
                cache.Dispose();
                await ai.DisposeAsync();
                listenGate.Dispose();
                lifetime.Dispose();
            }
        }

        private async Task Dispatch(int id, string operation, JsonElement request, Work work)
        {
            try
            {
                object result = await Execute(id, operation, request, work.Token);
                Write(new { id, result });
            }
            catch (Exception e)
            {
                if (e is not OperationCanceledException) Console.Error.WriteLine($"{operation}: {e.GetType().Name}");
                try { Write(new { id, error = Error(e) }); }
                catch (IOException) { } // The parent closed its output pipe while a request was running.
            }
            finally
            {
                inFlight.TryRemove(id, out _);
                work.Dispose();
                work.Done.TrySetResult();
            }
        }

        private async Task<object> Execute(int id, string operation, JsonElement request, CancellationToken token)
        {
            token.ThrowIfCancellationRequested();
            switch (operation)
            {
                case "btOpen":
                {
                    byte[]? metadata = request.TryGetProperty("metadata", out var raw) ? raw.GetBytesFromBase64() : null;
                    if (metadata is { Length: > 2 << 20 or 0 }) throw new InvalidDataException("预取种子清单超出 2 MiB 上限或为空。");
                    if (torrents.Count >= 8) throw new InvalidOperationException("BT 同时播放的会话过多。");
                    var transfer = await TorrentTransfer.Open(RequiredText(request, "input"), RequiredText(request, "folder"),
                        request.TryGetProperty("probe", out var probe) && probe.GetBoolean(),
                        request.TryGetProperty("directory", out var directory) && directory.GetBoolean(), metadata, cache,
                        status => Write(new
                        {
                            @event = "btProgress", request = id, status.Stage, status.Peers, status.Discovered, status.Handshakes,
                            status.Received, status.Rate, status.PieceBytes, status.WaitSeconds, status.Uploaded, status.VerifiedPieces
                        }), token);
                    string handle = Convert.ToHexString(RandomNumberGenerator.GetBytes(16));
                    torrents[handle] = transfer;
                    return new { stream = handle, transfer.Url, transfer.Name, transfer.Bytes };
                }
                case "btStats": return Stream(request).Stats();
                case "btKeep": Stream(request).Keep(); return new { };
                case "btSeekArm": return new { ticket = Stream(request).CaptureRead() };
                case "btSeek": return new { interrupted = Stream(request).InterruptRead(request.GetProperty("ticket").GetInt64()) };
                case "btClose":
                {
                    if (torrents.TryRemove(RequiredText(request, "stream"), out var torrent)) await torrent.DisposeAsync();
                    return new { };
                }
                case "translate":
                {
                    string[] lines = request.GetProperty("lines").EnumerateArray()
                        .Select(line => line.GetString() ?? throw new InvalidDataException("台词须是文字。")).ToArray();
                    return new { lines = await ai.Translate(lines, token) };
                }
                case "transcribe":
                {
                    byte[] pcm = request.GetProperty("pcm").GetBytesFromBase64();
                    return await ai.Transcribe(pcm, RequiredText(request, "language"), token);
                }
                case "prepareAudio": return prepared.Prepare(
                    request.TryGetProperty("file", out var local) ? local.GetString() : null,
                    request.GetProperty("start").GetDouble(), request.GetProperty("seconds").GetDouble(),
                    request.GetProperty("audio").GetInt32(), RequiredText(request, "language"),
                    request.TryGetProperty("format", out var format) ? format.GetString() ?? "mkv" : "mkv");
                case "readAudio": return await prepared.Read(RequiredText(request, "job"),
                    request.TryGetProperty("anchor", out var anchor) ? anchor.GetDouble() : null, token);
                case "cancelAudio": prepared.Cancel(RequiredText(request, "job")); return new { };
                case "listen":
                {
                    if (!OperatingSystem.IsWindowsVersionAtLeast(10, 0, 20348))
                        throw new PlatformNotSupportedException("实时听译需要 Windows 版本 20348 或更新版本。");
                    int pid = request.GetProperty("pid").GetInt32();
                    if (pid <= 0) throw new InvalidDataException("播放器进程号无效。");
                    using (var process = System.Diagnostics.Process.GetProcessById(pid))
                        if (process.HasExited) throw new InvalidDataException("播放器进程已退出。");
                    await StartListening(id, pid, LocalAi.Normalize(RequiredText(request, "language")), token);
                    return new { };
                }
                case "stopListen": await StopListening(); return new { };
                default: throw new InvalidDataException("不支持的媒体操作。");
            }
        }

        private TorrentTransfer Stream(JsonElement request) => torrents.TryGetValue(RequiredText(request, "stream"), out var torrent) ?
            torrent : throw new InvalidDataException("该 BT 播放会话已关闭。");

        [System.Runtime.Versioning.SupportedOSPlatform("windows10.0.20348")]
        private async Task StartListening(int id, int pid, string language, CancellationToken startup)
        {
            await listenGate.WaitAsync(startup);
            try
            {
                await ClearListener();
                var stop = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
                var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                var worker = Task.Run(async () =>
                {
                    try
                    {
                        await new ProcessListening().Run(pid, language, ai, () => started.TrySetResult(), (heard, preview, end) =>
                        {
                            if (!stop.IsCancellationRequested) Write(new
                            {
                                @event = "speech", request = id, heard.Text, heard.Language, heard.Pivot, heard.Confidence,
                                partial = preview, endMilliseconds = end, backend = ai.Backend
                            });
                        }, stop.Token);
                    }
                    catch (OperationCanceledException) when (stop.IsCancellationRequested) { started.TrySetCanceled(); }
                    catch (Exception e)
                    {
                        if (!started.TrySetException(e) && !stop.IsCancellationRequested)
                            Write(new { @event = "speechError", request = id, error = Error(e) });
                    }
                });
                listening = (stop, worker);
                try { await started.Task.WaitAsync(startup); }
                catch
                {
                    await ClearListener();
                    throw;
                }
            }
            finally { listenGate.Release(); }
        }

        private async Task ClearListener()
        {
            if (listening is not { } active) return;
            listening = null;
            using (active.Stop)
            {
                active.Stop.Cancel();
                await active.Worker;
            }
        }

        private async Task StopListening()
        {
            await listenGate.WaitAsync();
            try { await ClearListener(); }
            finally { listenGate.Release(); }
        }

        private static async Task CloseOnExit(TorrentTransfer transfer)
        {
            try { await transfer.DisposeAsync(); }
            catch (Exception error) { Console.Error.WriteLine($"退出时清理 BT 失败：{error.GetType().Name}"); }
        }

        private void Write<T>(T value)
        {
            string json = JsonSerializer.Serialize(value, Json);
            lock (outputGate) output.WriteLine(json);
        }
    }

    private static string RequiredText(JsonElement request, string property) => request.GetProperty(property).GetString() is { Length: > 0 } text ?
        text : throw new InvalidDataException("媒体请求缺少必填文字。");

    private static string Error(Exception error) => error switch
    {
        OperationCanceledException => "媒体请求已取消。",
        ScanRejected or TimeoutException or InvalidDataException or PlatformNotSupportedException when HasChinese(error.Message) => error.Message,
        IOException or InvalidOperationException when HasChinese(error.Message) => error.Message,
        FormatException or KeyNotFoundException or JsonException or ArgumentException => "媒体请求或输入数据格式不正确。",
        System.Runtime.InteropServices.COMException => "播放器进程音频捕获初始化失败。",
        _ => "媒体组件未能处理该请求。"
    };

    private static bool HasChinese(string text) => text.Any(c => c is >= '\u4e00' and <= '\u9fff');
}
