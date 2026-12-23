package app.togata;

import android.content.*;
import android.net.Uri;
import android.text.*;
import android.view.View;
import android.widget.EditText;
import java.io.*;
import java.util.*;
import static app.togata.Style.*;

final class SubtitleMenu {
    static final int FILE_TRACK=82;
    private final PlayerPage page;
    private final Playback e;
    private final MainActivity a;
    private final SharedPreferences prefs;
    private int trackTicket;

    SubtitleMenu(PlayerPage page){
        this.page=page;a=page.a;e=page.e;prefs=a.library.prefs;
    }
    void cancelImport(){++trackTicket;}
    private boolean current(){return a.page==page&&!a.isDestroyed();}
    private void pick(){
        Intent intent=new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
            .setType("*/*").addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        try{a.startActivityForResult(intent,FILE_TRACK);}
        catch(ActivityNotFoundException ex){a.notice("找不到可用的文件选择器");}
    }
    private byte[] file(Uri uri)throws IOException{
        try(InputStream in=a.getContentResolver().openInputStream(uri)){
            if(in==null)throw new IOException();
            return Net.read(in,Captions.MAX,false);
        }
    }
    void imported(Uri uri){
        if(uri==null||!"content".equals(uri.getScheme())){a.notice("请选择文档文件");return;}
        int id=++trackTicket;
        e.fetch.submit(()->{
            try{
                List<Captions.Line> data=Captions.parse(Captions.decode(file(uri)));
                a.ui.post(()->{if(current()&&id==trackTicket){
                    e.imported=data;e.loadSubtitle(-3);a.notice("已导入本地字幕");
                }});
            }catch(Exception ex){a.ui.post(()->{if(current()&&id==trackTicket)
                a.notice("无法读取字幕，请选择 3 MB 内的 SRT、VTT 或 ASS / SSA");});}
        });
    }
    private void track(int index){
        ++trackTicket;e.loadSubtitle(index);
        if(index>=-2)prefs.edit().putInt("sub/"+page.f.key(),index).apply();
        page.show(true);
    }
    private void translate(){
        if(!current()||!e.started){a.notice("出画后可选择翻译");return;}
        Sheet s=new Sheet(a,"自动翻译为中文");
        String key=e.translationKey();
        if(e.apiTranslatable())s.row("API 提前预译","选择配置",()->apiProfiles(key));
        if(!e.translatable()){
            s.body(e.nativeChinese()?"本片已有中文字幕，可在字幕菜单中直接选择；也可选择其他文字轨使用 API。":
                "设备端和 LibreTranslate 需要带语言标记的外语文字轨。API 可翻译当前选中的文字字幕；画面内文字和语音不支持。");
        }else{
            s.body("当前字幕  "+e.subtitleName()+"\n译文沿用原时间轴，翻译失败时显示原文。仅本次选轨有效。");
            if(android.os.Build.VERSION.SDK_INT>=31)
                s.row("使用设备端翻译","需已有语言包",()->e.translation.start("",key));
            else s.body("设备端翻译需要 Android 12 或更高版本。");
            if(e.onlineText())s.row("设置在线翻译","LibreTranslate",()->translateOnline(key));
            else s.body("LibreTranslate 仅支持在线原文字幕；随包字幕可使用设备端或 API 翻译。");
        }
        if(!e.translation.label().equals("关"))s.row("关闭翻译","",e.translation::close);
        s.show();
    }
    private void apiProfiles(String key){
        if(!current()||!key.equals(e.translationKey()))return;
        Sheet s=new Sheet(a,"选择 API 翻译配置");
        try{
            List<TranslationProfiles.Profile> profiles=TranslationProfiles.list(a);
            TranslationProfiles.Profile preferred=TranslationProfiles.current(a);
            if(profiles.isEmpty())s.body("还没有 API 配置，请先在设置中添加。");
            for(TranslationProfiles.Profile profile:profiles){
                String detail=Film.join(profile.provider(),profile.model,
                    preferred!=null&&preferred.id.equals(profile.id)?"默认配置":"");
                s.row(profile.name,detail,()->confirmApi(key,profile));
            }
            s.row("管理 API 配置","",()->TranslationSettings.show(a));
        }catch(IOException error){s.body("无法读取 API 配置，请到设置中检查。");
            s.row("管理 API 配置","",()->TranslationSettings.show(a));}
        s.show();
    }
    private void confirmApi(String key,TranslationProfiles.Profile profile){
        if(!current()||!key.equals(e.translationKey()))return;
        Sheet s=new Sheet(a,"开启 API 提前预译");
        s.body("当前字幕  "+e.subtitleName()+"\n配置  "+profile.name+" · "+profile.provider()+" · "+profile.model+
            "\n开启后会分批发送当前和即将播放的字幕文字（包括导入的本地字幕）给该服务，可能产生费用。不会发送音视频、文件或播放地址。译文仅缓存在本次播放中，失败时保留原文。");
        s.row("同意发送并开启预译","",()->{if(current())e.translation.startApi(profile,key);});
        s.row("取消","",()->{});s.show();
    }
    private void translateOnline(String key){
        Sheet s=new Sheet(a,"在线翻译");
        s.body("填写你信任的免密 HTTPS 服务地址。开启后会向它发送本条在线字幕的原文和语言，每次最多 8 句。服务方可能保留请求。应用不保存地址或译文。");
        EditText field=a.add(s.content,a.pad(new EditText(a),20,8,20,12),F,W);
        field.setSingleLine(true);field.setHint("https://…/translate");field.setTextColor(a.PAPER);field.setHintTextColor(a.DIM);
        field.setInputType(InputType.TYPE_CLASS_TEXT|InputType.TYPE_TEXT_VARIATION_URI|InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        field.setFilters(new InputFilter[]{new InputFilter.LengthFilter(1024)});field.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        field.setSaveEnabled(false);
        s.row("同意发送并开启翻译","",()->{
            if(!current())return;
            try{e.translation.start(SubtitlePolicy.endpoint(field.getText().toString()),key);}
            catch(IOException invalid){a.notice("请填写公开 HTTPS 服务地址，不要带密钥或参数");}
        });
        s.row("取消","",()->{});s.show();
    }
    void show(){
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
        s.row("导入字幕","SRT / VTT / ASS",this::pick);
        if(e.embeddedLabel.isEmpty()&&(e.hls!=null||e.localTrack>=0||e.subtitle==-3))
            s.row("字幕时间",delta(e.subtitleOffset),this::timing);
        s.row("关闭字幕",e.subtitle==-1?"已选":"",()->track(-1));s.show();
    }
    private String delta(int ms){return ms==0?"同步":(ms>0?"延后 ":"提前 ")+Math.abs(ms)/1000f+" 秒";}
    private void timing(){
        int old=e.subtitleOffset;
        int[] steps={-5000,-1000,-500,0,500,1000,5000};
        String[] entries=new String[steps.length];
        for(int i=0;i<entries.length;i++)entries[i]=steps[i]==0?"恢复同步":delta(steps[i]);
        a.choices(Film.join("字幕时间",delta(old)),entries,-1,i->{
            int value=steps[i]==0?0:Math.max(-120000,Math.min(120000,old+steps[i]));
            e.subtitleOffset=value;
            prefs.edit().putInt("subOffset/"+page.f.key(),value).apply();
            a.notice(delta(value));
        });
    }
}
