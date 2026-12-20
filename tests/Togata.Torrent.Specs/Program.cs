using System.Net;
using System.Net.Http.Headers;
using System.Reflection;
using Togata.Torrent;

static void Check(bool condition, string message)
{
    if(!condition)throw new Exception(message);
    Console.WriteLine("PASS "+message);
}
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
            player.Load(active.Address.ToString(),0,false,torrent:true);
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
        }
    }
    Check(Directory.GetDirectories(directory,"togata-*").Length==0,"stop removes owned temporary directory");
}
finally{Directory.Delete(directory,true);}
