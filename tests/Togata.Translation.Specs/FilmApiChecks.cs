using System.Net;
using System.Text;
using System.Text.Json;
using Togata.Translation;

internal static class FilmApiChecks
{
    private sealed class Handler : HttpMessageHandler
    {
        internal readonly List<string[]> Batches=[];
        internal HttpStatusCode Status=HttpStatusCode.OK;
        internal TaskCompletionSource? Started;
        internal bool Block;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken token)
        {
            var body=await request.Content!.ReadAsStringAsync(token);
            using var json=JsonDocument.Parse(body);
            using var message=JsonDocument.Parse(json.RootElement.GetProperty("messages")[1].GetProperty("content").GetString()!);
            var lines=message.RootElement.GetProperty("lines").EnumerateArray()
                .Select(x=>x.GetProperty("text").GetString()!).ToArray();
            lock(Batches)Batches.Add(lines);
            Started?.TrySetResult();
            if(Block)await Task.Delay(Timeout.InfiniteTimeSpan,token);
            var translated=JsonSerializer.Serialize(new
            {
                translations=lines.Select((line,index)=>new {id=index,text="译"+line})
            });
            var response=JsonSerializer.Serialize(new
            {
                choices=new[]{new {finish_reason="stop",message=new {role="assistant",content=translated}}}
            });
            return new(Status) {Content=new StringContent(response,Encoding.UTF8,"application/json")};
        }
    }

    private static void Check(bool ok,string why)
    {
        if(!ok)throw new InvalidDataException("Film API: "+why);
    }
    private static CaptionApi Client(Handler handler)=>new("https://example.invalid/v1","mock","secret",handler);
    private static byte[] Subtitles(string prefix,int count=80)=>Encoding.UTF8.GetBytes(string.Concat(
        Enumerable.Range(0,count).Select(i=>$"00:{i/60:00}:{i%60:00}.000 --> 00:{(i+1)/60:00}:{(i+1)%60:00}.000\n{prefix}{i}\n\n")));
    private static TimedCaptions Cues(byte[]? data)=>TimedCaptions.Parse(data??throw new Exception("missing captions"));

    internal static async Task RunAsync()
    {
        var handler=new Handler();
        using(var film=new FilmTranslation(Client(handler),captions:true,speech:false,default))
        {
            var source=Subtitles("Line ");
            Check(await film.TranslateWindowAsync(source,0,false,default)==null && handler.Batches.Count==0,"paused request");
            var first=Cues(await film.TranslateWindowAsync(source,0,true,default,english:true));
            Check(handler.Batches.Count==1 && handler.Batches[0].Length==8 &&
                handler.Batches[0][0]=="Line 0" && first.Cues[0].Text=="译Line 0" &&
                first.Cues[8].Text=="Line 8","initial batch or original fallback");
            var second=Cues(await film.TranslateWindowAsync(source,0,true,default,english:true));
            Check(handler.Batches.Count==2 && handler.Batches[1][0]=="Line 8" &&
                second.Cues[15].Text=="译Line 15" && second.Cues[21].Text=="Line 21","window size");
            Check(await film.TranslateWindowAsync(source,0,true,default)==null && handler.Batches.Count==2,"duplicate request");
            var moved=Cues(await film.TranslateWindowAsync(source,50,true,default,english:true));
            Check(handler.Batches.Count==3 && handler.Batches[2].SequenceEqual(Enumerable.Range(50,8).Select(i=>$"Line {i}")) &&
                moved.Cues[50].Text=="译Line 50" && moved.Cues[30].Text=="Line 30","seek sent skipped captions");
            int prior=handler.Batches.Count;
            var cached=Cues(await film.TranslateWindowAsync(source.ToArray(),0,false,default,refresh:true,english:true));
            Check(cached.Cues[0].Text=="译Line 0" && cached.Cues[50].Text=="译Line 50" &&
                handler.Batches.Count==prior,"replay lost cache or cost");
            Check(await film.TranslateSpeechAsync(["hello"],default)==null && handler.Batches.Count==prior,
                "caption switch enabled speech");
        }

        var speechHandler=new Handler();
        using(var film=new FilmTranslation(Client(speechHandler),captions:false,speech:true,default))
        {
            var first=await film.TranslateSpeechAsync(["Hello","Hello","Goodbye"],default);
            Check(first!=null && first.SequenceEqual(["译Hello","译Hello","译Goodbye"]) &&
                speechHandler.Batches.Count==1 && speechHandler.Batches[0].SequenceEqual(["Hello","Goodbye"]),
                "speech batch deduplication");
            var again=await film.TranslateSpeechAsync(["Goodbye","Hello"],default);
            Check(again!=null && again.SequenceEqual(["译Goodbye","译Hello"]) && speechHandler.Batches.Count==1,
                "speech replay sent duplicate");
            try
            {
                await film.TranslateWindowAsync(Subtitles("日本語"),0,true,default,english:false);
                throw new InvalidDataException("non-English caption accepted without caption API");
            }
            catch(CaptionApiException){}
            Check(speechHandler.Batches.Count==1,"speech switch enabled caption API");
        }

        var nonEnglishHandler=new Handler();
        using(var film=new FilmTranslation(Client(nonEnglishHandler),captions:true,speech:false,default))
        {
            var source=Subtitles("日本語");
            var result=Cues(await film.TranslateWindowAsync(source,0,true,default,english:false));
            Check(result.Cues[0].Text=="译日本語0" && result.Cues[9].Text=="日本語9",
                "non-English source or original fallback");
        }

        foreach(var status in new[]{HttpStatusCode.Unauthorized,HttpStatusCode.TooManyRequests})
        {
            var bad=new Handler {Status=status};
            using var film=new FilmTranslation(Client(bad),captions:true,speech:true,default);
            var first=await film.TranslateSpeechAsync(["hello"],default);
            var again=await film.TranslateSpeechAsync(["new text"],default);
            Check(first==null && again==null && bad.Batches.Count==1 && film.ApiFailure!=null,
                "failure sent repeated speech requests");
            try
            {
                await film.TranslateWindowAsync(Subtitles("日本語"),0,true,default,english:false);
                throw new InvalidDataException("non-English should retain original on API error");
            }
            catch(CaptionApiException){}
            Check(bad.Batches.Count==1,"non-English sent after failure");
        }

        using(var revoked=new CancellationTokenSource())
        {
            var slow=new Handler {Block=true,Started=new(TaskCreationOptions.RunContinuationsAsynchronously)};
            using var film=new FilmTranslation(Client(slow),captions:false,speech:true,revoked.Token);
            var request=film.TranslateSpeechAsync(["hello"],default);
            await slow.Started.Task.WaitAsync(TimeSpan.FromSeconds(3));
            revoked.Cancel();
            Check(await request==null && await film.TranslateSpeechAsync(["different"],default)==null &&
                slow.Batches.Count==1,"revoked key did not stop requests");
        }

        if(Worker.Supported)
        {
            var bad=new Handler {Status=HttpStatusCode.Unauthorized};
            using var film=new FilmTranslation(Client(bad),captions:true,speech:false,default);
            var source=Subtitles("Good morning ",40);
            var first=Cues(await film.TranslateWindowAsync(source,0,true,default,english:true));
            Check(first.Cues.Take(8).Any(c=>c.Text.Any(ch=>ch is >= '一' and <= '龥')) &&
                first.Cues[30].Text=="Good morning 30" && bad.Batches.Count==1 && film.ApiFailure!=null,
                "English model fallback");
            var again=Cues(await film.TranslateWindowAsync(source,20,true,default,english:true));
            Check(again.Cues[20].Text.Any(ch=>ch is >= '一' and <= '龥') && bad.Batches.Count==1,
                "fallback retried API");
            Console.WriteLine("PASS failed API keeps English subtitles on the local translation model");
        }
        Console.WriteLine("PASS film API rolling windows, multilingual fallback, separate switches, replay and revocation");
    }
}
