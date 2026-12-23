using System.Net;
using System.Net.Http.Headers;
using System.Reflection;
using Togata.Torrent;
using Togata.Core;
using Togata.Playback;

static void Check(bool condition, string message)
{
    if(!condition)throw new Exception(message);
    Console.WriteLine("PASS "+message);
}
if(args is ["--native-seek",var fixture])
{
    await NativeSeekChecks.Run(fixture,Check);
    return;
}
if(args is ["--native-buffer",var longFixture])
{
    await NativeSeekChecks.Buffer(longFixture,Check);
    return;
}
StreamRequesterChecks.Run(Check);
if(args is ["--requester-only"])return;
await DhtBootstrapChecks.Run(Check);
const long GiB=1024L*1024*1024;
Check(BtBufferPolicy.Budget(4*GiB)==256 && BtBufferPolicy.Budget(16*GiB)==640 &&
    BtBufferPolicy.Budget(32*GiB)==1024,"BT read-ahead ceiling scales with available memory and is bounded");
var reserve=new BtBufferPolicy(24*GiB,0);
var moving=new PlayerState{IsPlaying=true,Duration=7200};
var waiting=moving with{IsBuffering=true,IsPlaying=false};
reserve.Observe(moving,0);
reserve.Observe(waiting,2000);
reserve.Observe(moving with{Position=.1},5000);
Check(reserve.ResumeSeconds==.5,"startup waits for actual motion, not wall time");
reserve.Observe(moving with{Position=.6},5500);
Check(reserve.ResumeSeconds==12,"first steady BT recovery reserve");
reserve.Observe(waiting,6500);
reserve.Observe(waiting,8000);
reserve.Observe(moving,9800);
Check(reserve.ResumeSeconds==18,"one interruption counts once across multiple updates");
reserve.Observe(waiting,10500);
reserve.Observe(waiting,30500);
Check(reserve.ResumeSeconds==6,"avoid excessive recovery targets for very slow peers");
reserve.Observe(moving,30800);
Check(reserve.ResumeSeconds==24,"repeated starvation increases the next reserve within bounds");
reserve.Seek(10);
reserve.Observe(moving with{Position=4500},31000);
reserve.Observe(moving with{Position=4501},32000);
Check(reserve.ResumeSeconds==.5,"stale position after backward seek cannot restore steady reserve");
reserve.Observe(moving with{Position=10},32100);
reserve.Observe(moving with{Position=10.6},32800);
Check(reserve.ResumeSeconds==24,"resume previous reserve after successful seek");
reserve.Observe(moving with{Position=105},125000);
Check(reserve.ResumeSeconds==12,"healthy playback clears starvation history");
var phases=new BtProbeStatus();
Check(phases.TimeoutMessage.Contains("启动准备"),"report initial BT preparation phase");
phases.Stage="metadata";
Check(phases.TimeoutMessage.Contains("清单") && !phases.TimeoutMessage.Contains("节点"),"report metadata wait without claiming a node failure");
phases.Stage="manifest";
Check(phases.TimeoutMessage.Contains("检查"),"report manifest validation phase");
Check(BtProbeStatus.DescribeTimeout("video",0,0).Contains("等待供片") &&
    BtProbeStatus.DescribeTimeout("video",1,0).Contains("曾连接") &&
    BtProbeStatus.DescribeTimeout("video",1,1).Contains("分片通过校验"),
    "distinguish possible connection wait, connected peer and verified pieces");
phases.Stage="decode";
Check(phases.TimeoutMessage.Contains("片头已读取") && !phases.TimeoutMessage.Contains("解码失败"),
    "do not claim decode failure while waiting for first frame");
if(args is ["--status-only"])return;
ManifestChecks.Run(Check);
await ScanChecks.Run(Check);
await InboundChecks.Run(Check);
var partial=new MonoTorrent.ReadOnlyBitField(new[]{true,true,false,false});
Check(TorrentPlayback.ReadyPrefix(123,128,128,partial)==128 &&
    TorrentPlayback.ReadyPrefix(128,128,128,partial)==127 &&
    TorrentPlayback.ReadyPrefix(159,150,128,partial)==96,
    "stream a ready prefix even when a read would touch a missing piece");
