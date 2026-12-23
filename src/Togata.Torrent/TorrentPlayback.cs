using System.Buffers;
using System.Net;
using System.Net.Sockets;
using System.Text;
using MonoTorrent;
using MonoTorrent.Client;

[assembly: System.Runtime.CompilerServices.InternalsVisibleTo("Togata.Torrent.Specs")]
namespace Togata.Torrent;

/// <summary>A single torrent and a loopback-only ranged stream, owned by the caller.</summary>
public sealed class TorrentPlayback : IAsyncDisposable
{
    private static readonly HashSet<string> PublicTrackers = new(StringComparer.OrdinalIgnoreCase)
    {
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce"
    };
    // Only for hash-only results from the public directory. Do not add
    // public trackers to a magnet or a torrent supplied by the user.
    public static string DirectoryMagnet(string hashMagnet)
        =>hashMagnet+string.Concat(PublicTrackers.Select(tracker=>"&tr="+Uri.EscapeDataString(tracker)));

    internal static MagnetLink SanitizeMagnet(string input)
    {
        var raw=MagnetLink.Parse(input);
        return new MagnetLink(raw.InfoHashes,raw.Name,raw.AnnounceUrls.Where(PublicTrackers.Contains).ToList());
    }
    private readonly ClientEngine engine;
    private readonly TorrentManager manager;
    private readonly Stream stream;
    private long fileOffset;
    private int pieceLength;
    private long waitingSince;
    private readonly TcpListener listener;
    private readonly CancellationTokenSource stopping = new();
    private readonly SemaphoreSlim streamLock = new(1, 1);
    private readonly object requestGate = new();
    private CancellationTokenSource? activeRead;
    private readonly string token;
    private readonly Task server;
    private readonly string temporary;
    private ProbeBudget? budget;
    private BtProbeStatus? probeStatus;
    private ReadOnlyMemory<byte> startupMetadata;
    private InfoHashes? startupIdentity;
    private Queue<Uri>? recentPeers;

    // Only remember peers that served data through an outgoing connection.
    // Incoming ports usually belong to the remote client's ephemeral socket.
    public async Task<BtStartup?> CaptureStartupAsync()
    {
        if(startupIdentity==null || startupMetadata.IsEmpty || rejected || disposed!=0)return null;
        var candidates=new List<Uri>();
        try
        {
            var active=await manager.GetPeersAsync().WaitAsync(TimeSpan.FromMilliseconds(200)).ConfigureAwait(false);
            candidates.AddRange(active.Where(p=>p.ConnectionDirection==Direction.Outgoing && p.PiecesReceived>0 && p.IsConnected)
                .OrderByDescending(p=>p.Monitor.DataBytesReceived).Select(p=>p.Uri));
        }
        catch(Exception e) when(e is TimeoutException or InvalidOperationException or OperationCanceledException)
        { /* A disappearing peer should not invalidate an already decoded frame. */ }
        if(recentPeers!=null)lock(recentPeers)candidates.AddRange(recentPeers.Reverse());
        var peers=candidates.Distinct().Take(6).Select(uri=>new PeerInfo(uri)).ToArray();
        return rejected?null:new BtStartup(startupIdentity,startupMetadata,peers);
    }
    private BtSafety? safety;
    private CancellationTokenSource? refused;
    private volatile bool rejected;
    private void Reject()
    {
        rejected=true;
        _=Task.Run(async ()=>{try{await DisposeAsync();}catch(IOException){}});
    }
    public bool SafetyRejected=>rejected;
    private readonly TaskCompletionSource cleanupDone=new(TaskCreationOptions.RunContinuationsAsynchronously);
    private int disposed;
    public Uri Address { get; }
    public string Name { get; }
    public long Length { get; }
    /// <summary>Bytes read from BT peer connections, including peer protocol and metadata. Excludes DHT and tracker traffic.</summary>
    public long DownloadedBytes=>budget?.Received??manager.Monitor.DataBytesReceived+manager.Monitor.ProtocolBytesReceived;
    public long PayloadBytesReceived=>manager.Monitor.DataBytesReceived;
    public int ConnectedPeers=>manager.OpenConnections;
    public bool StorageFailed=>manager.Error!=null;
    public int PieceBytes=>pieceLength;
    // This is the pending read at the demuxer's prefetch frontier. It
    // indicates a playback interruption only when mpv also runs out of data.
    public double PieceWaitSeconds
    {
        get
        {
            long since=Interlocked.Read(ref waitingSince);
            return since==0?0:Math.Max(0,Environment.TickCount64-since)/1000d;
        }
    }
    /// <summary>Bytes written to BT peer connections, including protocol. Excludes DHT and tracker traffic.</summary>
    public long UploadedBytes=>budget?.Sent??manager.Monitor.DataBytesSent+manager.Monitor.ProtocolBytesSent;
    public bool ProbeLimitReached=>budget?.Exhausted==true;

