package app.togata;

import android.content.Context;
import java.util.*;
import java.util.concurrent.*;

/** One explicitly chosen subtitle track per session. No persisted text, endpoints or job queue. */
final class CaptionTranslator {
    interface Service {
        List<String> apply(Context context,String language,List<String> cues)throws Exception;
        void cancel();
    }
    private static final class Remote implements Service {
        private final String url;
        private final Net.Transfer http=new Net.Transfer();
        Remote(String url){this.url=url;}
        public void cancel(){http.cancel();}
        public List<String> apply(Context context,String lang,List<String> cues)throws Exception{
            return http.translate(url,lang,cues);
        }
    }
    private static final class Api implements Service {
        private final TranslationProfiles.Profile profile;
        private TranslationApi client;
        private boolean cancelled;
        Api(TranslationProfiles.Profile profile){this.profile=profile;}
        public synchronized void cancel(){cancelled=true;if(client!=null)client.cancel();}
        public List<String> apply(Context context,String lang,List<String> cues)throws Exception{
            TranslationApi request;
            synchronized(this){
                if(cancelled)throw new java.io.IOException();
                client=request=new TranslationApi(profile.endpoint,profile.model,profile.key);
            }
            return request.translate(cues);
        }
    }
    private final Playback owner;
    private final java.util.function.Function<String,Service> services;
    private final java.util.function.Function<TranslationProfiles.Profile,Service> apiServices;
    private final Map<String,String> cache=new LinkedHashMap<>();
    private String track="",language="",endpoint="";
    private Service service;
    private Future<?> job;
    private TranslationProfiles.Profile profile;

