using MonoTorrent;
using MonoTorrent.Client;
using MonoTorrent.Dht;

namespace Togata.Media;

internal sealed class RecentTorrents : IDisposable
{
    internal sealed record Entry(byte[] Metadata, PeerInfo[] Peers, long Until);
    private readonly Dictionary<InfoHashes, Entry> items = [];
    private Timer? expiration;
    public DhtReuse Dht { get; } = new();

    public Entry? Find(InfoHashes identity)
    {
        lock (items)
            return items.TryGetValue(identity, out var entry) && entry.Until > Environment.TickCount64 ? entry : null;
    }

    public void Remember(InfoHashes identity, byte[] metadata, PeerInfo[] peers)
    {
        lock (items)
        {
            items[identity] = new(metadata, peers, Environment.TickCount64 + 600_000);
            if (items.Count > 8) items.Remove(items.MinBy(item => item.Value.Until).Key);
            expiration ??= new Timer(_ => RemoveExpired());
            ScheduleExpiration();
        }
    }

    private void RemoveExpired()
    {
        lock (items)
        {
            long now = Environment.TickCount64;
            foreach (var expired in items.Where(item => item.Value.Until <= now).Select(item => item.Key).ToArray()) items.Remove(expired);
            ScheduleExpiration();
        }
    }

    private void ScheduleExpiration()
    {
        long due = items.Count == 0 ? Timeout.Infinite : Math.Max(1, items.Values.Min(entry => entry.Until) - Environment.TickCount64);
        expiration?.Change(due, Timeout.Infinite);
    }

    public void Dispose()
    {
        lock (items)
        {
            expiration?.Dispose();
            expiration = null;
            items.Clear();
        }
        Dht.Dispose();
    }
}

internal sealed record BtState(string Stage, int Peers, int Discovered, int Handshakes, long Received, long Rate, long Payload,
    int PieceBytes, double WaitSeconds, long Uploaded, int VerifiedPieces, bool ProbeLimit, string? Failure);

internal sealed class TorrentTransfer : IAsyncDisposable
{
    private readonly string working;
    private readonly bool probe;
    private readonly RecentTorrents recent;
    private readonly Action<BtState> progress;
    private readonly long createdAt = Environment.TickCount64;
    private readonly CancellationTokenSource abort = new();
    private readonly SemaphoreSlim reader = new(1, 1);
    private readonly object closeGate = new();
    private readonly object peerGate = new();
    private readonly Queue<Uri> known = [];
    private ClientEngine? engine;
    private TorrentManager? manager;
    private MediaSafety? scanner;
    private ITorrentManagerFile? chosen;
    private Stream? input;
    private RangeEndpoint? endpoint;
    private PeerQuota? quota;
    private IDhtEngine? dht;
    private Task? closing;
    private byte[]? metadata;
    private InfoHashes? identity;
    private string stage = "start";
    private string? failure;
    private int retain;
    private int opened;
    private int discovered, handshakes, verified;
    private long waitingAt;
    private long lastProgress;
    private readonly bool offline;
    private readonly PeerInfo? localFixture;
    public string Url => endpoint!.Url;
    public string Name => chosen!.Path;
    public long Bytes => chosen!.Length;

    private TorrentTransfer(string folder, bool probe, RecentTorrents recent, Action<BtState> progress, PeerInfo? localFixture)
    {
        working = Path.Combine(Path.GetFullPath(folder, AppContext.BaseDirectory), "media-" + Guid.NewGuid().ToString("N"));
        this.probe = probe;
        this.recent = recent;
        this.progress = progress;
        this.localFixture = localFixture;
        offline = localFixture is not null;
    }