    private TorrentPlayback(ClientEngine engine, TorrentManager manager, Stream stream, string name, long length, string temporary)
    {
        this.engine=engine;
        this.manager=manager;
        this.stream=stream;
        this.temporary=temporary;
        Name=name;
        Length=length;
        listener=new TcpListener(IPAddress.Loopback, 0);
        listener.Start(16);
        token=Guid.NewGuid().ToString("N");
        Address=new Uri($"http://127.0.0.1:{((IPEndPoint)listener.LocalEndpoint).Port}/{token}/video");
        server=ServeAsync();
    }

    public static Task<TorrentPlayback> OpenAsync(string input, string temporaryRoot, CancellationToken cancellationToken,ReadOnlyMemory<byte> preflight=default,BtStartup? startup=null,BtProbeStatus? status=null)
        =>OpenCoreAsync(input,temporaryRoot,cancellationToken,null,preflight:preflight,startup:startup,status:status);

    /// <summary>Bound all received peer-connection bytes. DHT and tracker discovery packets are not included.</summary>
    public static Task<TorrentPlayback> OpenProbeAsync(string input,string temporaryRoot,long maxBytes,CancellationToken cancellationToken,
        BtProbeStatus? status=null,ReadOnlyMemory<byte> preflight=default)
    {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(maxBytes);
        return OpenCoreAsync(input,temporaryRoot,cancellationToken,null,maxBytes,status:status,preflight:preflight);
    }