    CaptionTranslator(Playback owner){this(owner,CaptionTranslator::connect);}
    CaptionTranslator(Playback owner,java.util.function.Function<String,Service> services){this(owner,services,Api::new);}
    CaptionTranslator(Playback owner,java.util.function.Function<String,Service> services,
            java.util.function.Function<TranslationProfiles.Profile,Service> apiServices){
        this.owner=owner;this.services=services;this.apiServices=apiServices;
    }
    String label(){return service==null?"关":profile!=null?"API · "+profile.name:endpoint.isEmpty()?"设备端":"在线";}
    void close(){
        cancel();cache.clear();track=language=endpoint="";profile=null;
    }
    private void cancel(){
        if(job!=null)job.cancel(true);
        if(service!=null)service.cancel();
        service=null;job=null;
    }
    void seek(){
        if(service==null)return;
        cancel();service=profile==null?services.apply(endpoint):apiServices.apply(profile);
    }
    void pause(){if(profile!=null&&job!=null)seek();}
    private static Service connect(String endpoint){
        if(!endpoint.isEmpty())return new Remote(endpoint);
        return android.os.Build.VERSION.SDK_INT>=31?new DeviceTranslate():null;
    }
    void start(String address,String expected){
        close();
        if(!owner.active||owner.paused||owner.suspended||!owner.started||!owner.translatable()
            ||!expected.equals(owner.translationKey())||!address.isEmpty()&&!owner.onlineText()){
            owner.a.notice("请先选择可翻译的外语字幕");return;
        }
        track=expected;language=owner.language();endpoint=address;service=services.apply(endpoint);
        owner.a.notice(service==null?"系统不支持设备端翻译":"已开启中文翻译 · "+label());
    }
    void startApi(TranslationProfiles.Profile selected,String expected){
        if(selected==null||!owner.active||owner.paused||owner.suspended||!owner.started||
                !owner.apiTranslatable()||!expected.equals(owner.translationKey())){
            owner.a.notice("请先选择可翻译的文字字幕");return;
        }
        close();
        track=expected;language=owner.apiLanguage();profile=selected;service=apiServices.apply(selected);
        owner.a.notice("已开启字幕预译 · "+selected.name);
    }
    static List<String> pending(String text,List<Captions.Line> rows,long time,Map<String,String> cache,boolean remote){
        Set<String> next=new LinkedHashSet<>();
        if(!text.isEmpty()&&!cache.containsKey(text)&&(!remote||SubtitlePolicy.transferable(text)))next.add(text);
        int lo=0,hi=rows.size();
        while(lo<hi){int mid=(lo+hi)>>>1;if(rows.get(mid).start<=time)lo=mid+1;else hi=mid;}
        for(int i=lo;i<Math.min(rows.size(),lo+16)&&next.size()<8;i++){
            Captions.Line cue=rows.get(i);
            if(cue.start>time+25000)break;
            if(!cache.containsKey(cue.text)&&(!remote||SubtitlePolicy.transferable(cue.text)))next.add(cue.text);
        }
        return new ArrayList<>(next);
    }
    // Chinese dialogue is already the requested output. Preserve Japanese and Korean
    // containing Han characters when their phonetic scripts are present.
    static boolean chinese(String text){
        boolean han=false,other=false;
        for(int i=0;i<text.length();){
            int c=text.codePointAt(i);i+=Character.charCount(c);
            Character.UnicodeScript script=Character.UnicodeScript.of(c);
            if(script==Character.UnicodeScript.HAN)han=true;
            if(script==Character.UnicodeScript.HIRAGANA||script==Character.UnicodeScript.KATAKANA||
                script==Character.UnicodeScript.HANGUL)other=true;
        }
        return han&&!other;
    }
    static List<String> apiPending(String text,List<Captions.Line> rows,long time,Map<String,String> cache,String language){
        Set<String> batch=new LinkedHashSet<>();
        boolean cjkForeign=language.equals("ja")||language.equals("ko");
        if(!text.isEmpty()&&!cache.containsKey(text)&&(cjkForeign||!chinese(text))&&SubtitlePolicy.transferable(text))batch.add(text);
        long previousEnd=time;
        int lo=0,hi=rows.size();
        while(lo<hi){int mid=(lo+hi)>>>1;if(rows.get(mid).start<=time)lo=mid+1;else hi=mid;}
        for(int i=Math.max(0,lo-5);i<lo;i++)if(rows.get(i).end>time)previousEnd=Math.max(previousEnd,rows.get(i).end);
        for(int i=lo;i<rows.size();i++){
            Captions.Line row=rows.get(i);
            if(row.start>time+20000||row.start-previousEnd>6000||batch.size()>=8)break;
            previousEnd=Math.max(previousEnd,row.end);
            if(!cache.containsKey(row.text)&&(cjkForeign||!chinese(row.text))&&SubtitlePolicy.transferable(row.text))batch.add(row.text);
        }
        return new ArrayList<>(batch);
    }
    private boolean stillUpcoming(String text,List<Captions.Line> rows){
        if(rows.isEmpty())return text.equals(owner.embeddedText);
        long now=owner.position()-owner.subtitleOffset;
        for(Captions.Line cue:rows)if(cue.end>now&&cue.text.equals(text))return true;
        return false;
    }
    String display(String text,List<Captions.Line> rows,long time){
        if(service==null)return text;
        if(!(profile==null?owner.translatable():owner.apiTranslatable())||!track.equals(owner.translationKey())||
                profile==null&&!endpoint.isEmpty()&&!owner.onlineText()){close();return text;}
        if(profile!=null&&!owner.wantsPlayback())pause();
        if(job==null&&owner.a.foreground&&!owner.suspended&&owner.wantsPlayback()){
            Service running=service;
            List<String> batch=profile==null?pending(text,rows,time,cache,!endpoint.isEmpty()):apiPending(text,rows,time,cache,language);
            String lang=language;
            if(!batch.isEmpty())job=owner.fetch.submit(()->{
                try{
                    List<String> result=running.apply(owner.a.getApplicationContext(),lang,batch);
                    owner.a.ui.post(()->{
                        if(service!=running)return;
                        job=null;
                        if(profile!=null&&(!owner.a.foreground||!owner.wantsPlayback())){pause();return;}
                        if(profile!=null&&(!owner.apiTranslatable()||!track.equals(owner.translationKey()))){close();return;}
                        if(result==null||result.size()!=batch.size()){close();owner.a.notice("翻译结果无效，已保留原文");return;}
                        for(int i=0;i<batch.size();i++)if(profile==null||stillUpcoming(batch.get(i),rows))
                            cache.put(batch.get(i),result.get(i));
                        while(cache.size()>512)cache.remove(cache.keySet().iterator().next());
                    });
                }catch(Exception e){
                    owner.a.ui.post(()->{
                        if(service!=running)return;
                        String failed=profile!=null?"无法使用 API 翻译":endpoint.isEmpty()?"设备缺少可用的翻译服务或语言包":"无法使用翻译服务";
                        close();owner.a.notice(failed+"，已保留原文");
                    });
                }
            });
        }
        return cache.getOrDefault(text,text);
    }
}
