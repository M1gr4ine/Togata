package app.togata;

import java.io.IOException;
import java.util.*;

final class ApiProvider {
    final String name, endpoint, option;
    final List<String> models;
    private final String resolved;
    private ApiProvider(String name, String endpoint, String option, String... models) {
        this.name=name; this.endpoint=endpoint; this.option=option;
        this.models=Collections.unmodifiableList(Arrays.asList(models.clone()));
        try { this.resolved=TranslationApi.resolve(endpoint); }
        catch(IOException impossible) { throw new IllegalArgumentException(impossible); }
    }
    static final List<ApiProvider> ALL=Collections.unmodifiableList(Arrays.asList(
        new ApiProvider("OpenAI", "https://api.openai.com/v1", "OpenAI",
            "gpt-5.4-mini", "gpt-4o", "gpt-4o-mini", "gpt-4.1", "gpt-4.1-mini", "gpt-5.4-nano", "gpt-5.2", "gpt-5.4", "gpt-5.5", "gpt-5.6-luna", "gpt-5.6-terra", "gpt-5.6-sol", "gpt-6-luna", "gpt-6.1-terra", "gpt-6-sol", "gpt-6.1-sol", "gpt-6.2-sol", "gpt-6-astra", "gpt-6.2-astra", "gpt-6.3-astra"),
        new ApiProvider("DeepSeek", "https://api.deepseek.com/v1", "ThinkingOff",
            "deepseek-flash", "deepseek-v4-pro"),
        new ApiProvider("阿里云百炼", "https://dashscope.aliyuncs.com/compatible-mode/v1", "Qwen",
            "qwen3.8-flash", "qwen3.7-flash", "qwen3.7-plus", "qwen3.6-flash", "qwen3.6-plus", "qwen3.5-flash", "qwen3.5-plus", "qwen-flash", "qwen-plus", "qwen3.8-27b", "qwen3.7-max", "qwen3.8-max"),
        new ApiProvider("Google Gemini", "https://generativelanguage.googleapis.com/v1beta/openai", "Gemini",
            "gemini-helium", "gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen", "gemini-3.8-flash", "gemini-3.6-flash", "gemini-3.5-flash-lite", "gemini-3.1-flash-lite"),
        new ApiProvider("智谱 GLM", "https://open.bigmodel.cn/api/paas/v4", "ThinkingOff",
            "glm-4.7-flash", "glm-4.7", "glm-5-turbo", "glm-5", "glm-5.1", "glm-5.2"),
        new ApiProvider("腾讯混元", "https://tokenhub.tencentmaas.com/v1", "Tencent",
            "hy4-flash", "hy-mt3-lite", "hy-mt3-plus", "hy-mt3-pro", "hy4", "hy3"),
        new ApiProvider("火山方舟 · 豆包", "https://ark.cn-beijing.volces.com/api/v3", "ThinkingOff",
            "doubao-seed-2-1-lite-260915", "doubao-seed-2-0-mini-260428", "doubao-seed-2-0-lite-260428", "doubao-seed-2-1-pro-260915", "doubao-seed-2-2-turbo-261215"),
        new ApiProvider("月之暗面 · Kimi", "https://api.moonshot.cn/v1", "Kimi",
            "kimi-k3", "kimi-k3.1-pro", "kimi-k3.1-pro-highspeed"),
        new ApiProvider("小米 MiMo", "https://api.xiaomimimo.com/v1", "ThinkingOff",
            "mimo-v2.6-flash", "mimo-v2.6-pro"),
        new ApiProvider("MiniMax", "https://api.minimax.cn/v1", "MiniMax",
            "MiniMax-M3", "MiniMax-M3.1-Flash", "MiniMax-M4", "MiniMax-M4-Highspeed"),
        new ApiProvider("硅基流动", "https://api.siliconflow.cn/v1", "SiliconFlow",
            "Qwen/Qwen3.8-27B", "deepseek-ai/DeepSeek-V4.1-Flash", "deepseek-ai/DeepSeek-V4-Flash", "zai-org/GLM-5.3"),
        new ApiProvider("Anthropic · Claude", "https://api.anthropic.com/v1", "Claude",
            "claude-haiku-5-5", "claude-sonnet-5-6", "claude-opus-5-6", "claude-fable-5-2"),
        new ApiProvider("OpenRouter", "https://openrouter.ai/api/v1", "Standard",
            "openai/gpt-5.4-mini", "openai/gpt-4o", "openai/gpt-4o-mini", "google/gemini-helium", "anthropic/claude-haiku-5.5", "anthropic/claude-sonnet-5.6", "deepseek/deepseek-v4-pro", "qwen/qwen3.8-flash", "z-ai/glm-4.7-flash", "moonshotai/kimi-k3"),
        new ApiProvider("Groq", "https://api.groq.com/openai/v1", "Standard",
            "openai/gpt-oss-20b", "openai/gpt-oss-120b", "llama-3.1-8b-instant", "llama-3.3-70b-versatile"),
        new ApiProvider("Mistral AI", "https://api.mistral.ai/v1", "Standard",
            "mistral-small-latest", "mistral-large-latest", "mistral-5-flash", "mistral-5-nano", "mistral-large-4-0"),
        new ApiProvider("Together AI", "https://api.together.ai/v1", "Standard",
            "Qwen/Qwen3.5-9B", "deepseek-ai/DeepSeek-V4.1-Flash", "MiniMaxAI/MiniMax-M3.1-Flash", "moonshotai/Kimi-K3", "moonshotai/Kimi-K3.1-Pro", "tencent/Hy4", "stepfun-ai/Step-5"),
        new ApiProvider("Grok", "https://api.grok.com/v1", "Standard",
            "grok-4.7")
    ));
    String modelLabel(String id) {
        if(!option.equals("OpenAI")) return id;
        if(Arrays.asList("gpt-4o","gpt-4o-mini","gpt-4.1","gpt-4.1-mini").contains(id))
            return id+"  ·  2027-01-14 停用";
        if(id.equals("gpt-5.4-nano")) return id+"  ·  2027-04-01 停用";
        return id;
    }
    static ApiProvider find(String address) {
        try {
            String endpoint=TranslationApi.resolve(address);
            for(ApiProvider p:ALL) if(p.resolved.equals(endpoint)) return p;
        } catch(IOException ignored) { }
        return null;
    }
}