    internal static async Task<TorrentPlayback> OpenCoreAsync(string input, string temporaryRoot, CancellationToken cancellationToken, string? offlineFixture,long? probeBytes=null,Func<TorrentManager,Task>? onStarted=null,
        Func<ClientEngine,CancellationToken,Task>? onMetadata=null,BtProbeStatus? status=null,ReadOnlyMemory<byte> preflight=default,BtStartup? startup=null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(input);
        ArgumentException.ThrowIfNullOrWhiteSpace(temporaryRoot);
        cancellationToken.ThrowIfCancellationRequested();
        long started=Environment.TickCount64;
        string root=Path.GetFullPath(temporaryRoot);
        Directory.CreateDirectory(root);
        string work=Path.Combine(root,"togata-"+Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(work);
        var budget=probeBytes is long limit?new ProbeBudget(limit,cancellationToken):null;
        if(status!=null)status.Budget=budget;
        var settings=new EngineSettingsBuilder {
            CacheDirectory=Path.Combine(work,"cache"), AllowPortForwarding=false, AllowLocalPeerDiscovery=false,
            MaximumUploadRate=128*1024,
            // A tracker response can contain dozens of unreachable endpoints.
            // Avoid serial waves of timeouts while leaving batch probes alone.
            MaximumHalfOpenConnections=budget==null?48:16,
            ConnectionTimeout=TimeSpan.FromSeconds(7),
            StaleRequestTimeout=TimeSpan.FromSeconds(20),
            AutoSaveLoadDhtCache=false, AutoSaveLoadFastResume=false, AutoSaveLoadMagnetLinkMetadata=false
        };
        if(offlineFixture!=null || onStarted!=null)
        {
            settings.DhtEndPoint=null;
            settings.ListenEndPoints=[];
        }
        if(budget!=null)
        {
            settings.MaximumConnections=32;
            settings.MaximumDownloadRate=6*1024*1024;
            settings.MaximumUploadRate=1024;
        }
        var defaults=Factories.Default;
        var factories=budget==null?defaults:defaults
            .WithPeerConnectionListenerCreator(endpoint=>new BudgetListener(defaults.CreatePeerConnectionListener(endpoint),budget))
            .WithPeerConnectionCreator("ipv4",uri=>budget.Wrap(defaults.CreatePeerConnection(uri)??throw new IOException("Unsupported peer")))
            .WithPeerConnectionCreator("ipv6",uri=>budget.Wrap(defaults.CreatePeerConnection(uri)??throw new IOException("Unsupported peer")));
        ClientEngine engine;
        BtSafety? scanner=null;
        var reject=new CancellationTokenSource();
        ITorrentManagerFile? selected=null;
        try
        {
            if(budget==null)
                factories=factories.WithStreamingPieceRequesterCreator(()=>
                    new BtStreamRequester{Feature=()=>Volatile.Read(ref selected)});
            if(budget==null && settings.DhtEndPoint!=null)
                factories=BtDhtBootstrap.Attach(factories);
            scanner=new BtSafety();
            factories=BtScannedWriter.Attach(factories,scanner,reject.Cancel,
                file=>ReferenceEquals(file,Volatile.Read(ref selected)));
            engine=new ClientEngine(settings.ToSettings(),factories);
        }
        catch
        {
            scanner?.Dispose();
            reject.Dispose();
            budget?.Dispose();
            await CleanDirectory(work);
            throw;
        }
        TorrentManager? manager=null;
        Stream? opened=null;
        try
        {
            var torrentSettingsBuilder=new TorrentSettingsBuilder {
                AllowDht=offlineFixture==null && onStarted==null,
                AllowPeerExchange=offlineFixture==null && onStarted==null
            };
            // MonoTorrent documents 0 slots as unlimited. One slot is its
            // smallest finite setting. The engine rate limit remains in force.
            if(budget!=null)torrentSettingsBuilder.UploadSlots=1;
            var torrentSettings=torrentSettingsBuilder.ToSettings();
            using var lifetime=CancellationTokenSource.CreateLinkedTokenSource(budget?.Token??cancellationToken,reject.Token);
            var ct=lifetime.Token;
            MagnetLink? safe=null;
            byte[] metadata;
            if(input.StartsWith("magnet:?",StringComparison.OrdinalIgnoreCase))
            {
                safe=SanitizeMagnet(input);
                if(status!=null)status.Stage="metadata";
                // The metadata-only manager stops before requesting media pieces.
                // Reuse the same engine and peer budget for both stages.
                if(startup!=null && !startup.Matches(safe))startup=null;
                var received=startup?.Manifest??preflight;
                if(received.IsEmpty)
                {
                    var fetch=engine.DownloadMetadataAsync(safe,ct);
                    if(onStarted!=null && onMetadata!=null)await onMetadata(engine,ct);
                    received=await fetch.WaitAsync(ct);
                }
                if(received.Length is <=0 or >8388608)throw new BtSafetyException("种子信息大小异常。");
                metadata=received.ToArray();
            }
            else
            {
                var path=Path.GetFullPath(input);
                var info=new FileInfo(path);
                if(!info.Exists || info.Length is <=0 or >8388608)throw new InvalidDataException("种子文件不存在或超过 8 MB。");
                metadata=await File.ReadAllBytesAsync(path,ct);
            }
            ct.ThrowIfCancellationRequested();
            if(status!=null)status.Stage="manifest";
            scanner.Scan(metadata,metadata.Length,"metadata.torrent");
            var torrent=BtManifest.Inspect(metadata,safe);
            if(offlineFixture!=null)
            {
                if(torrent.Files.Count!=1 || torrent.Files[0].Path!=Path.GetFileName(offlineFixture))throw new InvalidDataException();
                Directory.CreateDirectory(Path.Combine(work,"data"));
                File.Copy(offlineFixture,Path.Combine(work,"data",torrent.Files[0].Path));
            }
            ct.ThrowIfCancellationRequested();
            manager=await engine.AddStreamingAsync(torrent,Path.Combine(work,"data"),torrentSettings);
            var pathToPlay=BtManifest.SelectFeature(torrent);
            var file=manager.Files.Single(f=>f.Path==pathToPlay);
            Volatile.Write(ref selected,file);
            status?.Observe(manager);
            // Small fixtures and fast seeders can finish and disconnect
            // before the decoder advances. Retain only proven providers.
            var recent=new Queue<Uri>();
            // Playback can supply the same short-lived handoff as a probe. The
            // caller only keeps one after the decoder confirms a playable file.
            bool canReuse=safe!=null && metadata.Length<=2*1024*1024;
            if(canReuse)manager.PeerDisconnected+=(_,e)=>
            {
                if(e.Peer.ConnectionDirection!=Direction.Outgoing || e.Peer.PiecesReceived<=0)return;
                lock(recent)
                {
                    if(recent.Count==6)recent.Dequeue();
                    recent.Enqueue(e.Peer.Uri);
                }
            };
            foreach(var other in manager.Files.Where(f=>!ReferenceEquals(f,file)))
            {
                (budget?.Token??cancellationToken).ThrowIfCancellationRequested();
                await manager.SetFilePriorityAsync(other,Priority.DoNotDownload);
            }
            await manager.SetFilePriorityAsync(file,Priority.Highest);
            ct.ThrowIfCancellationRequested();
            if(status!=null)status.Stage="video";
            if(safe!=null && startup?.Peers.Length>0)
                await manager.AddPeersAsync(startup.Peers);
            await manager.StartAsync();
            if(onStarted!=null)await onStarted(manager);
            opened=await manager.StreamProvider!.CreateStreamAsync(file,false,ct);
            opened.Seek(0,SeekOrigin.Begin);
            // Validate the real header before opening the decoder, even if the
            // first HTTP request would be for a range at the end of the file.
            var header=new byte[(int)Math.Min(8192,file.Length)];
            await opened.ReadExactlyAsync(header.AsMemory(),ct);
            scanner.Scan(header,header.Length,file.Path);
            BtSafety.CheckHeader(file.Path,header);
            opened.Seek(0,SeekOrigin.Begin);
            ct.ThrowIfCancellationRequested();
            if(status!=null){status.Stage="decode";status.HeaderMilliseconds=Environment.TickCount64-started;}
            var playback=new TorrentPlayback(engine,manager,opened,file.Path,file.Length,work){budget=budget,safety=scanner,refused=reject,probeStatus=status};
            playback.fileOffset=file.OffsetInTorrent;
            playback.pieceLength=torrent.PieceLength;
            if(canReuse)
            {
                playback.startupIdentity=safe!.InfoHashes;
                playback.recentPeers=recent;
                playback.startupMetadata=metadata;
            }
            reject.Token.Register(playback.Reject);
            if(budget!=null)budget.Token.Register(()=>_ = Task.Run(async ()=>await playback.DisposeAsync()));
            return playback;
        }
        catch
        {
            status?.Snapshot(engine,manager);
            try{opened?.Dispose();}catch(IOException){}
            if(manager!=null)try{await manager.StopAsync(TimeSpan.FromSeconds(2));}catch(Exception){}
            engine.Dispose();
            scanner.Dispose();
            budget?.Dispose();
            bool rejectedByScanner=reject.IsCancellationRequested;
            reject.Dispose();
            try{await CleanDirectory(work);}catch(IOException){}catch(UnauthorizedAccessException){}
            if(rejectedByScanner)throw new BtSafetyException("系统防护未放行视频分片，已停止接收。");
            throw;
        }
    }

    private static async Task CleanDirectory(string path)
    {
        for(int attempt=0;;attempt++)
        {
            try{Directory.Delete(path,true);return;}
            catch(DirectoryNotFoundException){return;}
            catch(Exception e) when(attempt<3 && e is IOException or UnauthorizedAccessException)
            {await Task.Delay(100<<attempt);}
        }
    }

    private async Task ServeAsync()
    {
        var handlers=new List<Task>();
        try
        {
            while(!stopping.IsCancellationRequested)
            {
                var client=await listener.AcceptTcpClientAsync(stopping.Token);
                handlers.RemoveAll(task=>task.IsCompleted);
                if(handlers.Count>=24){client.Dispose();continue;}
                handlers.Add(HandleAsync(client));
            }
        }
        catch(OperationCanceledException){}
        catch(ObjectDisposedException){}
        catch(SocketException) when(stopping.IsCancellationRequested){}
        finally
        {
            if(stopping.IsCancellationRequested)
            {
                try{await Task.WhenAll(handlers).WaitAsync(TimeSpan.FromSeconds(2));}
                catch(Exception e) when(e is OperationCanceledException or TimeoutException){}
            }
        }
    }

    internal static bool TryRange(string? value,long length,out long start,out long end)
    {
        start=0;end=length-1;
        if(length<=0)return false;
        if(value==null)return true;
        if(!value.StartsWith("bytes=",StringComparison.OrdinalIgnoreCase) || value.Contains(','))return false;
        var parts=value[6..].Split('-');
        if(parts.Length!=2)return false;
        if(parts[0].Length==0)
        {
            if(!long.TryParse(parts[1],out var suffix) || suffix<=0)return false;
            start=Math.Max(0,length-suffix);
            return true;
        }
        if(!long.TryParse(parts[0],out start) || start<0 || start>=length)return false;
        if(parts[1].Length>0 && (!long.TryParse(parts[1],out end) || end<start))return false;
        end=Math.Min(end,length-1);
        return true;
    }

    // LocalStream checks the piece at position + count, including when
    // that offset lands exactly on the next boundary. Send the ready prefix
    // without waiting for a second piece. A later read includes the last
    // byte, so ranges stay contiguous even for misaligned multi-file torrents.
    internal static int ReadyPrefix(long offset,int requested,int pieceBytes,ReadOnlyBitField? have)
    {
        if(pieceBytes<=0 || have==null || requested<=1)return requested;
        long current=offset/pieceBytes;
        long last=(offset+requested)/pieceBytes;
        for(long piece=current+1;piece<=last && piece<have.Length;piece++)
        {
            if(have[(int)piece])continue;
            int ready=(int)(piece*pieceBytes-offset)-1;
            if(ready>0)return ready;
            // A one-byte tail must wait for this piece. Do not wait
            // for multiple additional pieces in one large read.
            return Math.Min(requested,pieceBytes);
        }
        return requested;
    }

    // A native player read and the optional loopback adapter share a single
    // MonoTorrent LocalStream. Never read the partially downloaded file directly.
    public async ValueTask<int> ReadAtAsync(long offset,byte[] buffer,int count,CancellationToken token)
    {
        ArgumentNullException.ThrowIfNull(buffer);
        if(offset<0 || offset>Length || count<0 || count>buffer.Length)
            throw new ArgumentOutOfRangeException();
        if(offset==Length || count==0)return 0;
        ObjectDisposedException.ThrowIf(disposed!=0,this);
        using var read=CancellationTokenSource.CreateLinkedTokenSource(token,stopping.Token);
        // Native callbacks bypass the HTTP network timeout.
        read.CancelAfter(TimeSpan.FromSeconds(85));
        await streamLock.WaitAsync(read.Token).ConfigureAwait(false);
        try
        {
            read.Token.ThrowIfCancellationRequested();
            if(stream.Position!=offset)stream.Seek(offset,SeekOrigin.Begin);
            count=(int)Math.Min(Math.Min(count,256*1024),Length-offset);
            return await ReadVerifiedAsync(buffer,count,read.Token).ConfigureAwait(false);
        }
        catch(BtSafetyException){Reject();throw;}
        finally{streamLock.Release();}
    }

    private async ValueTask<int> ReadVerifiedAsync(byte[] buffer,int requested,CancellationToken ct)
    {
        long offset=fileOffset+stream.Position;
        var have=manager?.Bitfield;
        int amount=ReadyPrefix(offset,requested,pieceLength,have);
        // LocalStream checks the inclusive end position except at EOF.
        bool missing=have!=null && pieceLength>0 && (!have[(int)(offset/pieceLength)] ||
            stream.Position+amount<Length && !have[(int)((offset+amount)/pieceLength)]);
        if(missing)Interlocked.Exchange(ref waitingSince,Environment.TickCount64);
        int count;
        try{count=await stream.ReadAsync(buffer.AsMemory(0,amount),ct).ConfigureAwait(false);}
        finally{if(missing)Interlocked.Exchange(ref waitingSince,0);}
        ct.ThrowIfCancellationRequested();
        if(count>0)safety?.Scan(buffer,count,Name);
        if(rejected)throw new BtSafetyException("视频分片未获放行。");
        return count;
    }

    private async Task HandleAsync(TcpClient client)
    {
        using(client)
        {
            try
            {
                using var timeout=CancellationTokenSource.CreateLinkedTokenSource(stopping.Token);
                timeout.CancelAfter(TimeSpan.FromSeconds(10));
                var ct=timeout.Token;
                client.NoDelay=true;
                using var network=client.GetStream();
                var bytes=new List<byte>(1024);
                var one=new byte[1];
                while(bytes.Count<8192)
                {
                    if(await network.ReadAsync(one,ct)==0)return;
                    bytes.Add(one[0]);
                    int n=bytes.Count;
                    if(n>=4 && bytes[n-4]==13 && bytes[n-3]==10 && bytes[n-2]==13 && bytes[n-1]==10)break;
                }
                // Only the headers have a short deadline. Long open-ended media
                // reads must survive beyond the first two minutes of a film.
                timeout.CancelAfter(Timeout.InfiniteTimeSpan);
                var lines=Encoding.ASCII.GetString(bytes.ToArray()).Split("\r\n");
                var request=lines[0].Split(' ');
                if(request.Length!=3 || request[0] is not ("GET" or "HEAD") || request[1]!=$"/{token}/video")
                {
                    await network.WriteAsync("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"u8.ToArray(),ct);
                    return;
                }
                var ranges=lines.Skip(1).Where(x=>x.StartsWith("Range:",StringComparison.OrdinalIgnoreCase)).ToArray();
                string? range=ranges.Length==1?ranges[0][6..].Trim():null;
                if(ranges.Length>1 || !TryRange(range,Length,out var begin,out var end))
                {
                    await network.WriteAsync(Encoding.ASCII.GetBytes($"HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{Length}\r\nConnection: close\r\n\r\n"),ct);
                    return;
                }
                long remaining=end-begin+1;
                string header=$"HTTP/1.1 {(range==null?"200 OK":"206 Partial Content")}\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nContent-Length: {remaining}\r\n"+
                    (range==null?"":$"Content-Range: bytes {begin}-{end}/{Length}\r\n")+"Connection: close\r\n\r\n";
                await network.WriteAsync(Encoding.ASCII.GetBytes(header),ct);
                if(request[0]=="HEAD")return;
                using var read=CancellationTokenSource.CreateLinkedTokenSource(ct);
                lock(requestGate)
                {
                    activeRead?.Cancel();
                    activeRead=read;
                }
                try
                {
                    await streamLock.WaitAsync(read.Token);
                    byte[]? buffer=null;
                    try
                    {
                        stream.Seek(begin,SeekOrigin.Begin);
                        const int block=256*1024;
                        buffer=ArrayPool<byte>.Shared.Rent(block);
                        int nextSize=32*1024;
                        while(remaining>0)
                        {
                            int count=await ReadVerifiedAsync(buffer,(int)Math.Min(nextSize,remaining),read.Token);
                            nextSize=block;
                            if(count==0)break;
                            await network.WriteAsync(buffer.AsMemory(0,count),read.Token);
                            remaining-=count;
                        }
                    }
                    finally
                    {
                        if(buffer!=null)ArrayPool<byte>.Shared.Return(buffer,clearArray:true);
                        streamLock.Release();
                    }
                }
                finally
                {
                    lock(requestGate)if(activeRead==read)activeRead=null;
                }
            }
            catch(BtSafetyException)
            {
                Reject();
            }
            catch(Exception e) when(e is IOException or SocketException or OperationCanceledException or ObjectDisposedException){}
        }
    }

    public async ValueTask DisposeAsync()
    {
        if(Interlocked.Exchange(ref disposed,1)!=0){await cleanupDone.Task;return;}
        try
        {
            probeStatus?.Snapshot(engine,manager);
            stopping.Cancel();
            lock(requestGate)activeRead?.Cancel();
            listener.Stop();
            try{await server;}
            finally
            {
                try
                {
                    await streamLock.WaitAsync();
                    try{stream.Dispose();}
                    finally{streamLock.Release();}
                    await manager.StopAsync(TimeSpan.FromSeconds(2));
                }
                finally
                {
                    engine.Dispose();
                    safety?.Dispose();
                    refused?.Dispose();
                    budget?.Dispose();
                    stopping.Dispose();
                    await CleanDirectory(temporary);
                }
            }
            cleanupDone.TrySetResult();
        }
        catch(Exception e){cleanupDone.TrySetException(e);throw;}
    }
}
