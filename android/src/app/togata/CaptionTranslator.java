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
    private final Playback owner;
    private final java.util.function.Function<String,Service> services;
    private final Map<String,String> cache=new LinkedHashMap<>();
    private String track="",language="",endpoint="";
    private Service service;
    private Future<?> job;

    CaptionTranslator(Playback owner){this(owner,CaptionTranslator::connect);}
    CaptionTranslator(Playback owner,java.util.function.Function<String,Service> services){
        this.owner=owner;this.services=services;
    }
    String label(){return service==null?"关":endpoint.isEmpty()?"设备端":"在线";}
    void close(){
        cancel();cache.clear();track=language=endpoint="";
    }
    private void cancel(){
        if(job!=null)job.cancel(true);
        if(service!=null)service.cancel();
        service=null;job=null;
    }
    void seek(){
        if(service==null)return;
        cancel();service=services.apply(endpoint);
    }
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
    String display(String text,List<Captions.Line> rows,long time){
        if(service==null)return text;
        if(!owner.translatable()||!track.equals(owner.translationKey())||!endpoint.isEmpty()&&!owner.onlineText()){close();return text;}
        if(job==null&&owner.a.foreground&&!owner.suspended&&owner.wantsPlayback()){
            Service running=service;
            List<String> batch=pending(text,rows,time,cache,!endpoint.isEmpty());
            String lang=language;
            if(!batch.isEmpty())job=owner.fetch.submit(()->{
                try{
                    List<String> result=running.apply(owner.a.getApplicationContext(),lang,batch);
                    owner.a.ui.post(()->{
                        if(service!=running)return;
                        job=null;
                        for(int i=0;i<batch.size();i++)cache.put(batch.get(i),result.get(i));
                        while(cache.size()>512)cache.remove(cache.keySet().iterator().next());
                    });
                }catch(Exception e){
                    owner.a.ui.post(()->{
                        if(service!=running)return;
                        String failed=endpoint.isEmpty()?"设备缺少可用的翻译服务或语言包":"无法使用翻译服务";
                        close();owner.a.notice(failed+"，已保留原文");
                    });
                }
            });
        }
        return cache.getOrDefault(text,text);
    }
}
