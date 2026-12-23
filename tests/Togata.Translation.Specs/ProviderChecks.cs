using System.Net;
using System.Text;
using System.Text.Json;
using Togata.Translation;

internal static class ProviderChecks
{
    private sealed class Handler : HttpMessageHandler
    {
        internal int Calls;
        internal string? Body;
        internal Uri? Target;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken cancellation)
        {
            Calls++;
            Target=request.RequestUri;
            if(request.Headers.Authorization?.Scheme!="Bearer" || request.Headers.Authorization.Parameter!="synthetic")
                throw new InvalidDataException("provider authorization");
            Body=await request.Content!.ReadAsStringAsync(cancellation);
            const string translated="""{"translations":[{"id":0,"text":"你好"}]}""";
            var body=JsonSerializer.Serialize(new {choices=new[]{new {finish_reason="stop",message=new {content=translated}}}});
            return new(HttpStatusCode.OK){Content=new StringContent(body,Encoding.UTF8,"application/json")};
        }
    }

    private static void Check(bool condition,string message)
    {
        if(!condition)throw new InvalidDataException("Providers: "+message);
    }

    private static async Task<JsonDocument> Send(string endpoint,string model)
    {
        var handler=new Handler();
        using var api=new CaptionApi(endpoint,model,"synthetic",handler);
        var result=await api.TranslateAsync(["Hello"],default);
        Check(result.SequenceEqual(["你好"]) && handler.Calls==1,"model request");
        Check(handler.Target==CaptionApi.ResolveEndpoint(endpoint),"request route");
        var body=JsonDocument.Parse(handler.Body!);
        Check(body.RootElement.GetProperty("model").GetString()==model,"model ID changed");
        return body;
    }

    private static void NoPrivateParameters(JsonElement body,bool allowOpenAiLimit=false)
    {
        foreach(string parameter in new[]{"thinking","enable_thinking","reasoning_effort","max_tokens"})
            Check(!body.TryGetProperty(parameter,out _),"provider-specific parameter sent to custom address or model");
        if(allowOpenAiLimit)
            Check(body.GetProperty("max_completion_tokens").GetInt32()==2048,"OpenAI unknown-model token limit");
        else Check(!body.TryGetProperty("max_completion_tokens",out _),"provider-specific token limit sent to custom address or model");
    }

    internal static async Task RunAsync()
    {
        var hosts=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var names=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var endpoints=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        Check(CaptionProvider.All.Count==17,"provider count");
        foreach(var provider in CaptionProvider.All)
        {
            Check(!string.IsNullOrWhiteSpace(provider.Name) && names.Add(provider.Name),"provider name");
            var endpoint=CaptionApi.ResolveEndpoint(provider.Endpoint);
            Check(endpoint.Scheme=="https" && endpoints.Add(endpoint.AbsoluteUri) && hosts.Add(endpoint.Host),"provider address");
            Check(provider.Models.Count>=1 && provider.Models.All(x=>!string.IsNullOrWhiteSpace(x)) &&
                provider.Models.Distinct(StringComparer.Ordinal).Count()==provider.Models.Count,"provider models");
            Check(ReferenceEquals(CaptionProvider.Find(provider.Endpoint),provider),"preset address lookup");
            Check(ReferenceEquals(CaptionProvider.Find(provider.Endpoint.TrimEnd('/')+"/"),provider),"trailing slash lookup");
            Check(ReferenceEquals(CaptionProvider.Find(endpoint.AbsoluteUri),provider),"full endpoint lookup");
            Check(CaptionProvider.Find(provider.Endpoint.TrimEnd('/')+"/other")==null,"different path accepted");
            foreach(var model in provider.Models)
            {
                using var data=await Send(provider.Endpoint,model);
                var body=data.RootElement;
                switch(endpoint.Host.ToLowerInvariant())
                {
                    case "api.openai.com":
                        Check(body.GetProperty("max_completion_tokens").GetInt32()==2048,"OpenAI token limit");
                        Check(!body.TryGetProperty("thinking",out _) && !body.TryGetProperty("enable_thinking",out _),"OpenAI private fields");
                        if(model=="gpt-6-luna")Check(body.GetProperty("reasoning_effort").GetString()=="none","OpenAI thinking");
                        if(model is "gpt-4o" or "gpt-4o-mini" or "gpt-4.1" or "gpt-4.1-mini" or "gpt-5.4-nano")
                            Check(provider.ModelLabel(model)!=model && body.GetProperty("model").GetString()==model,"deprecated model label affected real model ID");
                        break;
                    case "api.deepseek.com":
                        Check(body.GetProperty("thinking").GetProperty("type").GetString()=="disabled","DeepSeek thinking");
                        Check(!body.TryGetProperty("enable_thinking",out _),"DeepSeek private fields");
                        break;
                    case "dashscope.aliyuncs.com":
                        Check(body.GetProperty("enable_thinking").ValueKind==JsonValueKind.False,"Alibaba thinking");
                        Check(!body.TryGetProperty("thinking",out _),"Alibaba private fields");
                        break;
                    case "generativelanguage.googleapis.com":
                        Check(body.GetProperty("reasoning_effort").GetString() is "low" or "minimal","Gemini reasoning");
                        Check(!body.TryGetProperty("thinking",out _) && !body.TryGetProperty("enable_thinking",out _),"Gemini private fields");
                        break;
                    case "open.bigmodel.cn":
                        Check(body.GetProperty("thinking").GetProperty("type").GetString()=="disabled","GLM thinking");
                        Check(!body.TryGetProperty("enable_thinking",out _),"GLM private fields");
                        break;
                    case "ark.cn-beijing.volces.com":
                    case "api.xiaomimimo.com":
                        Check(body.GetProperty("thinking").GetProperty("type").GetString()=="disabled","provider thinking");
                        break;
                    case "tokenhub.tencentmaas.com":
                        if(model.StartsWith("hy-mt",StringComparison.Ordinal))
                        {
                            var messages=body.GetProperty("messages");
                            Check(messages.GetArrayLength()==1 && messages[0].GetProperty("role").GetString()=="user" &&
                                messages[0].GetProperty("content").GetString()!.Contains("\"text\":\"Hello\"") &&
                                !body.TryGetProperty("thinking",out _),"HY-MT single user turn");
                        }
                        else Check(body.GetProperty("thinking").GetProperty("type").GetString()=="disabled","Tencent thinking");
                        break;
                    case "api.moonshot.cn":
                        Check(body.GetProperty("reasoning_effort").GetString()=="low","Kimi reasoning");
                        break;
                    case "api.minimax.cn":
                        if(model=="MiniMax-M3")
                            Check(body.GetProperty("thinking").GetProperty("type").GetString()=="disabled","MiniMax thinking");
                        else Check(!body.TryGetProperty("thinking",out _),"MiniMax model does not support switch");
                        break;
                    case "api.siliconflow.cn":
                        if(model=="Qwen/Qwen3.8-27B")Check(body.GetProperty("enable_thinking").ValueKind==JsonValueKind.False,"SiliconFlow Qwen");
                        else Check(!body.TryGetProperty("enable_thinking",out _),"SiliconFlow unknown model field");
                        break;
                    case "api.anthropic.com":
                        Check(body.GetProperty("max_tokens").GetInt32()==2048,"Claude output limit");
                        break;
                    case "openrouter.ai":
                    case "api.groq.com":
                    case "api.mistral.ai":
                    case "api.together.ai":
                    case "api.grok.com":
                        NoPrivateParameters(body);
                        break;
                    default: throw new InvalidDataException("unexpected provider host "+endpoint.Host);
                }
            }

            using(var unknown=await Send(provider.Endpoint,"unlisted-test-model"))
                NoPrivateParameters(unknown.RootElement,endpoint.Host=="api.openai.com");
            var fake=new UriBuilder(endpoint)
            {
                Host=endpoint.Host+".example.invalid",
                Path=new Uri(provider.Endpoint).AbsolutePath
            }.Uri;
            Check(CaptionProvider.Find(fake.AbsoluteUri)==null,"look-alike domain treated as provider");
            using(var lookalike=await Send(fake.AbsoluteUri,provider.Models[0]))
                NoPrivateParameters(lookalike.RootElement);
            string otherPath=provider.Endpoint.TrimEnd('/')+"/other";
            using(var other=await Send(otherPath,provider.Models[0]))
                NoPrivateParameters(other.RootElement);
        }
        Check(hosts.SetEquals(["api.openai.com","api.deepseek.com","dashscope.aliyuncs.com",
            "generativelanguage.googleapis.com","open.bigmodel.cn","tokenhub.tencentmaas.com",
            "ark.cn-beijing.volces.com","api.moonshot.cn","api.xiaomimimo.com","api.minimax.cn",
            "api.siliconflow.cn","api.anthropic.com","openrouter.ai","api.groq.com","api.mistral.ai",
            "api.together.ai","api.grok.com"]),"required providers missing");
        foreach(var endpoint in new[]{"","not an address","https://api.openai.com.example.invalid/v1",
            "https://api.openai.com/v1?key=secret","https://api.openai.com/v1#fragment","http://example.com"})
            Check(CaptionProvider.Find(endpoint)==null,"invalid or custom preset lookup");
        Console.WriteLine("PASS provider addresses, model IDs, official request settings and endpoint isolation");
    }
}
