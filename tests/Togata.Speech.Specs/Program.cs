using System.Diagnostics;
using Togata.Speech;
if(args is [SpeechWorker.Argument,var language])return SpeechWorker.Run(language);
if(args is [Togata.Translation.Worker.Argument])return Togata.Translation.Worker.Run();
Console.OutputEncoding=System.Text.Encoding.UTF8;
WindowChecks.Run();
TimedWindowChecks.Run();
MatroskaChecks.Run();
TranslationChecks.Run();
await LiveChecks.RunAsync();
await BufferedChecks.RunAsync();
if(args is ["--ahead",var movie,var route])
{
    await BufferedChecks.PlayAsync(Path.GetFullPath(movie),route);
    return 0;
}
if(args is ["--embedded",var embeddedMovie,var embeddedRoute])
{
    await EmbeddedChecks.PlayAsync(Path.GetFullPath(embeddedMovie),embeddedRoute);
    return 0;
}
if(args is ["--translation"] || args is [] && SpeechWorker.Supported)
{
    TranslationChecks.RunModel();
    if(args.Length>0)return 0;
}
if(args is ["--replay",var inputMode,.. var clips] && clips.Length>0)
{
    await LiveChecks.ReplayAsync(inputMode,clips);
    return 0;
}
var window=new VoiceWindow();
int blocks=0;
void Count(float[] pcm)
{
    if(pcm.Length is <3200 or >64000 || pcm.Any(v=>!float.IsFinite(v) || Math.Abs(v)>1))throw new InvalidDataException();
    blocks++;
}
window.Push(new short[180000],Count);
window.Push(Enumerable.Repeat(short.MinValue,3500).ToArray(),Count);
window.Clear();
window.Push(new short[12000],Count);
if(blocks!=0)return 7;
window.Push(Enumerable.Repeat((short)500,66000).ToArray(),Count);
window.Push(new short[9000],Count);
if(blocks!=2)return 8;
Console.WriteLine("PASS silence, seek reset, long audio and level bounds");
if(args is ["--capture"])
{
    using var cancel=new CancellationTokenSource(TimeSpan.FromSeconds(20));
    var session=new LiveSpeech();
    bool ready=false;
    try
    {
        await Task.Run(()=>session.RunAsync("en",()=>{
            session.Listen(true);
            if(!session.Current(1))throw new Exception();
            session.Listen(false);
            if(session.Current(1))throw new Exception();
            ready=true;
            cancel.CancelAfter(650);
        },(_,_)=>throw new InvalidOperationException(),cancel.Token));
    }
    catch(OperationCanceledException) when(ready && cancel.IsCancellationRequested)
    {
        Console.WriteLine("PASS process-only WASAPI 16 kHz, worker and cancellation");
        return 0;
    }
    return 5;
}
if(args is ["--pipeline",var voice])
{
    // Inject test samples at the same point as the WASAPI callback, without
    // playing audible sound or opening any system-wide loopback device.
    var session=new LiveSpeech();
    using var cancel=new CancellationTokenSource(TimeSpan.FromSeconds(24));
    byte[] bytes=File.ReadAllBytes(voice);
    var pcm=new float[bytes.Length/4];
    Buffer.BlockCopy(bytes,0,pcm,0,bytes.Length);
    var input=pcm.Select(f=>(short)Math.Clamp(f*14000,-32768,32767)).ToArray();
    bool passed=false;
    try
    {
        await Task.Run(()=>session.RunAsync("en",()=>
        {
            session.Listen(true);
            session.Feed(input);
            session.Listen(false);
            session.Feed(input);
            session.Listen(true);
            session.Feed(input);
            session.Feed(new short[6400]);
        },(caption,epoch)=>
        {
            if(caption.Preview)return;
            var output=caption.Line;
            Console.WriteLine($"after seek, epoch {epoch} / {output.Original} / {output.Chinese}");
            passed=epoch==3 && output.Chinese.Any(c=>c>='一' && c<='龥');
            cancel.Cancel();
        },cancel.Token));
    }
    catch(OperationCanceledException) when(cancel.IsCancellationRequested){}
    return passed?0:9;
}
if(args is [var mode,var file])
{
    var bytes=File.ReadAllBytes(file);
    var pcm=new float[bytes.Length/4];
    Buffer.BlockCopy(bytes,0,pcm,0,bytes.Length);
    using var timer=new CancellationTokenSource(TimeSpan.FromSeconds(60));
    var clock=Stopwatch.StartNew();
    using var decoder=await SpeechDecoder.StartAsync(mode,timer.Token);
    Console.WriteLine($"ready {mode} {clock.ElapsedMilliseconds}ms ({(decoder.UsingVulkan?"Vulkan":"CPU")})");
    for(int i=0;i<2;i++)
    {
        clock.Restart();
        var line=await decoder.ReadAsync(pcm,timer.Token);
        Console.WriteLine($"{pcm.Length/16000d:F2}s input, {clock.ElapsedMilliseconds}ms: {line.Original} / {line.Chinese}");
        if(line.Original.Length<2 || !line.Chinese.Any(c=>c>='一'&&c<='龥'))return 3;
    }
    return 0;
}
return 0;
