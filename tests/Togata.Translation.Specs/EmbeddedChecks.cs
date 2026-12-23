using System.Net;
using System.Text;
using System.Text.Json;
using Togata.Translation;

internal static class EmbeddedChecks
{
    private sealed class Handler : HttpMessageHandler
    {
        internal int Calls;
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken token)
        {
            Calls++;
            using var body=JsonDocument.Parse(await request.Content!.ReadAsStringAsync(token));
            using var message=JsonDocument.Parse(body.RootElement.GetProperty("messages")[1].GetProperty("content").GetString()!);
            var lines=message.RootElement.GetProperty("lines").EnumerateArray().Select(x=>x.GetProperty("text").GetString()).ToArray();
            string answer=JsonSerializer.Serialize(new {translations=lines.Select((s,i)=>new {id=i,text="中"+s})});
            string response=JsonSerializer.Serialize(new {choices=new[]{new {finish_reason="stop",message=new {content=answer}}}});
            return new(HttpStatusCode.OK){Content=new StringContent(response,Encoding.UTF8,"application/json")};
        }
    }
    private static void Check(bool ok,string message)
    {
        if(!ok)throw new InvalidDataException("Embedded subtitles: "+message);
    }
    private static TimedCaptions.Cue Cue(int second,string text)=>new(second*1000,second*1000+900,text);

    internal static async Task RunAsync()
    {
        var calls=new List<string[]>();
        using var film=new FilmTranslation((words,token)=>
        {
            token.ThrowIfCancellationRequested();
            calls.Add(words.ToArray());
            return Task.FromResult(words.Select(x=>"中"+x).ToArray());
        });
        var source=Enumerable.Range(10,10).Select(i=>Cue(i,"Line "+i)).Concat(
            [Cue(1,"old"),Cue(32,"beyond horizon"),Cue(10,"Line 10"),
             new(-1,500,"invalid"),new(11000,11000,"empty interval"),
             new(11000,12000,new string('a',641)),new(11000,12000,"bad\0text")]).Reverse().ToArray();
        var first=await film.TranslateEmbeddedAsync(source,10,true,default);
        Check(first.Count==8 && calls.Count==1 && calls[0].Length==8 &&
            calls[0][0]=="Line 10" && calls[0][7]=="Line 17" && first[0].Text=="中Line 10" &&
            first[0].Start==10000 && first[0].End==10900,"first bounded batch");
        var next=await film.TranslateEmbeddedAsync(source,10,true,default);
        Check(next.Count==10 && calls.Count==2 && calls[1].SequenceEqual(["Line 18","Line 19"]),"refill and deduplication");
        var again=await film.TranslateEmbeddedAsync(source,10,true,default);
        Check(again.Count==10 && calls.Count==2,"new window repeated paid work");
        var frozen=await film.TranslateEmbeddedAsync([Cue(10,"Line 10"),Cue(11,"new")],10,false,default);
        Check(frozen.Count==1 && frozen[0].Text=="中Line 10" && calls.Count==2,"paused snapshot");
        Check((await film.TranslateEmbeddedAsync([Cue(10,"Line 10")],11,false,default)).Count==0 &&
            calls.Count==2,"expired cue");
        var switched=await film.TranslateEmbeddedAsync([Cue(10,"different")],10,true,default);
        Check(switched.Count==1 && calls[^1].SequenceEqual(["different"]),"changed text");
        var retimed=await film.TranslateEmbeddedAsync([new(10001,10900,"Line 10")],10,true,default);
        Check(retimed.Single().Start==10001 && calls[^1].SequenceEqual(["Line 10"]),"changed timeline");
        int trackCalls=calls.Count;
        var trackA=await film.TranslateEmbeddedAsync([Cue(10,"same line")],10,true,default,trackKey:"version/1");
        var trackB=await film.TranslateEmbeddedAsync([Cue(10,"same line")],10,true,default,trackKey:"version/2");
        var backA=await film.TranslateEmbeddedAsync([Cue(10,"same line")],10,true,default,trackKey:"version/1");
        Check(trackA.Count==1 && trackB.Count==1 && backA.Count==1 && calls.Count==trackCalls+2,
            "track isolation or replay reuse");
        int before=calls.Count;
        var gap=await film.TranslateEmbeddedAsync([Cue(20,"after gap")],10,true,default);
        Check(gap.Count==0 && calls.Count==before,"translated across long silence");
        gap=await film.TranslateEmbeddedAsync([Cue(20,"after gap")],15,true,default);
        Check(gap.Single().Text=="中after gap" && calls.Count==before+1,"gap did not recover");
        try
        {
            await film.TranslateEmbeddedAsync(Enumerable.Repeat(Cue(0,"bad"),257).ToArray(),0,true,default);
            throw new InvalidDataException("oversized cue window accepted");
        }
        catch(ArgumentException){}
        try
        {
            await film.TranslateEmbeddedAsync([Cue(0,"bad")],0,true,default,trackKey:new string('x',129));
            throw new InvalidDataException("oversized track key accepted");
        }
        catch(ArgumentException){}

        int invalidCalls=0;
        using(var invalid=new FilmTranslation((words,token)=>
        {
            invalidCalls++;
            return Task.FromResult(new[]{" ","good",new string('x',1281),"bad\0line","bad\u0001line"});
        }))
        {
            var window=new[]{Cue(0,"a"),Cue(1,"b"),Cue(2,"c"),Cue(3,"d"),Cue(4,"e")};
            var once=await invalid.TranslateEmbeddedAsync(window,0,true,default,trackKey:"track");
            var repeat=await invalid.TranslateEmbeddedAsync(window,0,true,default,trackKey:"track");
            Check(once.Count==1 && once[0].Text=="good" && repeat.Count==1 &&
                repeat[0].Start==1000 && invalidCalls==1,"invalid line repeatedly translated");
            var other=await invalid.TranslateEmbeddedAsync(window,0,true,default,trackKey:"other");
            Check(other.Count==1 && invalidCalls==2,"invalid result leaked across tracks");
        }

        var entered=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int concurrentCalls=0;
        using(var serial=new FilmTranslation(async (words,token)=>
        {
            concurrentCalls++;
            entered.TrySetResult();
            await release.Task.WaitAsync(token);
            return words.Select(w=>"中"+w).ToArray();
        }))
        {
            var a=serial.TranslateEmbeddedAsync([Cue(0,"once")],0,true,default);
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(3));
            var b=serial.TranslateEmbeddedAsync([Cue(0,"once")],0,true,default);
            release.TrySetResult();
            Check((await a).Single().Text=="中once" && (await b).Single().Text=="中once" &&
                concurrentCalls==1,"concurrent duplicate requests");
        }

        using var cancelled=new CancellationTokenSource();
        int attempts=0;
        using(var retry=new FilmTranslation((words,token)=>
        {
            if(++attempts==1)cancelled.Cancel();
            return Task.FromResult(words.Select(x=>"中"+x).ToArray());
        }))
        {
            try
            {
                await retry.TranslateEmbeddedAsync([Cue(0,"retry")],0,true,cancelled.Token);
                throw new InvalidDataException("cancelled response committed");
            }
            catch(OperationCanceledException) when(cancelled.IsCancellationRequested){}
            Check((await retry.TranslateEmbeddedAsync([Cue(0,"retry")],0,false,default)).Count==0,"cancelled cache");
            Check((await retry.TranslateEmbeddedAsync([Cue(0,"retry")],0,true,default)).Single().Text=="中retry" &&
                attempts==2,"cancelled retry");
        }

        var started=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var pending=new FilmTranslation(async (_,token)=>
        {
            started.TrySetResult();
            await Task.Delay(Timeout.InfiniteTimeSpan,token);
            return [];
        });
        var task=pending.TranslateEmbeddedAsync([Cue(0,"waiting")],0,true,default);
        await started.Task.WaitAsync(TimeSpan.FromSeconds(3));
        pending.Dispose();
        try{await task;throw new InvalidDataException("disposed request succeeded");}
        catch(OperationCanceledException){}

        var handler=new Handler();
        using(var external=new FilmTranslation(new CaptionApi("https://example.invalid/v1","mock","synthetic",handler),
            captions:true,speech:false,default))
        {
            var one=new[]{Cue(0,"same")};
            Check((await external.TranslateEmbeddedAsync(one,0,true,default,english:true)).Single().Text=="中same","English API");
            Check((await external.TranslateEmbeddedAsync(one,0,true,default,english:false)).Single().Text=="中same" &&
                handler.Calls==2,"language cache separation");
            Check((await external.TranslateEmbeddedAsync(one,0,true,default,english:false)).Count==1 &&
                handler.Calls==2,"multilingual repeated request");
        }

        int packets=0;
        using(var bounded=new FilmTranslation((words,token)=>
        {
            packets++;
            return Task.FromResult(words.Select(w=>"中"+w).ToArray());
        }))
        {
            for(int group=0;group<520;group++)
            {
                int start=group*8;
                var window=Enumerable.Range(start,8).Select(i=>Cue(i,"old"+i)).ToArray();
                Check((await bounded.TranslateEmbeddedAsync(window,start,true,default)).Count==8,"cache window");
            }
            Check(packets==520,"unexpected repeated inference");
            await bounded.TranslateEmbeddedAsync([Cue(0,"old0")],0,true,default);
            Check(packets==521,"cache did not evict old entries");
        }
        Console.WriteLine("PASS embedded caption batches, timeline, pause, seek, deduplication, cancellation and bounded cache");
    }
}