    public static async Task<TorrentTransfer> Open(string link, string folder, bool probe, bool directory,
        byte[]? preflight, RecentTorrents recent, Action<BtState> progress, CancellationToken token, PeerInfo? localFixture = null)
    {
        var transfer = new TorrentTransfer(folder, probe, recent, progress, localFixture);
        using var startup = CancellationTokenSource.CreateLinkedTokenSource(token, transfer.abort.Token);
        startup.CancelAfter(TimeSpan.FromSeconds(probe ? 60 : 90));
        try
        {
            await transfer.Start(link, directory, preflight, startup.Token);
            startup.Token.ThrowIfCancellationRequested();
            Volatile.Write(ref transfer.opened, 1);
            if (transfer.abort.IsCancellationRequested)
                throw new OperationCanceledException(transfer.abort.Token);
            return transfer;
        }
        catch (Exception error)
        {
            string? terminal = transfer.failure;
            string phase = transfer.stage;
            try { await transfer.DisposeAsync(); }
            catch (Exception cleanup) { Console.Error.WriteLine($"BT 清理失败：{cleanup.GetType().Name}"); }
            if (terminal is not null) throw new IOException(terminal, error);
            if (error is OperationCanceledException && !token.IsCancellationRequested)
                throw new TimeoutException(phase == "metadata" ? "BT 种子清单读取超时。" : "等不到已校验的 BT 正片片头。", error);
            throw;
        }
    }