Check(TorrentPlayback.ReadyPrefix(255,300,128,partial)==128 &&
    TorrentPlayback.ReadyPrefix(255,1,128,partial)==1 &&
    TorrentPlayback.ReadyPrefix(256,8,128,partial)==8,
    "wait at a single boundary without dropping the tail or requesting several missing pieces");
Check(TorrentPlayback.TryRange("bytes=25-49",100,out var start,out var end) && start==25 && end==49,"bounded range");
Check(TorrentPlayback.TryRange("bytes=-20",100,out start,out end) && start==80 && end==99,"suffix range");
Check(TorrentPlayback.TryRange("bytes=95-",100,out start,out end) && start==95 && end==99,"open range");
Check(!TorrentPlayback.TryRange("bytes=100-",100,out _,out _) &&
      !TorrentPlayback.TryRange("bytes=0-1,3-4",100,out _,out _),"reject invalid ranges");
var clean=TorrentPlayback.SanitizeMagnet("magnet:?xt=urn:btih:0123456789012345678901234567890123456789&tr=http%3A%2F%2F127.0.0.1%2Fa&tr=udp%3A%2F%2Ftracker.opentrackr.org%3A1337%2Fannounce&ws=http%3A%2F%2F127.0.0.1%2Fa");
Check(clean.AnnounceUrls.Count==1 && clean.AnnounceUrls[0]=="udp://tracker.opentrackr.org:1337/announce" && !(clean.ToString()??"").Contains("ws="),
    "discard unapproved tracker and web seed");

var hashOnly="magnet:?xt=urn:btih:0123456789012345678901234567890123456789";
Check(TorrentPlayback.SanitizeMagnet(hashOnly).AnnounceUrls.Count==0 &&
    TorrentPlayback.SanitizeMagnet(TorrentPlayback.DirectoryMagnet(hashOnly)).AnnounceUrls.Distinct().Count()==3,
    "only public directory results get default trackers");

// The isolated HTTP adapter is exercised with deterministic local bytes. No BT peer or listener is started.
byte[] source=Enumerable.Range(0,1024).Select(i=>(byte)(i%251)).ToArray();
var constructor=typeof(TorrentPlayback).GetConstructors(BindingFlags.Instance|BindingFlags.NonPublic).Single();
var playback=(TorrentPlayback)constructor.Invoke([null,null,new MemoryStream(source),"fixture.mp4",(long)source.Length,Path.Combine(Path.GetTempPath(),"togata-fixture-"+Guid.NewGuid().ToString("N"))]);
using var http=new HttpClient();
using var get=new HttpRequestMessage(HttpMethod.Get,playback.Address);
get.Headers.Range=new RangeHeaderValue(250,399);
using var response=await http.SendAsync(get);
Check(response.StatusCode==HttpStatusCode.PartialContent &&
    (await response.Content.ReadAsByteArrayAsync()).SequenceEqual(source[250..400]),"loopback HTTP 206 bytes");
