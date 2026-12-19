package app.togata;

import android.content.*;
import android.graphics.*;
import android.net.Uri;
import android.text.*;
import android.view.View;
import android.widget.*;
import java.io.*;
import java.util.*;
import java.util.concurrent.*;
import java.util.function.Consumer;
import org.json.JSONArray;
import static app.togata.Style.*;

/** One player, one timebase. No independent animation clock or background polling. */
final class CommentLayer extends View {
    static final int FILE_COMMENTS=81,FILE_TRACK=82;
    private static final String[] LEVEL={"稀疏","适中","密集"};
    private final PlayerPage page;
    private final Playback e;
    private final MainActivity a;
    private final SharedPreferences prefs;
    private final Paint brush=new Paint(Paint.ANTI_ALIAS_FLAG);
    private final float[] right=new float[10],measure=new float[1];
    private List<Comments.Item> items=Collections.emptyList();
    private List<Comments.Feed> feeds=Collections.emptyList();
    private Comments.Feed selected;
    private int offset,density,ticket,trackTicket;
    private boolean enabled,automatic,busy,indexed,requested;
    private String source="";
    private Future<?> job;
    private Net.Transfer transfer;
    CommentLayer(PlayerPage page){
        super(page.a);this.page=page;a=page.a;e=page.e;prefs=a.library.prefs;
        setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO);
        density=Math.max(0,Math.min(2,prefs.getInt("dmDensity",1)));
        offset=prefs.getInt("dmOffset/"+page.f.key(),0);
        brush.setTypeface(Typeface.create("sans-serif-medium",Typeface.NORMAL));
        brush.setShadowLayer(a.dp(2),0,a.dp(1),Color.BLACK);
    }
    void button(){
        page.hud.comments(enabled);invalidate();
    }
    void pause(){
        ++trackTicket;
        if(busy&&enabled&&items.isEmpty()){enabled=false;requested=false;button();}
        cancelFeed();
    }
    void switched(boolean same){
        boolean pending=enabled&&(items.isEmpty()||!same);
        cancelFeed();
        if(!same){items=Collections.emptyList();selected=null;source="";automatic=false;}
        requested=pending;
    }
    private void cancelFeed(){
        if(transfer!=null)transfer.cancel();transfer=null;
        ++ticket;
        if(job!=null)job.cancel(true);job=null;busy=false;
        invalidate();
    }
    private boolean current(){return a.page==page&&!a.isDestroyed();}
    private int seconds(){return (int)(page.duration()/1000L);}
    private void on(boolean show){
        enabled=show;
        if(!show){requested=false;cancelFeed();}
        button();
    }
    void toggle(){
        if(enabled){on(false);return;}
        on(true);requested=true;
        if(!e.started)a.notice("出画后加载弹幕");
        tick();
    }
    private interface Work<T>{T run(Net.Transfer http)throws Exception;}
    private <T> void read(Work<T> work,Consumer<T> success,String error){
        cancelFeed();Net.Transfer http=transfer=new Net.Transfer();
        final int id=++ticket;busy=true;
        job=e.fetch.submit(()->{
            try{
                T data=work.run(http);
                a.ui.post(()->{
                    if(!current()||id!=ticket)return;
                    busy=false;success.accept(data);
                });
            }catch(Exception ex){
                a.ui.post(()->{
                    if(!current()||id!=ticket)return;
                    busy=false;requested=false;if(items.isEmpty())on(false);
                    a.notice(error);
                });
            }
        });
    }
    private void index(Runnable next){
        int length=seconds();
        read(http->Comments.index(new JSONArray(a.asset("comments.json")),page.f,length),
            list->{feeds=list;indexed=true;next.run();},"未能读取内置索引，请手动选择来源");
    }
    void tick(){
        if(!a.foreground||!e.started||e.player==null){if(enabled)invalidate();return;}
        if(enabled&&!page.dragging&&!items.isEmpty())invalidate();
        if(busy||!enabled)return;
        if(!indexed&&requested){index(this::tick);return;}
        if(automatic&&selected!=null&&!selected.matches(seconds())){
            items=Collections.emptyList();source="";selected=null;requested=true;
        }
        if(!requested)return;
        requested=false;
        if(!items.isEmpty())return;
        Comments.Feed best=null;
        for(Comments.Feed f:feeds)if(f.matches(seconds())&&
            (best==null||Math.abs(f.duration-seconds())<Math.abs(best.duration-seconds())))best=f;
        if(best==null){on(false);menu();}
        else choose(best,true);
    }
    private void apply(List<Comments.Item> next,String label,Comments.Feed feed,boolean auto){
        selected=feed;automatic=auto;items=next;source=label;requested=false;on(true);
        a.notice("已载入 "+next.size()+" 条弹幕");
    }
    private void choose(Comments.Feed f,boolean auto){
        if(!e.started||!a.foreground){a.notice("请在出画后选择来源");return;}
        if(!auto&&!f.matches(seconds())){
            Sheet confirm=new Sheet(a,"片长不一致");
            confirm.body("当前影片 "+Comments.format(seconds())+"，该分 P "+Comments.format(f.duration)+"。弹幕可能不同步。");
            confirm.row("仍然载入","",()->load(f,false));
            confirm.row("取消","",()->{});confirm.show();
        }else load(f,auto);
    }
    private void load(Comments.Feed f,boolean auto){
        read(http->Comments.fetch(f,http),data->apply(data,f.name(),f,auto),"未读到 B 站弹幕，可更换来源或导入文件");
    }
    private void pages(List<Comments.Feed> list,int pageNumber){
        String[] values=new String[list.size()];int active=-1;
        for(int i=0;i<values.length;i++){
            Comments.Feed f=list.get(i);
            values[i]=Film.join(f.name(),f.matches(seconds())?"":"片长不同");
            if(pageNumber>0?f.page==pageNumber:selected!=null&&selected.cid==f.cid)active=i;
        }
        a.choices("选择弹幕来源",values,active,i->choose(list.get(i),false));
    }
    void menu(){
        if(!indexed&&!busy&&e.started){index(this::menu);return;}
        Sheet s=new Sheet(a,"弹幕");
        if(!source.isEmpty())s.body(Film.join(source,items.size()+" 条"));
        else if(!e.started)s.body("影片出画后可在线加载，也可以先导入本地文件。");
        else if(indexed&&feeds.isEmpty())s.body("暂未收录本片。可用 BV 号、公开链接或本地文件。");
        if(!items.isEmpty()||enabled||!indexed||feeds.stream().anyMatch(f->f.matches(seconds())))s.row(enabled?"关闭弹幕":"开启弹幕",busy?"载入中":"",this::toggle);
        if(!feeds.isEmpty())s.row("本片弹幕",feeds.size()+" 个分 P",()->pages(feeds,0));
        s.row("从 B 站读取","BV 号或链接",()->input(false));
        s.row("从兼容服务读取","弹弹 v2",()->input(true));
        s.row("导入弹幕文件","XML / JSON",()->pick(FILE_COMMENTS));
        a.rule(s.content,20);
        s.row("显示密度",LEVEL[density],()->a.choices("显示密度",LEVEL,density,n->{
            density=n;prefs.edit().putInt("dmDensity",n).apply();invalidate();
        }));
        s.row("弹幕时间",delta(offset),()->timing(true));s.show();
    }
    private void episode(String address,String label){
        if(!e.started||!a.foreground){a.notice("请在出画后选择来源");return;}
        read(http->Comments.parse(http.get(Comments.service(address),Comments.MAX).data),
            data->apply(data,label,null,false),"服务不可用或弹幕为空");
    }
    private void input(boolean service){
        if(!e.started){a.notice("请在出画后选择来源");return;}
        Sheet s=new Sheet(a,service?"弹弹兼容服务":"B 站视频");
        s.body(service?"填写获准访问的 HTTPS 服务根地址，点确认后仅向该服务发送本片片名。也可以直接填写 /api/v2/comment/剧集编号 的完整地址，不发送片名。":
            "支持 BV、av、ep 号或哔哩哔哩完整视频链接，仅查询公开分 P 和弹幕。");
        EditText field=a.add(s.content,a.pad(new EditText(a),20,8,20,12),F,W);
        field.setSingleLine(true);field.setHint(service?"https://…/api/v2/":"BV…");
        field.setTextSize(16);field.setTextColor(a.PAPER);field.setHintTextColor(a.DIM);
        field.setInputType(InputType.TYPE_CLASS_TEXT|InputType.TYPE_TEXT_VARIATION_URI|InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        field.setFilters(new InputFilter[]{new InputFilter.LengthFilter(2048)});
        field.setImportantForAutofill(IMPORTANT_FOR_AUTOFILL_NO);
        s.row(service?"确认搜索或读取":"选择分 P","",()->{
            if(!e.started||!a.foreground)return;
            String value=field.getText().toString();
            try{
                if(service){
                    if(value.contains("/comment/")){
                        episode(Comments.service(value),"弹弹兼容服务");return;
                    }
                    String base=Comments.root(value);
                    read(http->Comments.search(base,page.f.title,http),results->{
                        String[] values=new String[results.size()];
                        for(int i=0;i<values.length;i++)values[i]=results.get(i).label;
                        a.choices("选择剧集",values,-1,n->{
                            Comments.Episode chosen=results.get(n);
                            episode(base+"comment/"+chosen.number,Film.join("弹弹",chosen.label));
                        });
                    },"服务暂不可用，或没有匹配结果");
                }else{
                    String[] info=Comments.parseBv(value);
                    read(http->Comments.pages(info[0],http),list->pages(list,Integer.parseInt(info[1])),"未能读取公开分 P");
                }
            }catch(Exception invalid){a.notice(service?"请填写有效的 HTTPS 弹幕地址":"请检查 BV 号或完整视频链接");}
        });s.show();
    }
    private void pick(int code){
        Intent intent=new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
            .setType("*/*").addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        try{a.startActivityForResult(intent,code);}
        catch(ActivityNotFoundException ex){a.notice("找不到可用的文件选择器");}
    }
    private byte[] file(Uri uri,int limit)throws IOException{
        try(InputStream in=a.getContentResolver().openInputStream(uri)){
            if(in==null)throw new IOException();
            return Net.read(in,limit,false);
        }
    }
    void imported(int code,Uri uri){
        if(uri==null||!"content".equals(uri.getScheme())){a.notice("请选择文档文件");return;}
        if(code==FILE_COMMENTS){
            read(http->Comments.parse(file(uri,Comments.MAX)),data->apply(data,"本地弹幕",null,false),
                "无法读取弹幕，请选择 4 MB 内的 B 站 XML 或弹弹 JSON");
        }else if(code==FILE_TRACK){
            int id=++trackTicket;
            e.fetch.submit(()->{
                try{
                    List<Captions.Line> data=Captions.parse(Captions.decode(file(uri,Captions.MAX)));
                    a.ui.post(()->{if(current()&&id==trackTicket){
                        e.imported=data;e.loadSubtitle(-3);a.notice("已导入本地字幕");
                    }});
                }catch(Exception ex){a.ui.post(()->{if(current()&&id==trackTicket)
                    a.notice("无法读取字幕，请选择 3 MB 内的 SRT、VTT 或 ASS / SSA");});}
            });
        }
    }
    private void track(int index){
        ++trackTicket;e.loadSubtitle(index);
        if(index>=-2)prefs.edit().putInt("sub/"+page.f.key(),index).apply();
        page.show(true);
    }
    private void translate(){
        if(!current()||!e.started){a.notice("出画后可选择翻译");return;}
        Sheet s=new Sheet(a,"自动翻译为中文");
        if(!e.translatable()){
            s.body(e.nativeChinese()?"本片已有中文字幕，可在字幕菜单中直接选择。":
                "请先选择带语言标记的外语文字轨。暂不支持画面内的文字、语音和导入文件。");
        }else{
            String key=e.translationKey();
            s.body("当前字幕  "+e.subtitleName()+"\n译文沿用原时间轴，翻译失败时显示原文。仅本次选轨有效。");
            if(android.os.Build.VERSION.SDK_INT>=31)
                s.row("使用设备端翻译","需已有语言包",()->e.translation.start("",key));
            else s.body("设备端翻译需要 Android 12 或更高版本。");
            if(e.onlineText())s.row("设置在线翻译","LibreTranslate",()->translateOnline(key));
            else s.body("随包字幕只支持设备端翻译。");
        }
        if(!e.translation.label().equals("关"))s.row("关闭翻译","",e.translation::close);
        s.show();
    }
    private void translateOnline(String key){
        Sheet s=new Sheet(a,"在线翻译");
        s.body("填写你信任的免密 HTTPS 服务地址。开启后会向它发送本条在线字幕的原文和语言，每次最多 8 句。服务方可能保留请求。应用不保存地址或译文。");
        EditText field=a.add(s.content,a.pad(new EditText(a),20,8,20,12),F,W);
        field.setSingleLine(true);field.setHint("https://…/translate");field.setTextColor(a.PAPER);field.setHintTextColor(a.DIM);
        field.setInputType(InputType.TYPE_CLASS_TEXT|InputType.TYPE_TEXT_VARIATION_URI|InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        field.setFilters(new InputFilter[]{new InputFilter.LengthFilter(1024)});field.setImportantForAutofill(IMPORTANT_FOR_AUTOFILL_NO);
        field.setSaveEnabled(false);
        s.row("同意发送并开启翻译","",()->{
            if(!current())return;
            try{e.translation.start(SubtitlePolicy.endpoint(field.getText().toString()),key);}
            catch(IOException invalid){a.notice("请填写公开 HTTPS 服务地址，不要带密钥或参数");}
        });
        s.row("取消","",()->{});s.show();
    }
    void subtitles(){
        Sheet s=new Sheet(a,"字幕");
        s.row("自动优先中文与 CC",e.subtitle==-2?"已选":"",()->track(-2));
        for(int i=0;i<page.f.subtitles.size();i++){
            int n=i;
            Source sub=page.f.subtitles.get(i);
            String label=sub.url.startsWith("subtitles/")?"随包":"在线";
            s.row(sub.label,e.hls==null&&e.localTrack==i&&e.embeddedLabel.isEmpty()?"使用中":label,()->track(n));
        }
        for(HlsText.Track t:e.hlsTracks())
            s.row(t.label,e.hls!=null&&e.hls.track==t?"使用中":"WebVTT",()->{e.hlsChoice=t.label;track(-5);});
        for(Playback.Embedded t:new ArrayList<>(e.embedded))
            s.row(t.label,e.embeddedLabel.equals(t.label)?"使用中":"内封",()->{e.embeddedChoice=t.label;track(-4);});
        if(!e.imported.isEmpty())s.row("本地字幕",e.subtitle==-3?"使用中":"",()->track(-3));
        if(page.f.subtitles.isEmpty()&&e.hlsTracks().isEmpty()&&e.embedded.isEmpty()&&e.imported.isEmpty())
            s.body(e.started?"未检测到可用字幕，可手动导入。":"出画后可检查内封字幕。");
        s.row("自动翻译为中文",e.translation.label(),this::translate);
        s.row("导入字幕","SRT / VTT / ASS",()->pick(FILE_TRACK));
        if(e.embeddedLabel.isEmpty()&&(e.hls!=null||e.localTrack>=0||e.subtitle==-3))
            s.row("字幕时间",delta(e.subtitleOffset),()->timing(false));
        s.row("关闭字幕",e.subtitle==-1?"已选":"",()->track(-1));s.show();
    }
    private String delta(int ms){return ms==0?"同步":(ms>0?"延后 ":"提前 ")+Math.abs(ms)/1000f+" 秒";}
    private void timing(boolean dm){
        int old=dm?offset:e.subtitleOffset;
        int[] steps={-5000,-1000,-500,0,500,1000,5000};
        String[] entries=new String[steps.length];
        for(int i=0;i<entries.length;i++)entries[i]=steps[i]==0?"恢复同步":delta(steps[i]);
        a.choices(Film.join(dm?"弹幕时间":"字幕时间",delta(old)),entries,-1,i->{
            int value=steps[i]==0?0:Math.max(-120000,Math.min(120000,old+steps[i]));
            if(dm)offset=value;else e.subtitleOffset=value;
            prefs.edit().putInt((dm?"dmOffset/":"subOffset/")+page.f.key(),value).apply();
            invalidate();a.notice(delta(value));
        });
    }
    @Override protected void onDraw(Canvas canvas){
        if(!enabled||items.isEmpty()||!a.foreground||!e.started||e.player==null||page.dragging)return;
        int w=getWidth(),h=getHeight(),top=a.dp(page.visible?page.hud.visibleTop:6);
        int size=a.dp(page.full?18:14),line=size+a.dp(7);
        // Always reserve the lower third and the actual caption area.
        int bottom=Math.min(h*2/3,h-Math.max(page.caption.getHeight(),a.dp(page.visible?74:44)));
        int lanes=Math.min((bottom-top)/line,density==0?2:density==1?5:9);
        if(w<=0||lanes<=0)return;
        brush.setTextSize(size);Arrays.fill(right,-w);
        long now=e.position()-offset;
        int end=Comments.lowerBound(items,now+1),from=Math.max(end-240,Comments.lowerBound(items,now-9800));
        boolean active=false;
        for(int i=from;i<end;i++){
            Comments.Item c=items.get(i);long age=now-c.ms;
            boolean fixed=c.mode==4||c.mode==5;
            if(fixed&&age>3600)continue;
            int lane=fixed?(c.mode==4?lanes-1:0):i%lanes;
            float x=w*(1-age/5000f);
            if(!fixed&&(x<-.92f*w||x<right[lane]+size))continue;
            int length=brush.breakText(c.text,true,.92f*w,measure);
            if(length<1)continue;
            if(fixed){
                x=(w-measure[0])/2;
                if(right[lane]>-w)continue;
            }
            if(x+measure[0]<0)continue;
            right[lane]=fixed?w:x+measure[0];
            brush.setColor(c.color);brush.setAlpha(222);
            canvas.drawText(c.text,0,length,x,top+lane*line+size,brush);
            active=true;
        }
        if(active&&e.player.isPlaying())postInvalidateDelayed(25);
    }
}
