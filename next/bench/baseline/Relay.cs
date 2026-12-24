using System.Diagnostics;
using System.Text;
using System.Text.Json;

sealed class Relay : IAsyncDisposable
{
    private readonly Process worker;
    private readonly string url;
    private readonly Dictionary<int, JsonElement> replies = [];
    private int sequence;

    public Relay(string exe, string source)
    {
        url = source;
        worker = Process.Start(new ProcessStartInfo(exe)
        {
            ArgumentList = { "--fixture-range", url },
            CreateNoWindow = true, UseShellExecute = false,
            RedirectStandardOutput = true, RedirectStandardInput = true,
            StandardInputEncoding = new UTF8Encoding(false), StandardOutputEncoding = Encoding.UTF8
        }) ?? throw new InvalidOperationException("Rust relay did not start");
    }

    public int Send(string op, int request = 0, string? stream = null)
    {
        var id = ++sequence;
        worker.StandardInput.WriteLine(JsonSerializer.Serialize(new {
            id, op, url, kind = "file", target = 0, mode = "system", request, stream
        }));
        return id;
    }

    // A hover may finish before, after, or during open. Associate replies by ID.
    public async Task<JsonElement> Receive(int id, string? allowedError = null)
    {
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        JsonElement message;
        while (!replies.Remove(id, out message))
        {
            string line = await worker.StandardOutput.ReadLineAsync(deadline.Token)
                ?? throw new EndOfStreamException("Relay quit before reply");
            var reply = JsonSerializer.Deserialize<JsonElement>(line);
            if (!reply.TryGetProperty("id", out var key)) throw new InvalidDataException(line);
            replies.Add(key.GetInt32(), reply);
        }
        if (message.TryGetProperty("result", out var result)) return result;
        if (message.GetProperty("code").GetString() == allowedError) return default;
        throw new InvalidDataException(message.ToString());
    }

    public async ValueTask DisposeAsync()
    {
        using (worker)
        {
            worker.StandardInput.Close();
            using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            try { await worker.WaitForExitAsync(deadline.Token); }
            catch (OperationCanceledException) { worker.Kill(); throw; }
            if (worker.ExitCode != 0) throw new InvalidOperationException($"Relay exit code {worker.ExitCode}");
        }
    }
}
