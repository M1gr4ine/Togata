using System.Net;
using System.Net.Sockets;
using System.Text;
using MonoTorrent;
using MonoTorrent.BEncoding;
using MonoTorrent.Client;

[assembly: System.Runtime.CompilerServices.InternalsVisibleTo("Togata.Torrent.Specs")]
namespace Togata.Torrent;

/// <summary>A single torrent and a loopback-only ranged stream, owned by the caller.</summary>
public sealed class TorrentPlayback : IAsyncDisposable
{
    private static readonly HashSet<string> VideoExtensions = new(StringComparer.OrdinalIgnoreCase)
        { ".mkv", ".mp4", ".m4v", ".webm", ".avi", ".mov", ".ts", ".m2ts" };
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
    private readonly TcpListener listener;
    private readonly CancellationTokenSource stopping = new();
    private readonly SemaphoreSlim streamLock = new(1, 1);
    private readonly object requestGate = new();
    private CancellationTokenSource? activeRead;
    private readonly string token;
    private readonly Task server;
    private readonly string temporary;
    private ProbeBudget? budget;
    private readonly TaskCompletionSource cleanupDone=new(TaskCreationOptions.RunContinuationsAsynchronously);
    private int disposed;
    public Uri Address { get; }
    public string Name { get; }
    public long Length { get; }
    /// <summary>Bytes read from BT peer connections, including peer protocol and metadata. Excludes DHT and tracker traffic.</summary>
    public long DownloadedBytes=>budget?.Received??manager.Monitor.DataBytesReceived+manager.Monitor.ProtocolBytesReceived;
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

    public static Task<TorrentPlayback> OpenAsync(string input, string temporaryRoot, CancellationToken cancellationToken)
        =>OpenCoreAsync(input,temporaryRoot,cancellationToken,null);

    /// <summary>Bound all received peer-connection bytes. DHT and tracker discovery packets are not included.</summary>
    public static Task<TorrentPlayback> OpenProbeAsync(string input,string temporaryRoot,long maxBytes,CancellationToken cancellationToken)
    {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(maxBytes);
        return OpenCoreAsync(input,temporaryRoot,cancellationToken,null,maxBytes);
    }

