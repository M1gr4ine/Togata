using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Security.Cryptography;
using MonoTorrent;
using MonoTorrent.BEncoding;
using MonoTorrent.Client;

namespace Togata.Media;

internal static class MediaChecks
{
    public static async Task<int> Run()
    {
        byte[] bytes = new byte[65536];
        new byte[] { 0, 0, 0, 24, (byte)'f', (byte)'t', (byte)'y', (byte)'p' }.CopyTo(bytes, 0);
        MediaSafety.CheckContainer("film.mp4", bytes);
        Reject(() => MediaSafety.CheckContainer("film.exe", bytes), "禁止可执行扩展名");
        byte[] disguised = (byte[])bytes.Clone();
        "MZ"u8.CopyTo(disguised);
        Reject(() => MediaSafety.CheckContainer("film.mp4", disguised), "拒绝伪造的容器头");

        var accepted = Manifest.Read(TorrentBytes("Feature.www.example.com.mp4", bytes), null);
        Check(accepted.Video == "Feature.www.example.com.mp4", "正片名可含域名");
        Check(accepted.Torrent.AnnounceUrls.Count == 0, "移除种子提供的 tracker");
        foreach (string name in new[] { "../film.mp4", "C:film.mp4", "NUL.mp4", "COM¹.mp4", "Film.exe.1080p.mp4", "Film.trailer.mp4" })
            Reject(() => Manifest.Read(TorrentBytes(name, bytes), null), "拒绝路径/非正片 " + name);
        Reject(() => Manifest.Read(TorrentBytes("film.mp4", bytes, "l"), null), "拒绝 symlink");
        Reject(() => Manifest.Read(TorrentBytes("film.mp4", bytes, "x"), null), "排除可执行标志");
        Reject(() => Manifest.Read("d4:infod4:name1:a4:name1:bee"u8, null), "拒绝重复字典键");
        Reject(() => Manifest.Read(TorrentBytes("film.mp4", bytes),
            Manifest.Magnet("magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567")), "拒绝磁力哈希不匹配");

        await using var relay = new RangeEndpoint(bytes.Length, (at, buffer, _) =>
        {
            bytes.AsSpan((int)at, buffer.Length).CopyTo(buffer.Span);
            return ValueTask.FromResult(buffer.Length);
        });
        using HttpClient web = new(new HttpClientHandler { UseProxy = false });
        var url = new Uri(relay.Url);
        Check(IPAddress.IsLoopback(IPAddress.Parse(url.Host)) && url.AbsolutePath.Length >= 40, "只开回环且使用随机地址");
        using var wrong = await web.GetAsync(new Uri(url, "/invalid/video"));
        Check(wrong.StatusCode == HttpStatusCode.NotFound, "拒绝错误地址令牌");
        using var rebound = new HttpRequestMessage(HttpMethod.Get, url);
        rebound.Headers.Host = "example.invalid";
        using var host = await web.SendAsync(rebound);
        Check(host.StatusCode == HttpStatusCode.NotFound, "拒绝非回环 Host");

        using var request = new HttpRequestMessage(HttpMethod.Get, url);
        request.Headers.Range = new RangeHeaderValue(3, 12);
        using var part = await web.SendAsync(request);
        Check(part.StatusCode == HttpStatusCode.PartialContent &&
            (await part.Content.ReadAsByteArrayAsync()).AsSpan().SequenceEqual(bytes.AsSpan(3, 10)), "区间原样送给解码器");
        using var tail = new HttpRequestMessage(HttpMethod.Head, url);
        tail.Headers.Range = new RangeHeaderValue(null, 16);
        using var head = await web.SendAsync(tail);
        Check(head.StatusCode == HttpStatusCode.PartialContent && head.Content.Headers.ContentRange?.From == bytes.Length - 16 &&
            (await head.Content.ReadAsByteArrayAsync()).Length == 0, "HEAD 请求不发送媒体正文");
        using var past = new HttpRequestMessage(HttpMethod.Get, url);
        past.Headers.Range = new RangeHeaderValue(bytes.Length, null);
        using var invalid = await web.SendAsync(past);
        Check(invalid.StatusCode == HttpStatusCode.RequestedRangeNotSatisfiable, "拒绝越界区间");
        await SeekInterrupts(web);

        if (OperatingSystem.IsWindows())
        {
            using var amsi = new MediaSafety();
            amsi.Inspect(bytes, "fixture.mp4");
            Console.Error.WriteLine("PASS Windows AMSI initialized and scanned local synthetic bytes");
            await LoopbackTorrent(web);
        }
        Console.Error.WriteLine("PASS BT manifest, video headers, and loopback Range transport; no public swarm");
        return 0;
    }

