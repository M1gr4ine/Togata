using System.Net;
using System.Text.Json;

namespace Togata.Translation;

public sealed partial class CaptionApi
{
    private const int ModelListByteLimit=4*1024*1024,ModelListCountLimit=4096;

    // The user requests this lookup explicitly. No subtitle text is sent and
    // the path is derived from the already configured Chat Completions URL.
    public async Task<IReadOnlyList<string>> ListModelsAsync(CancellationToken token)
    {
        ObjectDisposedException.ThrowIf(disposed,this);
        token.ThrowIfCancellationRequested();
        const string suffix="/chat/completions";
        string path=endpoint.AbsolutePath;
        if(!path.EndsWith(suffix,StringComparison.OrdinalIgnoreCase))
            throw new CaptionApiException("模型列表地址无效。");
        var builder=new UriBuilder(endpoint) {Path=path[..^suffix.Length]+"/models"};
        // These endpoints document provider-specific discovery routes.
        // Apply them only to the exact official base URL.
        if(endpoint.AbsoluteUri=="https://api.deepseek.com/v1/chat/completions")
            builder.Path="/models";
        else if(endpoint.AbsoluteUri=="https://api.siliconflow.cn/v1/chat/completions")
            builder.Query="sub_type=chat";
        using var request=new HttpRequestMessage(HttpMethod.Get,builder.Uri);
        request.Headers.Authorization=new("Bearer",key);
        using var deadline=CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(8));
        try
        {
            using var response=await client.SendAsync(request,HttpCompletionOption.ResponseHeadersRead,deadline.Token).ConfigureAwait(false);
            if(!response.IsSuccessStatusCode)
            {
                if(response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden)
                    throw new CaptionApiException("模型列表访问被拒绝，请检查密钥和权限。");
                if(response.StatusCode==HttpStatusCode.TooManyRequests)
                    throw new CaptionApiException("模型列表请求被限流，请稍后重试。");
                throw new CaptionApiException("无法获取模型列表，请检查服务地址。");
            }
            if(response.Content.Headers.ContentLength>ModelListByteLimit)
                throw new CaptionApiException("模型列表数据过大。");
            await using var input=await response.Content.ReadAsStreamAsync(deadline.Token).ConfigureAwait(false);
            using var buffer=new MemoryStream();
            var chunk=new byte[16*1024];
            while(true)
            {
                int n=await input.ReadAsync(chunk,deadline.Token).ConfigureAwait(false);
                if(n==0)break;
                if(buffer.Length+n>ModelListByteLimit)throw new CaptionApiException("模型列表数据过大。");
                buffer.Write(chunk,0,n);
            }
            using var document=JsonDocument.Parse(buffer.ToArray());
            var root=document.RootElement;
            if(root.ValueKind==JsonValueKind.Object)
            {
                if(!root.TryGetProperty("data",out root))
                    throw new CaptionApiException("模型列表格式不正确。");
            }
            if(root.ValueKind!=JsonValueKind.Array)throw new CaptionApiException("模型列表格式不正确。");
            var result=new List<string>();
            var seen=new HashSet<string>(StringComparer.Ordinal);
            foreach(var item in root.EnumerateArray())
            {
                deadline.Token.ThrowIfCancellationRequested();
                if(item.ValueKind!=JsonValueKind.Object ||
                    !item.TryGetProperty("id",out var field) || field.ValueKind!=JsonValueKind.String)continue;
                string? id=field.GetString();
                if(!ModelId(id,key) || NonChat(id!))continue;
                if(item.TryGetProperty("type",out var type) && type.ValueKind==JsonValueKind.String &&
                    NonChat(type.GetString()??""))continue;
                if(item.TryGetProperty("architecture",out var architecture) &&
                    architecture.ValueKind==JsonValueKind.Object &&
                    architecture.TryGetProperty("output_modalities",out var output) &&
                    output.ValueKind==JsonValueKind.Array && output.GetArrayLength()>0 &&
                    !output.EnumerateArray().Any(x=>x.ValueKind==JsonValueKind.String &&
                        string.Equals(x.GetString(),"text",StringComparison.OrdinalIgnoreCase)))continue;
                if(seen.Add(id!))result.Add(id!);
                if(result.Count>=ModelListCountLimit)break;
            }
            return result.AsReadOnly();
        }
        catch(OperationCanceledException) when(token.IsCancellationRequested){throw;}
        catch(OperationCanceledException){throw new CaptionApiException("模型列表响应超时，请稍后重试。");}
        catch(HttpRequestException){throw new CaptionApiException("无法连接模型服务，请检查网络和服务地址。");}
        catch(IOException){throw new CaptionApiException("读取模型列表失败。");}
        catch(JsonException){throw new CaptionApiException("模型列表格式不正确。");}
        catch(InvalidOperationException){throw new CaptionApiException("模型列表格式不正确。");}
    }

    private static bool ModelId(string? id,string key)
    {
        if(string.IsNullOrWhiteSpace(id) || id.Length>200 || id.Contains("://",StringComparison.Ordinal) ||
            id==key || key.Length>=8 && id.Contains(key,StringComparison.Ordinal))return false;
        return id.All(c=>char.IsAsciiLetterOrDigit(c) || c is '/' or ':' or '.' or '-' or '_' or '+' or '@');
    }

    // Restrict only clearly non-chat names. Vision/multimodal models can
    // still be valid if their output modalities include text.
    private static bool NonChat(string value)
    {
        string id=value.ToLowerInvariant();
        return id is "image" or "audio" or "speech" or "asr" or "tts" ||
            new[]{"embed","rerank","moderation","transcrib","whisper","text-to-speech","speech-to-text",
            "text_to_speech","speech_to_text","-tts","/tts","-audio","/audio","realtime","-live","/live",
            "dall-e","image-generation","image_generation","-image","/image","cogview","cogvideo","-asr","/asr"}
            .Any(id.Contains);
    }
}