    internal static async Task<TorrentPlayback> OpenCoreAsync(string input, string temporaryRoot, CancellationToken cancellationToken, string? offlineFixture,long? probeBytes=null,Func<TorrentManager,Task>? onStarted=null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(input);
        ArgumentException.ThrowIfNullOrWhiteSpace(temporaryRoot);
        cancellationToken.ThrowIfCancellationRequested();
        string root=Path.GetFullPath(temporaryRoot);
        Directory.CreateDirectory(root);
        string work=Path.Combine(root,"togata-"+Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(work);
        var budget=probeBytes is long limit?new ProbeBudget(limit,cancellationToken):null;
        var settings=new EngineSettingsBuilder {
            CacheDirectory=Path.Combine(work,"cache"), AllowPortForwarding=false, AllowLocalPeerDiscovery=false,
            MaximumUploadRate=128*1024,
            AutoSaveLoadDhtCache=false, AutoSaveLoadFastResume=false, AutoSaveLoadMagnetLinkMetadata=false
        };
        if(offlineFixture!=null || onStarted!=null)settings.DhtEndPoint=null;
        if(budget!=null)
        {
            settings.ListenEndPoints=[];
            settings.MaximumConnections=8;
            settings.MaximumDownloadRate=2*1024*1024;
            settings.MaximumUploadRate=1024;
        }
        var defaults=Factories.Default;
        var factories=budget==null?defaults:defaults
            .WithPeerConnectionCreator("ipv4",uri=>budget.Wrap(defaults.CreatePeerConnection(uri)??throw new IOException("Unsupported peer")))
            .WithPeerConnectionCreator("ipv6",uri=>budget.Wrap(defaults.CreatePeerConnection(uri)??throw new IOException("Unsupported peer")));
        ClientEngine engine;
        try{engine=new ClientEngine(settings.ToSettings(),factories);}
        catch
        {
            budget?.Dispose();
            await CleanDirectory(work);
            throw;
        }
        TorrentManager? manager=null;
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
            if(input.StartsWith("magnet:?",StringComparison.OrdinalIgnoreCase))
            {
                var safe=SanitizeMagnet(input);
                manager=await engine.AddStreamingAsync(safe,Path.Combine(work,"data"),torrentSettings);
            }
            else
            {
                var path=Path.GetFullPath(input);
                var info=new FileInfo(path);
                if(!info.Exists || info.Length is <=0 or >8388608)throw new InvalidDataException("种子文件不存在或超过 8 MB。");
                var metadata=BEncodedValue.Decode<BEncodedDictionary>(await File.ReadAllBytesAsync(path,cancellationToken));
                metadata.Remove("announce");
                metadata.Remove("announce-list");
                metadata.Remove("url-list");
                metadata.Remove("httpseeds");
                var torrent=MonoTorrent.Torrent.Load(metadata);
                if(torrent.IsPrivate)throw new InvalidDataException("暂不支持需要专用服务器的私有种子。");
                if(offlineFixture!=null)
                {
                    if(torrent.Files.Count!=1 || torrent.Files[0].Path!=Path.GetFileName(offlineFixture))throw new InvalidDataException();
                    Directory.CreateDirectory(Path.Combine(work,"data"));
                    File.Copy(offlineFixture,Path.Combine(work,"data",torrent.Files[0].Path));
                }
                manager=await engine.AddStreamingAsync(torrent,Path.Combine(work,"data"),torrentSettings);
            }
            await manager.StartAsync();
            if(onStarted!=null)await onStarted(manager);
            await manager.WaitForMetadataAsync().WaitAsync(budget?.Token??cancellationToken);
            if(manager.Torrent?.IsPrivate==true)
                throw new InvalidDataException("暂不支持需要专用服务器的私有种子。");
            var file=manager.Files.Where(f=>VideoExtensions.Contains(Path.GetExtension(f.Path)) && f.Length>0)
                .OrderByDescending(f=>f.Length).FirstOrDefault()
                ?? throw new InvalidDataException("种子里没有可播放的视频。");
            foreach(var other in manager.Files.Where(f=>!ReferenceEquals(f,file)))
            {
                (budget?.Token??cancellationToken).ThrowIfCancellationRequested();
                await manager.SetFilePriorityAsync(other,Priority.DoNotDownload);
            }
            var stream=await manager.StreamProvider!.CreateStreamAsync(file,false,budget?.Token??cancellationToken);
            var playback=new TorrentPlayback(engine,manager,stream,file.Path,file.Length,work){budget=budget};
            if(budget!=null)budget.Token.Register(()=>_ = Task.Run(async ()=>await playback.DisposeAsync()));
            return playback;
        }
        catch
        {
            if(manager!=null)try{await manager.StopAsync(TimeSpan.FromSeconds(2));}catch(Exception){}
            engine.Dispose();
            budget?.Dispose();
            try{await CleanDirectory(work);}catch(IOException){}catch(UnauthorizedAccessException){}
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

    private async Task HandleAsync(TcpClient client)
    {
        using(client)
        {
            try
            {
                using var timeout=CancellationTokenSource.CreateLinkedTokenSource(stopping.Token);
                timeout.CancelAfter(TimeSpan.FromSeconds(10));
                var ct=timeout.Token;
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
                    try
                    {
                        stream.Seek(begin,SeekOrigin.Begin);
                        var buffer=new byte[65536];
                        while(remaining>0)
                        {
                            int count=await stream.ReadAsync(buffer.AsMemory(0,(int)Math.Min(buffer.Length,remaining)),read.Token);
                            if(count==0)break;
                            await network.WriteAsync(buffer.AsMemory(0,count),read.Token);
                            remaining-=count;
                        }
                    }
                    finally{streamLock.Release();}
                }
                finally
                {
                    lock(requestGate)if(activeRead==read)activeRead=null;
                }
            }
            catch(Exception e) when(e is IOException or SocketException or OperationCanceledException or ObjectDisposedException){}
        }
    }

    public async ValueTask DisposeAsync()
    {
        if(Interlocked.Exchange(ref disposed,1)!=0){await cleanupDone.Task;return;}
        try
        {
            stopping.Cancel();
            lock(requestGate)activeRead?.Cancel();
            listener.Stop();
            try{await server;}
            finally
            {
            try
            {
                stream.Dispose();
                await manager.StopAsync(TimeSpan.FromSeconds(2));
            }
            finally
            {
                engine.Dispose();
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