    private static async Task SeekInterrupts(HttpClient web)
    {
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(8));
        var token = deadline.Token;
        var entered = new TaskCompletionSource[4];
        var canceled = new TaskCompletionSource[4];
        for (int i = 0; i < entered.Length; i++)
        {
            entered[i] = new(TaskCreationOptions.RunContinuationsAsynchronously);
            canceled[i] = new(TaskCreationOptions.RunContinuationsAsynchronously);
        }
        var nextPiece = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var relay = new RangeEndpoint(65536, async (offset, buffer, cancellation) =>
        {
            int piece = (int)(offset / 1024);
            if (offset % 1024 == 0)
            {
                entered[piece].TrySetResult();
                try
                {
                    if (piece == 2) await nextPiece.Task.WaitAsync(cancellation);
                    else await Task.Delay(Timeout.Infinite, cancellation);
                }
                catch (OperationCanceledException) when (cancellation.IsCancellationRequested)
                {
                    canceled[piece].TrySetResult();
                    throw;
                }
            }
            buffer.Span.Fill((byte)(offset % 256));
            return buffer.Length;
        });
        async Task<HttpResponseMessage> Range(int offset, HttpMethod method)
        {
            using var message = new HttpRequestMessage(method, relay.Url);
            message.Headers.Range = new RangeHeaderValue(offset, offset + 3);
            return await web.SendAsync(message, HttpCompletionOption.ResponseHeadersRead, token);
        }
        try
        {
            Check(relay.CaptureRead() is null, "没有旧读时不创建取消票据");
            using var blocked = await Range(0, HttpMethod.Get);
            await entered[0].Task.WaitAsync(token);
            long ticket = relay.CaptureRead() ?? throw new InvalidOperationException("未捕获卡住的读取");
            using var head = await Range(512, HttpMethod.Head);
            Check(head.StatusCode == HttpStatusCode.PartialContent && relay.CaptureRead() == ticket && !canceled[0].Task.IsCompleted,
                "仅查询区间头不打断仍需的旧读");
            Check(relay.InterruptRead(ticket), "原生 SEEK 的票据可取消对应旧读");
            await canceled[0].Task.WaitAsync(token);
            try
            {
                await blocked.Content.ReadAsByteArrayAsync(token);
                throw new InvalidOperationException("取消后旧区间未断开");
            }
            catch (Exception e) when (e is IOException or HttpRequestException) { }
            using var ready = await Range(513, HttpMethod.Get);
            Check((await ready.Content.ReadAsByteArrayAsync(token)).SequenceEqual(new byte[] { 1, 1, 1, 1 }), "旧读取消后按新目标读到可用分片");

            using var replaced = await Range(1024, HttpMethod.Get);
            await entered[1].Task.WaitAsync(token);
            long stale = relay.CaptureRead() ?? throw new InvalidOperationException("未捕获已替换的读取");
            using var latest = await Range(2048, HttpMethod.Get);
            await entered[2].Task.WaitAsync(token);
            await canceled[1].Task.WaitAsync(token);
            Check(!relay.InterruptRead(stale) && !canceled[2].Task.IsCompleted, "滞后的原生事件不取消已经接管的新读");
            nextPiece.SetResult();
            Check((await latest.Content.ReadAsByteArrayAsync(token)).Length == 4, "新请求不因过期票据丢数据");

            using var closing = await Range(3072, HttpMethod.Get);
            await entered[3].Task.WaitAsync(token);
        }
        finally { await relay.DisposeAsync(); }
        await canceled[3].Task.WaitAsync(token);
        Check(relay.CaptureRead() is null, "关闭播放释放等待中的读取和票据");
        Console.Error.WriteLine("PASS BT seek interrupts old read before next GET, preserves newer reads, and cancels pending read on close");
    }

    private static async Task LoopbackTorrent(HttpClient web)
    {
        string root = Directory.CreateTempSubdirectory("togata-offline-").FullName;
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(25));
        var token = deadline.Token;
        try
        {
            string source = Directory.CreateDirectory(Path.Combine(root, "seed", "TestFeature")).FullName;
            string fetch = Directory.CreateDirectory(Path.Combine(root, "fetch")).FullName;
            byte[] movie = new byte[4 << 20];
            new Random(27).NextBytes(movie);
            "\0\0\0\u0018ftypisom"u8.CopyTo(movie);
            await File.WriteAllBytesAsync(Path.Combine(source, "b.test.www.example.com.mp4"), movie, token);
            await File.WriteAllTextAsync(Path.Combine(source, "a.info.txt"), "Memory-only boundary before movie.", token);
            await File.WriteAllTextAsync(Path.Combine(source, "c.info.txt"), "Memory-only boundary after movie.", token);
            string manifest = Path.Combine(root, "fixture.torrent");
            await new TorrentCreator(TorrentType.V1Only) { PieceLength = 64 << 10 }.CreateAsync(new TorrentFileSource(source), manifest);
            var original = await Torrent.LoadAsync(manifest);
            var reserve = new TcpListener(IPAddress.Loopback, 0);
            reserve.Start();
            int port = ((IPEndPoint)reserve.LocalEndpoint).Port;
            reserve.Stop();
            var settings = new EngineSettingsBuilder
            {
                ListenEndPoints = new Dictionary<string, IPEndPoint> { ["ipv4"] = new(IPAddress.Loopback, port) },
                DhtEndPoint = null, CacheDirectory = Path.Combine(root, "seeder-engine"),
                AllowPortForwarding = false, AllowLocalPeerDiscovery = false, AutoSaveLoadDhtCache = false, AutoSaveLoadFastResume = false,
                AutoSaveLoadMagnetLinkMetadata = false
            };
            using var engine = new ClientEngine(settings.ToSettings());
            var seed = await engine.AddAsync(original, Path.Combine(root, "seed"),
                new TorrentSettingsBuilder { AllowDht = false, AllowPeerExchange = false }.ToSettings());
            await seed.HashCheckAsync(false);
            await seed.StartAsync();
            try
            {
                while (seed.State != TorrentState.Seeding) await Task.Delay(20, token);
                var peer = new PeerInfo(new Uri($"ipv4://127.0.0.1:{port}"));
                using var recent = new RecentTorrents();
                await using (var playback = await TorrentTransfer.Open(manifest, fetch, false, false, null, recent, _ => { }, token, peer))
                {
                    foreach (int offset in new[] { 0, movie.Length - 8192, 257_731 })
                    {
                        using var message = new HttpRequestMessage(HttpMethod.Get, playback.Url);
                        message.Headers.Range = new RangeHeaderValue(offset, offset + 8191);
                        using var response = await web.SendAsync(message, token);
                        byte[] result = await response.Content.ReadAsByteArrayAsync(token);
                        Check(response.StatusCode == HttpStatusCode.PartialContent && result.AsSpan().SequenceEqual(movie.AsSpan(offset, 8192)),
                            "经实际 BT 和 AMSI 的随机区间与原数据一致");
                    }
                    Check(playback.Stats().Received > 0 && playback.Stats().Handshakes > 0 && playback.Stats().VerifiedPieces > 0,
                        "真实节点的握手、接收及验证统计");
                    Check(!Directory.EnumerateFiles(fetch, "*.txt", SearchOption.AllDirectories).Any(), "没有把边界附件落盘");
                }
                Check(!Directory.EnumerateFileSystemEntries(fetch).Any(), "停止后清掉测试 BT 临时目录");
            }
            finally { await seed.StopAsync(TimeSpan.FromSeconds(2)); }
        }
        finally { Directory.Delete(root, true); }
        Console.Error.WriteLine("PASS isolated loopback BT transfer, scanned writes, random ranges and cleanup");
    }

    private static byte[] TorrentBytes(string name, byte[] content, string? flags = null)
    {
        var info = new BEncodedDictionary
        {
            ["name"] = new BEncodedString(name), ["length"] = new BEncodedNumber(content.Length),
            ["piece length"] = new BEncodedNumber(content.Length), ["pieces"] = new BEncodedString(SHA1.HashData(content))
        };
        if (flags is not null) info["attr"] = new BEncodedString(flags);
        return new BEncodedDictionary
        {
            ["announce"] = new BEncodedString("http://invalid.test/announce"), ["info"] = info
        }.Encode();
    }

    private static void Reject(Action action, string name)
    {
        try { action(); }
        catch (Exception e) when (e is IOException or InvalidDataException) { return; }
        throw new InvalidOperationException("安全测试未拒绝：" + name);
    }

    private static void Check(bool condition, string name)
    {
        if (!condition) throw new InvalidOperationException("安全测试未通过：" + name);
    }
}