var wrong=new Uri(playback.Address,"/wrong/video");
using var failure=await http.GetAsync(wrong);
Check(!failure.IsSuccessStatusCode,"unpredictable path rejects another route");
var listener=(System.Net.Sockets.TcpListener)typeof(TorrentPlayback).GetField("listener",BindingFlags.Instance|BindingFlags.NonPublic)!.GetValue(playback)!;
var stopping=(CancellationTokenSource)typeof(TorrentPlayback).GetField("stopping",BindingFlags.Instance|BindingFlags.NonPublic)!.GetValue(playback)!;
stopping.Cancel();listener.Stop();
Console.WriteLine("PASS local HTTP range adapter");
var directory=Path.Combine("artifacts","bt-dev","local-"+Guid.NewGuid().ToString("N"));
Directory.CreateDirectory(directory);
try
{
    var movie=Path.Combine(directory,"fixture.mp4");
    var torrent=Path.Combine(directory,"fixture.torrent");
    var data=args is ["--playback",var supplied]
        ? await File.ReadAllBytesAsync(supplied)
        : Enumerable.Range(0,1024*1024).Select(i=>(byte)(i%251)).ToArray();
    if(args is not ["--playback",_])"\0\0\0\u0018ftypisom"u8.CopyTo(data);
    await File.WriteAllBytesAsync(movie,data);
    await new MonoTorrent.TorrentCreator(MonoTorrent.TorrentType.V1Only).CreateAsync(new MonoTorrent.TorrentFileSource(movie),torrent);
    using var timeout=new CancellationTokenSource(TimeSpan.FromSeconds(25));
    using(var cancelled=new CancellationTokenSource())
    {
        cancelled.Cancel();
        try{await TorrentPlayback.OpenAsync(torrent,directory,cancelled.Token);throw new Exception("not cancelled");}
        catch(OperationCanceledException){}
        Check(Directory.GetDirectories(directory,"togata-*").Length==0,"cancelled opening creates no data");
    }
    await using(var active=await TorrentPlayback.OpenCoreAsync(torrent,directory,timeout.Token,movie))
    {
        Check(active.Name=="fixture.mp4" && active.Length==data.Length,"synthetic torrent file selection");
        foreach(var part in new[]{(0,8191),(data.Length/2,data.Length/2+8191),(data.Length-8192,data.Length-1)})
        {
            var block=new byte[8192];
            int total=0;
            while(total<block.Length)
            {
                var chunk=new byte[block.Length-total];
                int n=await active.ReadAtAsync(part.Item1+total,chunk,chunk.Length,timeout.Token);
                if(n<=0)throw new EndOfStreamException();
                chunk.AsSpan(0,n).CopyTo(block.AsSpan(total));
                total+=n;
            }
            Check(block.AsSpan().SequenceEqual(data.AsSpan(part.Item1,8192)),"direct verified range "+part.Item1);
            using var read=new HttpRequestMessage(HttpMethod.Get,active.Address);
            read.Headers.Range=new RangeHeaderValue(part.Item1,part.Item2);
            using var answer=await http.SendAsync(read,timeout.Token);
            Check(answer.StatusCode==HttpStatusCode.PartialContent &&
                (await answer.Content.ReadAsByteArrayAsync(timeout.Token)).SequenceEqual(data[part.Item1..(part.Item2+1)]),
                "offline torrent adapter seek "+part.Item1);
        }
        if(args is ["--playback",_])
        {
            await using var player=new Togata.Playback.MpvPlayer(0,headless:true,headlessGpu:true);
            player.SetMuted(true);
            var started=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            string? error=null;
            player.PlaybackStarted+=_=>started.TrySetResult();
            player.Error+=message=>{error=message;started.TrySetException(new Exception(message));};
            player.LoadTorrent(active.Address.AbsoluteUri,0,false,active.Length,active.ReadAtAsync);
            await started.Task.WaitAsync(timeout.Token);
            async Task Until(Func<bool> condition)
            {
                while(!condition())
                {
                    if(error!=null)throw new Exception(error);
                    await Task.Delay(25,timeout.Token);
                }
            }
            await Until(()=>player.State.Duration>0 && player.State.Width>0 && player.State.Position>.2);
            double duration=player.State.Duration;
            Check(duration>=18 && player.State.Width>0 && player.State.AudioCodec.Length>0,"headless mpv video and audio");
            foreach(double fraction in new[]{.55,.17,.91})
            {
                double target=duration*fraction;
                var landed=new TaskCompletionSource<double>(TaskCreationOptions.RunContinuationsAsynchronously);
                void Seeked(double _) {var position=player.State.Position;if(Math.Abs(position-target)<.5)landed.TrySetResult(position);}
                player.SeekCompleted+=Seeked;
                try
                {
                    player.Seek(target,true);
                    double actual=await landed.Task.WaitAsync(timeout.Token);
                    await Until(()=>player.State.IsPlaying && player.State.Position>target+.15);
                    Console.WriteLine($"PASS mpv seek {fraction:P0}, target={target:F3}, actual={actual:F3}, playing={player.State.Position:F3}");
                }
                finally{player.SeekCompleted-=Seeked;}
            }
            await using var fresh=await TorrentPlayback.OpenCoreAsync(torrent,directory,timeout.Token,movie);
            var sample=await Togata.App.BtDecoder.SampleAsync(fresh,timeout.Token);
            Check(sample.Position>=.35 && sample.Width>0 && sample.Height>0 && sample.Duration>0 &&
                sample.VideoCodec.Length>0 && sample.AudioCodec.Length>0,"production BT decoder plays independent fixture");
            Console.WriteLine($"PASS production decoded {sample.Width}x{sample.Height} {sample.VideoCodec}/{sample.AudioCodec} at {sample.Position:F2}s of {sample.Duration:F2}s");
        }
    }
    Check(Directory.GetDirectories(directory,"togata-*").Length==0,"stop removes owned temporary directory");
}
finally{Directory.Delete(directory,true);}