    private async Task Start(string link, bool directory, byte[]? preflight, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        scanner = new MediaSafety();
        Directory.CreateDirectory(working);
        var defaultFactories = Factories.Default;
        var custom = defaultFactories.WithPieceWriterCreator(files => new CheckedStorage(defaultFactories.CreatePieceWriter(files), scanner,
            file => ReferenceEquals(Volatile.Read(ref chosen), file), () => Fail("系统防护拒绝了 BT 分片。")));
        if (!probe) custom = custom.WithStreamingPieceRequesterCreator(() => new SeekScheduler(() => Volatile.Read(ref chosen)));
        if (!offline) custom = recent.Dht.Attach(custom, created => dht = created);
        if (probe)
        {
            quota = new PeerQuota(64 << 20, () => Fail("BT 探测流量已达 64 MiB 上限。"));
            custom = quota.Attach(custom);
        }
        var configuration = new EngineSettingsBuilder
        {
            CacheDirectory = Path.Combine(working, "engine"),
            AllowPortForwarding = false,
            AllowLocalPeerDiscovery = false,
            AutoSaveLoadDhtCache = false,
            AutoSaveLoadFastResume = false,
            AutoSaveLoadMagnetLinkMetadata = false,
            MaximumConnections = probe ? 32 : 128,
            MaximumHalfOpenConnections = probe ? 16 : 48,
            MaximumDownloadRate = probe ? 6 << 20 : 0,
            MaximumUploadRate = probe ? 1024 : 128 << 10,
            ConnectionTimeout = TimeSpan.FromSeconds(7),
            StaleRequestTimeout = TimeSpan.FromSeconds(20)
        };
        if (offline)
        {
            configuration.DhtEndPoint = null;
            configuration.ListenEndPoints = [];
        }
        engine = new ClientEngine(configuration.ToSettings(), custom);
        var settings = new TorrentSettingsBuilder { AllowDht = !offline, AllowPeerExchange = !offline };
        if (probe) settings.UploadSlots = 1;

        MagnetLink? magnet = null;
        RecentTorrents.Entry? warmed = null;
        if (link.StartsWith("magnet:?", StringComparison.OrdinalIgnoreCase))
        {
            magnet = Manifest.Magnet(link, directory);
            identity = magnet.InfoHashes;
            warmed = recent.Find(identity);
            stage = "metadata";
            Emit();
            metadata = preflight ?? warmed?.Metadata ?? await ReadMetadata(magnet, token);
        }
        else
        {
            string path = Path.GetFullPath(link, AppContext.BaseDirectory);
            if (link.StartsWith("\\\\", StringComparison.Ordinal) || !Path.GetExtension(path).Equals(".torrent", StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("请选择本机 .torrent 文件或磁力链接。");
            using FileStream file = new(path, FileMode.Open, FileAccess.Read, FileShare.Read, 65536, FileOptions.Asynchronous);
            if (file.Length is < 1 or > Manifest.MaximumBytes) throw new InvalidDataException("本机种子大小超出限制。");
            metadata = new byte[(int)file.Length];
            await file.ReadExactlyAsync(metadata, token);
        }

        stage = "manifest";
        Emit();
        token.ThrowIfCancellationRequested();
        scanner.Inspect(metadata, "metadata.torrent");
        var manifest = Manifest.Read(metadata, magnet);
        var active = await engine.AddStreamingAsync(manifest.Torrent, Path.Combine(working, "video"), settings.ToSettings());
        manager = active;
        var film = active.Files.Single(file => file.Path == manifest.Video);
        Volatile.Write(ref chosen, film);
        foreach (var file in active.Files)
        {
            token.ThrowIfCancellationRequested();
            await active.SetFilePriorityAsync(file, ReferenceEquals(film, file) ? Priority.Highest : Priority.DoNotDownload);
        }
        active.PeersFound += (_, args) => Interlocked.Add(ref discovered, args.NewPeers);
        active.PeerConnected += (_, _) => Interlocked.Increment(ref handshakes);
        active.PieceHashed += (_, args) => { if (args.HashPassed) Interlocked.Increment(ref verified); };
        if (identity is not null && metadata.Length <= 2 << 20)
            active.PeerDisconnected += (_, args) =>
            {
                var peer = args.Peer;
                if (peer.ConnectionDirection != Direction.Outgoing || peer.PiecesReceived <= 0) return;
                lock (peerGate)
                {
                    if (known.Count == 6) known.Dequeue();
                    known.Enqueue(peer.Uri);
                }
            };

        stage = "video";
        Emit();
        await active.StartAsync();
        if (localFixture is not null) await active.AddPeerAsync(localFixture);
        if (warmed is not null && warmed.Peers.Length > 0) await active.AddPeersAsync(warmed.Peers);
        input = await active.StreamProvider!.CreateStreamAsync(film, false, token);
        byte[] header = new byte[(int)Math.Min(film.Length, 8192)];
        await WithProgress(async () =>
        {
            for (int filled = 0; filled < header.Length;)
            {
                int count = await Read(filled, header.AsMemory(filled), token);
                if (count == 0) throw new InvalidDataException("无法读取视频片头。");
                filled += count;
            }
            return true;
        }, token);
        MediaSafety.CheckContainer(film.Path, header);
        stage = "decode";
        endpoint = new RangeEndpoint(film.Length, Read);
        if (probe) _ = FinishProbe();
    }

    private async Task FinishProbe()
    {
        // A probe's deadline keeps running after the player receives its URL.
        CancellationToken token = abort.Token;
        try
        {
            await Task.Delay(TimeSpan.FromMilliseconds(Math.Max(0, 60_000 - (Environment.TickCount64 - createdAt))), token);
            Fail("BT 探测已到时间上限。");
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }

    private Task<byte[]> ReadMetadata(MagnetLink magnet, CancellationToken token) => WithProgress(async () =>
    {
        if (offline) throw new InvalidDataException("离线模式需要种子清单。");
        var bytes = await engine!.DownloadMetadataAsync(magnet, token);
        if (bytes.Length is < 1 or > Manifest.MaximumBytes) throw new InvalidDataException("获取的种子清单大小异常。");
        return bytes.ToArray();
    }, token);

    private async Task<T> WithProgress<T>(Func<Task<T>> work, CancellationToken token)
    {
        Task<T> task = work();
        while (!task.IsCompleted)
        {
            if (await Task.WhenAny(task, Task.Delay(500, token)) == task) break;
            if (token.IsCancellationRequested) break;
            Emit();
        }
        return await task;
    }

    private void Emit()
    {
        long now = Environment.TickCount64;
        if (now - lastProgress < 150) return;
        lastProgress = now;
        progress(Stats());
    }

    private async ValueTask<int> Read(long start, Memory<byte> destination, CancellationToken token)
    {
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, abort.Token);
        await reader.WaitAsync(linked.Token);
        try
        {
            var stream = input!;
            var active = manager!;
            var file = chosen!;
            if (stream.Position != start) stream.Seek(start, SeekOrigin.Begin);
            int length = Math.Min(destination.Length, 256 << 10);
            int pieceBytes = active.Torrent!.PieceLength;
            long absolute = file.OffsetInTorrent + start;
            int index = (int)(absolute / pieceBytes);
            int untilNext = pieceBytes - (int)(absolute % pieceBytes);
            bool nextMissing = start + untilNext < file.Length && length >= untilNext && !active.Bitfield[index + 1];
            if (nextMissing && untilNext > 1) length = untilNext - 1;
            if (!active.Bitfield[index] || nextMissing && untilNext == 1)
                Interlocked.Exchange(ref waitingAt, Environment.TickCount64);
            int bytes = await stream.ReadAsync(destination[..length], linked.Token);
            scanner!.Inspect(destination.Span[..bytes], file.Path);
            linked.Token.ThrowIfCancellationRequested();
            return bytes;
        }
        catch (ScanRejected)
        {
            Fail("系统防护拒绝将 BT 数据送给解码器。");
            throw;
        }
        finally
        {
            Interlocked.Exchange(ref waitingAt, 0);
            reader.Release();
        }
    }

    public BtState Stats()
    {
        var managerSnapshot = manager;
        var monitor = managerSnapshot?.Monitor;
        long since = Interlocked.Read(ref waitingAt);
        return new(stage, managerSnapshot?.OpenConnections ?? 0, Volatile.Read(ref discovered), Volatile.Read(ref handshakes),
            quota?.Received ?? (monitor?.DataBytesReceived + monitor?.ProtocolBytesReceived ?? 0), monitor?.DownloadRate ?? 0,
            monitor?.DataBytesReceived ?? 0,
            managerSnapshot?.Torrent?.PieceLength ?? 0, since > 0 ? (Environment.TickCount64 - since) / 1000.0 : 0,
            quota?.Sent ?? (monitor?.DataBytesSent + monitor?.ProtocolBytesSent ?? 0), Volatile.Read(ref verified),
            quota?.Exhausted == true, failure ?? (managerSnapshot?.Error is null ? null : "BT 存储失败。"));
    }

    private void Fail(string reason)
    {
        if (Interlocked.CompareExchange(ref failure, reason, null) is not null) return;
        abort.Cancel();
        if (Volatile.Read(ref opened) == 1) _ = CloseAfterFailure();
    }

    private async Task CloseAfterFailure()
    {
        try { await DisposeAsync(); }
        catch (Exception e) { Console.Error.WriteLine($"BT 清理失败：{e.GetType().Name}"); }
    }

    public void Keep() => Interlocked.Exchange(ref retain, 1);

    public long? CaptureRead() => endpoint!.CaptureRead();

    public bool InterruptRead(long ticket) => endpoint!.InterruptRead(ticket);

    public ValueTask DisposeAsync()
    {
        lock (closeGate) return new(closing ??= Task.Run(Close));
    }

    private async Task Close()
    {
        abort.Cancel();
        try
        {
            try { if (endpoint is not null) await endpoint.DisposeAsync(); }
            finally
            {
                input?.Dispose();
                if (manager is { } active)
                {
                    try
                    {
                        if (Volatile.Read(ref retain) == 1 && failure is null) await Remember(active);
                    }
                    catch (Exception e) when (e is IOException or InvalidOperationException or TimeoutException)
                    { Console.Error.WriteLine($"BT 启动信息未能复用：{e.GetType().Name}"); }
                    finally { await active.StopAsync(TimeSpan.FromSeconds(2)); }
                }
            }
        }
        finally
        {
            try { engine?.Dispose(); }
            finally
            {
                scanner?.Dispose();
                quota?.Dispose();
                reader.Dispose();
                abort.Dispose();
                for (int attempt = 0; Directory.Exists(working); attempt++)
                {
                    try { Directory.Delete(working, true); break; }
                    catch (IOException) when (attempt < 3) { await Task.Delay(80 << attempt); }
                    catch (UnauthorizedAccessException) when (attempt < 3) { await Task.Delay(80 << attempt); }
                }
            }
        }
    }

    private async Task Remember(TorrentManager active)
    {
        if (identity is not null && metadata is { Length: <= 2 << 20 })
        {
            Uri[] previous;
            lock (peerGate) previous = known.Reverse().ToArray();
            var peers = await active.GetPeersAsync().WaitAsync(TimeSpan.FromMilliseconds(300));
            var proven = peers.Where(p => p.ConnectionDirection == Direction.Outgoing && p.PiecesReceived > 0)
                .OrderByDescending(p => p.Monitor.DataBytesReceived).Select(p => p.Uri).Concat(previous).Distinct().Take(6);
            recent.Remember(identity, metadata, proven.Select(uri => new PeerInfo(uri)).ToArray());
        }
        if (dht is not null) await recent.Dht.Remember(dht).WaitAsync(TimeSpan.FromMilliseconds(300));
    }
}
