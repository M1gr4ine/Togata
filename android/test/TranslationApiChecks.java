package app.togata;

import java.io.IOException;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicReference;
import okhttp3.*;
import okio.Buffer;
import org.json.*;

final class TranslationApiChecks {
    static void ok(boolean value) { if(!value)throw new AssertionError(); }
    static void rejected(Action action) throws Exception { try {action.run();throw new AssertionError();}catch(IOException expected){} }
    interface Action { void run() throws Exception; }
    static final class Fake implements Interceptor {
        Request request; String response; int status=200, count;
        Fake(String response){this.response=response;}
        public Response intercept(Chain chain) throws IOException {
            request=chain.request(); count++;
            return new Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(status).message("fake")
                .body(ResponseBody.create(MediaType.parse("application/json"),response)).build();
        }
        JSONObject body() throws Exception { Buffer b=new Buffer();request.body().writeTo(b);return new JSONObject(b.readUtf8()); }
        OkHttpClient client(){return new OkHttpClient.Builder().addInterceptor(this).build();}
    }
    static void run() throws Exception {
        ok(ApiProvider.ALL.size()==17);
        int total=0;Set<String> endpoints=new HashSet<>();
        for(ApiProvider p:ApiProvider.ALL){total+=p.models.size();ok(endpoints.add(TranslationApi.resolve(p.endpoint)));ok(ApiProvider.find(p.endpoint)==p);}
        ok(total==103);ok(ApiProvider.find("https://example.com/v1")==null);
        ok(ApiProvider.find("https://api.openai.com.evil.test/v1")==null);
        ok(ApiProvider.find("not a url")==null);
        ok(ApiProvider.ALL.get(0).modelLabel("gpt-4o").contains("停用"));
        ok(TranslationApi.resolve("https://example.com/").equals("https://example.com/v1/chat/completions"));
        ok(TranslationApi.resolve("https://example.com/abc/").equals("https://example.com/abc/chat/completions"));
        for(String x:Arrays.asList("http://example.com","https://u:p@example.com","https://example.com?q=x","https://example.com/#x","https://example.com\r\nX: x"))rejected(()->TranslationApi.resolve(x));
        String answer="{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"translations\\\":[{\\\"id\\\":1,\\\"text\\\":\\\"乙\\\"},{\\\"id\\\":0,\\\"text\\\":\\\"甲\\\"}]}\"}}]}";
        Fake fake=new Fake(answer);TranslationApi api=new TranslationApi("https://api.openai.com/v1","gpt-4o","sample-secret",fake.client());
        ok(api.translate(Arrays.asList("one","two")).equals(Arrays.asList("甲","乙")));
        ok(fake.count==1 && fake.request.url().toString().equals("https://api.openai.com/v1/chat/completions"));
        ok(fake.request.header("Authorization").equals("Bearer sample-secret"));
        JSONObject sent=fake.body();ok(sent.getInt("max_completion_tokens")==2048);ok(!sent.getBoolean("stream"));
        ok(sent.getJSONArray("messages").getJSONObject(1).getString("content").contains("one"));
        fake.response=answer.replace("\\\"id\\\":1","\\\"id\\\":0");
        rejected(()->api.translate(Arrays.asList("one","two")));
        rejected(()->api.translate(Collections.nCopies(9,"x")));
        rejected(()->new TranslationApi("https://example.com","x","bad\r\nkey",fake.client()));
        fake.status=401;try{api.translate(Arrays.asList("one"));throw new AssertionError();}catch(IOException e){ok(!e.getMessage().contains("sample-secret"));}
        fake.status=200;fake.response="{\"data\":[{\"id\":\"text-model\"},{\"id\":\"text-model\"},{\"id\":\"embed-model\"},{\"id\":\"sample-secret\"},{\"id\":\"vision-model\",\"architecture\":{\"output_modalities\":[\"image\"]}}]}";
        ok(api.models().equals(Arrays.asList("text-model")));ok(fake.request.method().equals("GET"));ok(fake.request.body()==null);
        Fake deep=new Fake("[]");TranslationApi deepApi=new TranslationApi("https://api.deepseek.com/v1","deepseek-flash","synthetic",deep.client());
        deepApi.models();ok(deep.request.url().toString().equals("https://api.deepseek.com/models"));
        Fake silicon=new Fake("[]");new TranslationApi("https://api.siliconflow.cn/v1","Qwen/Qwen3.8-27B","synthetic",silicon.client()).models();
        ok(silicon.request.url().toString().equals("https://api.siliconflow.cn/v1/models?sub_type=chat"));
        deep.response=answer;deepApi.translate(Arrays.asList("one","two"));ok(deep.body().getJSONObject("thinking").getString("type").equals("disabled"));
        Fake hy=new Fake(answer);new TranslationApi("https://tokenhub.tencentmaas.com/v1","hy-mt3-lite","synthetic",hy.client()).translate(Arrays.asList("one","two"));
        ok(hy.body().getJSONArray("messages").length()==1);
        Fake custom=new Fake(answer);new TranslationApi("https://api.deepseek.com.evil.test/v1","deepseek-flash","synthetic",custom.client()).translate(Arrays.asList("one","two"));ok(!custom.body().has("thinking"));
        for(ApiProvider p:ApiProvider.ALL) {
            Fake f=new Fake(answer);String model=p.models.get(0);
            new TranslationApi(p.endpoint,model,"synthetic",f.client()).translate(Arrays.asList("one","two"));
            JSONObject body=f.body();ok(body.getString("model").equals(model));
            switch(p.option) {
                case "OpenAI":ok(body.getInt("max_completion_tokens")==2048);break;
                case "ThinkingOff":case "Tencent":ok(body.getJSONObject("thinking").getString("type").equals("disabled"));break;
                case "Qwen":case "SiliconFlow":ok(!body.getBoolean("enable_thinking"));break;
                case "Kimi":case "Gemini":ok(body.has("reasoning_effort"));break;
                case "MiniMax":ok(body.getJSONObject("thinking").getString("type").equals("disabled"));break;
                case "Claude":ok(body.getInt("max_tokens")==2048);break;
            }
        }
        fake.status=302;rejected(()->api.models());ok(fake.count==5);
        api.cancel();rejected(()->api.models());rejected(()->api.translate(Arrays.asList("one")));ok(fake.count==5);
        rejected(()->TranslationApi.parseTranslations(answer+" extra",2));
        Fake oversized=new Fake(new String(new char[128*1024+1]).replace('\0','x'));
        rejected(()->new TranslationApi("https://example.com","chat","synthetic",oversized.client()).translate(Arrays.asList("one")));
        CountDownLatch started=new CountDownLatch(1), release=new CountDownLatch(1);
        OkHttpClient waiting=new OkHttpClient.Builder().addInterceptor(chain->{
            started.countDown(); try { if(!release.await(3,TimeUnit.SECONDS))throw new IOException("test timeout"); }
            catch(InterruptedException e){throw new IOException("interrupted");}
            if(chain.call().isCanceled())throw new IOException("cancelled");
            return new Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(200).message("fake")
                .body(ResponseBody.create(MediaType.parse("application/json"),answer)).build();
        }).build();
        TranslationApi pending=new TranslationApi("https://example.com","chat","synthetic",waiting);
        AtomicReference<Throwable> outcome=new AtomicReference<>();
        Thread worker=new Thread(()->{try{pending.translate(Arrays.asList("one","two"));}catch(Throwable e){outcome.set(e);}});
        worker.start();ok(started.await(3,TimeUnit.SECONDS));pending.cancel();release.countDown();worker.join(3000);
        ok(!worker.isAlive() && outcome.get() instanceof IOException);rejected(()->pending.models());
        System.out.println("PASS Android API presets, isolation, requests, strict IDs and model discovery");
    }
}