// Two local-only nodes. The downloader starts from magnet metadata with no prefilled data.
var isolation=Path.Combine("artifacts","bt-dev","probe-"+Guid.NewGuid().ToString("N"));
Directory.CreateDirectory(isolation);
var seedDir=Path.Combine(isolation,"seed");
var downloadDir=Path.Combine(isolation,"download");
Directory.CreateDirectory(seedDir);
Directory.CreateDirectory(downloadDir);
using var clock=new CancellationTokenSource(TimeSpan.FromSeconds(30));
int port;
using(var reserved=new System.Net.Sockets.TcpListener(IPAddress.Loopback,0))
{
    reserved.Start();
    port=((IPEndPoint)reserved.LocalEndpoint).Port;
}
using var seedEngine=new MonoTorrent.Client.ClientEngine(new MonoTorrent.Client.EngineSettingsBuilder{
    DhtEndPoint=null,AllowLocalPeerDiscovery=false,AllowPortForwarding=false,
    AutoSaveLoadDhtCache=false,AutoSaveLoadFastResume=false,AutoSaveLoadMagnetLinkMetadata=false,
    CacheDirectory=Path.Combine(seedDir,"cache"),
    ListenEndPoints=new(){{"ipv4",new IPEndPoint(IPAddress.Loopback,port)}}
}.ToSettings());
// Test-only peer injection into MonoTorrent's private metadata manager.
async Task LocalMetadata(MonoTorrent.Client.ClientEngine client,CancellationToken token)
{
    var field=client.GetType().GetField("allTorrents",BindingFlags.Instance|BindingFlags.NonPublic)!;
    while(true)
    {
        await Task.Delay(25,token);
        var entries=(System.Collections.IEnumerable)field.GetValue(client)!;
        var download=entries.Cast<MonoTorrent.Client.TorrentManager>().FirstOrDefault();
        if(download==null || download.State==MonoTorrent.Client.TorrentState.Stopped)continue;
        if(await download.AddPeerAsync(new MonoTorrent.PeerInfo(new Uri($"ipv4://127.0.0.1:{port}"))))return;
    }
}
MonoTorrent.Client.TorrentManager? seeder=null;
try
{
    string seedVideo=Path.Combine(seedDir,"budget.mp4"), metafile=Path.Combine(isolation,"budget.torrent");
    bool feature=args is ["--feature"];
    var testBytes=feature?await File.ReadAllBytesAsync("artifacts/bt-dev/feature-test.mp4",clock.Token):new byte[6*1024*1024];
    if(!feature)
    {
        new Random(42).NextBytes(testBytes);
        "\0\0\0\u0018ftypisom"u8.CopyTo(testBytes);
    }
    await File.WriteAllBytesAsync(seedVideo,testBytes,clock.Token);
    string inputPath=seedVideo;
    if(feature)
    {
        // Ordinary domain names and inert extras must not prevent playback.
        // The first and last pieces can contain bytes from adjacent files.
        inputPath=Directory.CreateDirectory(Path.Combine(seedDir,"www.example.com")).FullName;
        await File.WriteAllBytesAsync(Path.Combine(inputPath,"b.movie.www.example.com.4K.mp4"),testBytes,clock.Token);
        await File.WriteAllTextAsync(Path.Combine(inputPath,"a.www.example.com.txt"),"Local fixture",clock.Token);
        await File.WriteAllTextAsync(Path.Combine(inputPath,"z.release.log"),"Local fixture",clock.Token);
    }
    await new MonoTorrent.TorrentCreator(MonoTorrent.TorrentType.V1Only).CreateAsync(new MonoTorrent.TorrentFileSource(inputPath),metafile);
    var metadata=await MonoTorrent.Torrent.LoadAsync(metafile);
    var privateFile=Path.Combine(isolation,"private.torrent");
    await new MonoTorrent.TorrentCreator(MonoTorrent.TorrentType.V1Only){Private=true}
        .CreateAsync(new MonoTorrent.TorrentFileSource(seedVideo),privateFile);
    try
    {
        await TorrentPlayback.OpenCoreAsync(privateFile,downloadDir,clock.Token,null,1024*1024,_=>Task.CompletedTask);
        throw new Exception("private torrent accepted");
    }
    catch(BtSafetyException){}
    Check(Directory.GetDirectories(downloadDir,"togata-*").Length==0,"reject private torrent and clean up");
    var privateMetadata=await MonoTorrent.Torrent.LoadAsync(privateFile);
    var privateSeed=await seedEngine.AddAsync(privateMetadata,seedDir,
        new MonoTorrent.Client.TorrentSettingsBuilder{AllowDht=false,AllowPeerExchange=false}.ToSettings());
    try
    {
        await privateSeed.HashCheckAsync(false);
        await privateSeed.StartAsync();
        while(privateSeed.State!=MonoTorrent.Client.TorrentState.Seeding)await Task.Delay(20,clock.Token);
        string privateMagnet="magnet:?xt=urn:btih:"+privateMetadata.InfoHashes.V1!.ToHex();
        try
        {
            await TorrentPlayback.OpenCoreAsync(privateMagnet,downloadDir,clock.Token,null,1024*1024,
                async m=>{if(!await m.AddPeerAsync(new MonoTorrent.PeerInfo(new Uri($"ipv4://127.0.0.1:{port}"))))throw new Exception();},LocalMetadata);
            throw new Exception("private magnet accepted");
        }
        catch(BtSafetyException){}
        Check(Directory.GetDirectories(downloadDir,"togata-*").Length==0,"reject private magnet metadata and clean up");
    }
    finally{await privateSeed.StopAsync(TimeSpan.FromSeconds(2));}
    seeder=await seedEngine.AddAsync(metadata,seedDir,new MonoTorrent.Client.TorrentSettingsBuilder{AllowDht=false,AllowPeerExchange=false}.ToSettings());
    await seeder.HashCheckAsync(false);
    await seeder.StartAsync();
    while(seeder.State!=MonoTorrent.Client.TorrentState.Seeding)await Task.Delay(20,clock.Token);
    var magnet="magnet:?xt=urn:btih:"+metadata.InfoHashes.V1!.ToHex();
    var suppliedMetadata=await File.ReadAllBytesAsync(metafile,clock.Token);
    var mismatch=new BtProbeStatus();
    try
    {
        await TorrentPlayback.OpenCoreAsync(hashOnly,downloadDir,clock.Token,null,1024*1024,
            _=>throw new Exception("mismatched listing started downloading"),status:mismatch,preflight:suppliedMetadata);
        throw new Exception("mismatched directory manifest accepted");
    }
    catch(BtSafetyException){}
    Check(mismatch.Stage=="manifest" && mismatch.Received==0 && mismatch.Sent==0 &&
        Directory.GetDirectories(downloadDir,"togata-*").Length==0,"reject wrong directory manifest before a peer transfer");
    try
    {
        await TorrentPlayback.OpenProbeAsync(magnet,downloadDir,0,clock.Token);
        throw new Exception("zero cap accepted");
    }
    catch(ArgumentOutOfRangeException){}
    using(var cancel=new CancellationTokenSource(TimeSpan.FromMilliseconds(400)))
    {
        try
        {
            await TorrentPlayback.OpenCoreAsync(magnet,downloadDir,cancel.Token,null,1024*1024,_=>Task.CompletedTask);
            throw new Exception("uncancelled metadata wait");
        }
        catch(OperationCanceledException){}
        Check(Directory.GetDirectories(downloadDir,"togata-*").Length==0,"cancel metadata wait clears temporary files");
    }
    if(feature)
    {
        // Start from directory JSON alone. The file exists only at the seeder.
        var listing=new BtListing("测试长片","Sample Film",2024,"tt1234567",
            "https://movies-api.accel.li/api/v2/list_movies.json?query_term=tt1234567&limit=5",
            "2160p","YTS",DurationSeconds:3600);
        var json=System.Text.Json.JsonSerializer.SerializeToUtf8Bytes(new {data=new {movies=new[]{
            new {title_english=listing.OriginalTitle,imdb_code=listing.Imdb,year=listing.Year,runtime=60,
                torrents=new[]{new {quality=listing.Quality,hash=metadata.InfoHashes.V1!.ToHex(),seeds=1}}}
        }}});
        var option=BtDirectory.ParseYts(json,listing.Imdb,listing.Year,listing.DurationSeconds).Single();
        var startedAt=System.Diagnostics.Stopwatch.StartNew();
        await using var featurePlayback=await TorrentPlayback.OpenCoreAsync(option.Magnet,downloadDir,
            clock.Token,null,64L*1024*1024,async manager=>
            {
                if(!await manager.AddPeerAsync(new MonoTorrent.PeerInfo(new Uri($"ipv4://127.0.0.1:{port}"))))
                    throw new Exception("local fixture peer rejected");
            },preflight:suppliedMetadata);
        var state=await Togata.App.BtDecoder.SampleAsync(featurePlayback,clock.Token);
        var onDisk=Directory.GetFiles(downloadDir,"*",SearchOption.AllDirectories)
            .Where(path=>path.Contains(Path.DirectorySeparatorChar+"data"+Path.DirectorySeparatorChar)).ToArray();
        Check(Path.GetFileName(featurePlayback.Name)=="b.movie.www.example.com.4K.mp4" &&
            onDisk.All(path=>Path.GetFileName(path).StartsWith("b.movie.www.example.com.4K.mp4",StringComparison.Ordinal)),
            "ignore sidecars sharing boundary pieces and write only the main movie");
        Check(state.Position>=.35 && state.Width==3840 && state.Height==1608 &&
            state.VideoCodec.Length>0 && state.AudioCodec.Length>0 && state.Duration>=3600,
            "4K synthetic long feature actually decodes with audio");
        Console.WriteLine($"PASS first advancing playback at {startedAt.ElapsedMilliseconds} ms on loopback, peer bytes {featurePlayback.DownloadedBytes}");
        var now=DateTimeOffset.UtcNow;
        var measure=BtMeasurement.Observe(listing,option,state.Width,state.Height,(int)Math.Round(state.Duration),now);
        Check(measure!=null && measure.Valid(listing,now),"decoded video yields a valid BT measurement");
        var hd=new MovieSource{Url="https://example.org/feature.mp4",Provider="Classics",Width=1920,Height=1080,
            DurationSeconds=(int)Math.Round(state.Duration),Measured=true,Verified=true};
        var film=new Film{Id="test:feature",Title=listing.Title,OriginalTitle=listing.OriginalTitle,
            Year=listing.Year,DurationSeconds=(int)Math.Round(state.Duration),Origin=Origin.Classics,Sources=[hd]};
        var index=new BtVerifiedIndex([new BtTitle(listing.Title,listing.OriginalTitle,listing.Year,[listing])],
            [measure!],[film],now);
        var routes=film.Sources.Concat(index.For(film,now)).ToArray();
        Check(index.Films.Count==1 && index.Films[0].Identity==film.Identity &&
            QualityPolicy.VerifiedGrades(film,routes).SequenceEqual([2160,1080]),"verified BT adds 4K and retains 1080p");
        var shelves=new StationGrades();
        Check(shelves.Shelf(QualityMode.Uhd,[film],_=>routes).Count==1 &&
              shelves.Shelf(QualityMode.Hd,[film],_=>routes).Count==1,
            "4K and 1080p shelves each contain the same film once");
        Console.WriteLine($"PASS feature {state.Width}x{state.Height} {state.VideoCodec}/{state.AudioCodec} duration={state.Duration:F1}s");
        var recent=await featurePlayback.CaptureStartupAsync();
        Check(recent!=null && recent.Peers.Length==1 &&
            recent.Matches(TorrentPlayback.SanitizeMagnet(option.Magnet)) &&
            !recent.Matches(TorrentPlayback.SanitizeMagnet(hashOnly)),
            "warm start is limited to the matching release and a working peer");
        await featurePlayback.DisposeAsync();
        startedAt.Restart();
        // No DHT, tracker, explicit metadata or peer injection on the second open.
        var live=new BtProbeStatus();
        await using var repeat=await TorrentPlayback.OpenCoreAsync(option.Magnet,downloadDir,
            clock.Token,null,null,manager=>
            {
                var config=manager.Engine!.Settings;
                Check(config.MaximumHalfOpenConnections==48 && config.ConnectionTimeout==TimeSpan.FromSeconds(7)
                    && config.MaximumUploadRate==128*1024 && config.ListenEndPoints.Count==0 && !manager.Settings.AllowDht,
                    "ordinary play rotates blocked candidates with bounded concurrency and isolated test discovery");
                return Task.CompletedTask;
            },startup:recent,status:live);
        var replay=await Togata.App.BtDecoder.SampleAsync(repeat,clock.Token);
        Check(replay.Width==state.Width && replay.Position>.3,
            $"warm metadata and peer handoff after cleanup ({startedAt.ElapsedMilliseconds} ms)");
        var played=await repeat.CaptureStartupAsync();
        Check(played is {Fresh:true} && played.Peers.Length>0 && played.Peers.Length<=6 &&
            played.Matches(TorrentPlayback.SanitizeMagnet(option.Magnet)) &&
            !played.Matches(TorrentPlayback.SanitizeMagnet(hashOnly)),
            "ordinary playback retains only the matching manifest and proven outgoing peers");
        Check(live.LiveBytes>0 && live.Connected>0 && !live.StorageFailed,
            "normal playback reports received bytes and successful handshakes without a probe budget");
        await repeat.DisposeAsync();
        Check(live.ActivePeers==0 && live.LiveBytes==live.PayloadBytes && live.LiveBytes>0,
            "diagnostics release a closed session while retaining final counters");
        startedAt.Restart();
        await using var third=await TorrentPlayback.OpenCoreAsync(option.Magnet,downloadDir,
            clock.Token,null,null,_=>Task.CompletedTask,startup:played);
        var advanced=await Togata.App.BtDecoder.SampleAsync(third,clock.Token);
        Check(advanced.Width==state.Width && advanced.Position>.3,
            $"ordinary playback reopens without manifest lookup or rediscovery ({startedAt.ElapsedMilliseconds} ms)");
        return;
    }
    const long maximum=1024*1024;
    // A fast loopback peer can exhaust the entire budget while opening
    // the header. Both that path and exhaustion during playback must stop.
    var status=new BtProbeStatus();
    bool bounded=false;
    try
    {
        await using var session=await TorrentPlayback.OpenCoreAsync(magnet,downloadDir,clock.Token,null,maximum,
            async manager=>
            {
                bounded=manager.Settings.UploadSlots==1 && manager.Engine?.Settings.MaximumUploadRate==1024 &&
                    manager.Engine.Settings.MaximumHalfOpenConnections==16 && manager.Engine.Settings.ConnectionTimeout==TimeSpan.FromSeconds(7);
                if(!await manager.AddPeerAsync(new MonoTorrent.PeerInfo(new Uri($"ipv4://127.0.0.1:{port}"))))
                    throw new Exception();
            },LocalMetadata,status);
        try
        {
            using var client=new HttpClient();
            await client.GetByteArrayAsync(session.Address,clock.Token);
        }
        catch(Exception ex) when(ex is HttpRequestException or IOException or OperationCanceledException){}
        while(!session.ProbeLimitReached)await Task.Delay(20,clock.Token);
    }
    catch(OperationCanceledException) when(!clock.IsCancellationRequested && status.Received==maximum){}
    Check(status.Received==maximum,"peer budget enforced without overshoot");
    Check(bounded,"probe uses one upload slot and a bounded upload rate");
    Console.WriteLine($"PASS peer wire received={status.Received} sent={status.Sent} file-payload-received={status.PayloadBytes} file-payload-sent={status.PayloadSent}");
    Check(Directory.GetDirectories(downloadDir,"togata-*").Length==0,"budget stop clears temporary data");
}
finally
{
    if(seeder!=null)await seeder.StopAsync(TimeSpan.FromSeconds(2));
    Directory.Delete(isolation,true);
}
