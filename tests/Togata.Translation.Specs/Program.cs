using System.Diagnostics;
using System.Text;
using Togata.Translation;

if(args is [Worker.Argument]) return Worker.Run();
int n=0;
void Assert(bool ok,string name)
{
    if(!ok)throw new InvalidDataException(name);
    n++;
}
byte[] Bytes(string text)=>Encoding.UTF8.GetBytes(text);
var fixture=Bytes("\uFEFF1\r\n00:00:01,200 --> 00:00:02,500\r\n<i>Good</i> morning.\r\n\r\n2\r\n00:00:03,000 --> 00:00:04,000\r\n[Door opens]\r\nWelcome back!\r\n");
var two=TimedCaptions.Parse(fixture);
Assert(two.Cues.Count==2 && two.Cues[0].Start==1200 && two.Cues[0].End==2500 && two.Cues[0].Text=="Good morning.","SRT BOM + italics");
Assert(two.Cues[1].Text=="[Door opens] Welcome back!","CC and wrapped dialogue");
var vtt=TimedCaptions.Parse(Bytes("WEBVTT\n\nNOTE unused\n00:00.000 --> 08:01.000\nnever show\n\nid\n01:02.005 --> 01:05.111 line:30%\nTom &amp; Jerry\n\n"));
Assert(vtt.Cues.Count==1 && vtt.Cues[0].Text=="Tom & Jerry" && vtt.Cues[0].End==65111,"VTT header and settings");
var safe=two.Render(["<i>测试</i>\n\n00:01.000 --> 00:05.000",null]);
Assert(TimedCaptions.Parse(safe).Cues.Count==2 && Encoding.UTF8.GetString(safe).Contains("&lt;i&gt;"),"output escaping");
Assert(TimedCaptions.Parse(safe).Cues[1]==two.Cues[1],"English fallback");
foreach (var bad in new byte[][] {[],[0],[0xff],Bytes("junk"),new byte[2097153],
    Bytes("01:01.000 --> 00:30.001\nwrong\n"),Bytes("00:00.000 --> 00:01.000\n"+new string('a',641))})
{
    try { TimedCaptions.Parse(bad); throw new Exception("accepted invalid input"); }
    catch(Exception e) when(e is InvalidDataException or DecoderFallbackException){ n++; }
}
await RollingChecks.Run();
await CaptionApiChecks.RunAsync();
await ProviderChecks.RunAsync();
await ModelListChecks.RunAsync();
await FilmApiChecks.RunAsync();
await EmbeddedChecks.RunAsync();
ApiStoreChecks.Run();
if(!Worker.Supported)
{
    Console.WriteLine($"PASS {n} CC parser checks. Skipped local engine (model or AVX2 unavailable).");
    return 0;
}
bool Chinese(string text)=>text.Any(c=>c is >= '\u4e00' and <= '\u9fff');
var finished=TimedCaptions.Parse(await LocalTranslation.TranslateAsync(fixture,0,default));
Assert(finished.Cues.Count==2 && Chinese(finished.Cues[0].Text) && finished.Cues[1].Start==3000,"native model timing");
var many=Bytes(string.Concat(Enumerable.Range(0,180).Select(j=>$"00:{j/60:00}:{j%60:00}.000 --> 00:{j/60:00}:{j%60:00}.900\nGood morning.\n\n")));
using(var nativeRolling=new FilmTranslation())
{
    var firstWindow=TimedCaptions.Parse((await nativeRolling.TranslateWindowAsync(many,0,true,default))!);
    var nextWindow=TimedCaptions.Parse((await nativeRolling.TranslateWindowAsync(many,10,true,default))!);
    Assert(Chinese(firstWindow.Cues[0].Text) && !Chinese(firstWindow.Cues[20].Text) &&
        Chinese(nextWindow.Cues[10].Text) && !Chinese(nextWindow.Cues[40].Text),"native worker handles rolling batches and English fallback");
}
int previews=0;
var session=new FilmTranslation();
var result=TimedCaptions.Parse(await session.TranslateAsync(many,100,default,p=>
{
    previews++;
    var partial=TimedCaptions.Parse(p);
    Assert(Chinese(partial.Cues[100].Text) && !Chinese(partial.Cues[0].Text),"resume range translated first");
    return Task.CompletedTask;
}));
Assert(previews==1 && result.Cues.All(c=>Chinese(c.Text)),"one preview then all cues");
var reused=await session.TranslateAsync(many.ToArray(),30,default,_=>throw new InvalidDataException("repeated preview"));
Assert(TimedCaptions.Parse(reused).Cues.SequenceEqual(result.Cues),"quality switch reuses exact completed CC");
reused[0]=0;
Assert((await session.TranslateAsync(many,0,default))[0]!=0,"a consumer cannot mutate a cached track");
var changed=Bytes(Encoding.UTF8.GetString(many).Replace(".900\n",".850\n"));
var retimed=await session.TranslateAsync(changed,0,default,_=>{previews++;return Task.CompletedTask;});
Assert(previews==2 && TimedCaptions.Parse(retimed).Cues[0].End==850,"a timing edit invalidates the translated track");
try
{
    await session.TranslateAsync(changed,0,new CancellationToken(true));
    throw new Exception("cancelled cache hit returned");
}
catch(OperationCanceledException){ n++; }
using var cancel=new CancellationTokenSource();
try
{
    await LocalTranslation.TranslateAsync(many,0,cancel.Token,_=>{cancel.Cancel(); return Task.CompletedTask;});
    throw new Exception("stale translation returned");
}
catch(OperationCanceledException){ n++; }
if(args.Length>0)
{
    foreach(string path in args)
    {
        var data=await File.ReadAllBytesAsync(path);
        var source=TimedCaptions.Parse(data);
        var sw=Stopwatch.StartNew();
        long lead=0;
        var output=await LocalTranslation.TranslateAsync(data,source.Cues.First().Start/1000d,default,
            p=>{lead=sw.ElapsedMilliseconds;return Task.CompletedTask;});
        var target=TimedCaptions.Parse(output);
        Assert(source.Cues.Count==target.Cues.Count && target.Cues.Zip(source.Cues)
            .All(pair=>pair.First.Start==pair.Second.Start && pair.First.End==pair.Second.End),"real cue timeline");
        Console.WriteLine($"cues={target.Cues.Count} Hanzi={target.Cues.Count(c=>Chinese(c.Text))} preview={lead}ms full={sw.ElapsedMilliseconds}ms");
    }
}
Console.WriteLine($"PASS {n} translation checks");
return 0;
