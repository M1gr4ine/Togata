using System.Net;
using System.Text;
using System.Text.Json;
using Togata.Translation;

internal static class ModelListChecks
{
    private sealed class Handler(Func<HttpRequestMessage,CancellationToken,Task<HttpResponseMessage>> send) : HttpMessageHandler
    {
        internal int Calls;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken token)
        {
            Calls++;
            return send(request,token);
        }
    }
    private sealed class NonSeekable(byte[] data) : Stream
    {
        private readonly MemoryStream inner=new(data);
        public override bool CanRead=>true;
        public override bool CanSeek=>false;
        public override bool CanWrite=>false;
        public override long Length=>throw new NotSupportedException();
        public override long Position {get=>throw new NotSupportedException();set=>throw new NotSupportedException();}
        public override void Flush()=>throw new NotSupportedException();
        public override int Read(byte[] buffer,int offset,int count)=>inner.Read(buffer,offset,count);
        public override ValueTask<int> ReadAsync(Memory<byte> buffer,CancellationToken cancellationToken=default)=>
            inner.ReadAsync(buffer,cancellationToken);
        public override long Seek(long offset,SeekOrigin origin)=>throw new NotSupportedException();
        public override void SetLength(long value)=>throw new NotSupportedException();
        public override void Write(byte[] buffer,int offset,int count)=>throw new NotSupportedException();
        protected override void Dispose(bool disposing){if(disposing)inner.Dispose();base.Dispose(disposing);}
    }
    private static void Check(bool condition,string message)
    {
        if(!condition)throw new InvalidDataException("Model list: "+message);
    }
    private static HttpResponseMessage Reply(string body,HttpStatusCode status=HttpStatusCode.OK)=>new(status)
        {Content=new StringContent(body,Encoding.UTF8,"application/json")};
    private static CaptionApi Client(string address,Handler handler)=>new(address,"gpt-4o","synthetic-secret",handler);
    private static async Task Bad(string data,HttpStatusCode status=HttpStatusCode.OK)
    {
        var handler=new Handler((_,_)=>Task.FromResult(Reply(data,status)));
        using var api=Client("https://example.invalid/v1",handler);
        try{await api.ListModelsAsync(default);throw new InvalidDataException("accepted bad model list");}
        catch(CaptionApiException e)
        {
            Check(!e.Message.Contains("synthetic-secret",StringComparison.Ordinal) &&
                !e.Message.Contains("server-private",StringComparison.Ordinal) && handler.Calls==1,"error leaked or retried");
        }
    }

    internal static async Task RunAsync()
    {
        var payload=JsonSerializer.Serialize(new
        {
            data=new object[]
            {
                new {id="openai/gpt-4o"},new {id="openai/gpt-4o"},new {id="google/gemini-4-neon"},
                new {id="qwen/qwen-vl-instruct",architecture=new {output_modalities=new[]{"text","image"}}},
                new {id="model-embedding"},new {id="sample-rerank"},new {id="whisper-large"},
                new {id="flux-chat",type="image"},new {id="fake-model",architecture=new {output_modalities=new[]{"image"}}},
                new {id="bad model"},new {id="contains-synthetic-secret"},new {id="https://attacker.invalid"},
                new {id=new string('x',201)},new {other="missing id"},new {id=3}
            }
        });
        var handler=new Handler((request,_)=>
        {
            Check(request.Method==HttpMethod.Get && request.RequestUri?.AbsoluteUri==
                "https://example.invalid/proxy/v1/models","incorrect endpoint");
            Check(request.Headers.Authorization?.Scheme=="Bearer" && request.Headers.Authorization.Parameter=="synthetic-secret",
                "authorization");
            Check(request.Content==null,"GET sent a request body");
            return Task.FromResult(Reply(payload));
        });
        using(var api=Client("https://example.invalid/proxy/v1/chat/completions",handler))
        {
            var list=await api.ListModelsAsync(default);
            Check(list.SequenceEqual(["openai/gpt-4o","google/gemini-4-neon","qwen/qwen-vl-instruct"]) &&
                handler.Calls==1,"filter, order, or duplicate");
        }

        var loopback=new Handler((_,_)=>Task.FromResult(Reply("""[{"id":"a"},{"id":"llama"}]""")));
        using(var api=new CaptionApi("http://127.0.0.1:1234/v1","llama","a",loopback))
            Check((await api.ListModelsAsync(default)).SequenceEqual(["llama"]),"short local placeholder lost unrelated models");

        var direct=new Handler((request,_)=>
        {
            Check(request.RequestUri?.AbsoluteUri=="https://example.invalid/v1/models","root endpoint");
            return Task.FromResult(Reply("""[{"id":"meta-llama/llama-3-instruct","type":"chat"},{"id":"name:free","type":"language"},{"id":"sound","type":"audio"}]"""));
        });
        using(var api=Client("https://example.invalid",direct))
        {
            var list=await api.ListModelsAsync(default);
            Check(list.SequenceEqual(["meta-llama/llama-3-instruct","name:free"]) && direct.Calls==1,"Together array");
        }

        foreach(var (address,expected) in new[]
        {
            ("https://api.deepseek.com/v1","https://api.deepseek.com/models"),
            ("https://api.deepseek.com/other/v1","https://api.deepseek.com/other/v1/models"),
            ("https://api.siliconflow.cn/v1","https://api.siliconflow.cn/v1/models?sub_type=chat"),
            ("https://api.siliconflow.cn/other/v1","https://api.siliconflow.cn/other/v1/models"),
            ("https://api.siliconflow.cn.example.invalid/v1","https://api.siliconflow.cn.example.invalid/v1/models")
        })
        {
            var provider=new Handler((request,_)=>
            {
                Check(request.RequestUri?.AbsoluteUri==expected,"provider route: "+address);
                return Task.FromResult(Reply("""{"data":[{"id":"chat-model"}]}"""));
            });
            using var api=Client(address,provider);
            Check((await api.ListModelsAsync(default)).Single()=="chat-model" && provider.Calls==1,"provider route");
        }

        await Bad("""{"data":{}}""");
        await Bad("""{"not-data":[]}""");
        await Bad("invalid JSON server-private");
        await Bad("server-private",HttpStatusCode.Unauthorized);
        await Bad("server-private",HttpStatusCode.TooManyRequests);
        var redirect=new Handler((_,_)=>
        {
            var response=Reply("server-private",HttpStatusCode.Redirect);
            response.Headers.Location=new Uri("https://attacker.invalid/models");
            return Task.FromResult(response);
        });
        using(var api=Client("https://example.invalid/v1",redirect))
        {
            try{await api.ListModelsAsync(default);throw new InvalidDataException("redirect accepted");}
            catch(CaptionApiException){Check(redirect.Calls==1,"redirect followed");}
        }
        var large=new Handler((_,_)=>
        {
            var response=new HttpResponseMessage(HttpStatusCode.OK)
                {Content=new StreamContent(new NonSeekable(new byte[4*1024*1024+1]))};
            return Task.FromResult(response);
        });
        using(var api=Client("https://example.invalid/v1",large))
        {
            try{await api.ListModelsAsync(default);throw new InvalidDataException("oversized response accepted");}
            catch(CaptionApiException){Check(large.Calls==1,"oversized retry");}
        }
        using var cancel=new CancellationTokenSource();
        var slow=new Handler(async (_,token)=>
        {
            cancel.Cancel();
            await Task.Delay(Timeout.InfiniteTimeSpan,token);
            throw new Exception();
        });
        using(var api=Client("https://example.invalid/v1",slow))
        {
            try{await api.ListModelsAsync(cancel.Token);throw new InvalidDataException("cancellation lost");}
            catch(OperationCanceledException) when(cancel.IsCancellationRequested){}
        }
        Console.WriteLine("PASS requested model list routes, filtering, bounded response, errors, redirect and cancellation");
    }
}
