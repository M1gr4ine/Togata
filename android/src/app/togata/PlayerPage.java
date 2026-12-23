package app.togata;

import android.view.*;
import android.content.pm.ActivityInfo;
import android.content.res.Configuration;
import android.graphics.Color;
import android.os.*;
import android.widget.*;
import androidx.media3.common.*;
import java.util.*;
import static app.togata.Style.*;

final class PlayerPage {
    private static final int PAPER=WHITE;
    final MainActivity a;
    final Playback e;
    final Film f;
    LinearLayout layout;
    FrameLayout stage;
    SurfaceView surface;
    View verification;
    ScrollView details;
    TextView caption,info,source,subtitle,selectedRate,selectedAudio,save;
    SubtitleMenu subtitleMenu;
    FrameShot shot;
    Transport hud;
    android.view.accessibility.AccessibilityManager accessibility;
    boolean full,dragging,visible=true,fast,scrubbing,wasRunning;
    float speed=1f;
    static final float[] SPEEDS={.5f,.75f,1f,1.25f,1.5f,1.75f,2f};
    static final String[] RATES={"0.5×","0.75×","1×","1.25×","1.5×","1.75×","2×"};
    int rateIndex=2;
    long hideAt,saveAt,startAt,preview;
    final Runnable tick=new Runnable(){public void run(){if(a.page==PlayerPage.this){update();a.ui.postDelayed(this,220);}}};
    PlayerPage(MainActivity a,Film f){this.a=a;this.f=f;e=a.engine;}
    void mount(Quality once){mount(once,null);}
    void mount(Quality once,String magnet){
        layout=a.put(a.root,a.col(),F,F,MID);layout.setBackgroundColor(a.BG);
        stage=a.add(layout,a.frame(),F,220);stage.setBackgroundColor(Color.BLACK);
        surface=a.put(stage,new SurfaceView(a),F,F,MID);
        // ExoPlayer can render a paused frame while preparing the selected track.
        verification=a.put(stage,new View(a),F,F,MID);
        verification.setBackgroundColor(Color.BLACK);shield(false);
        stage.addOnLayoutChangeListener((v,l,t,r,b,ol,ot,or,ob)->{
            if(a.page==this&&e.player!=null)fitVideo(e.player.getVideoSize());
        });
        stage.setContentDescription("收起播放控件");stage.setOnClickListener(v->show(!visible));
        GestureDetector detector=new GestureDetector(a,new GestureDetector.SimpleOnGestureListener(){
            public boolean onDown(MotionEvent m){startAt=e.position();return true;}
            public boolean onSingleTapConfirmed(MotionEvent m){if(a.page==PlayerPage.this)stage.performClick();return true;}
            public void onLongPress(MotionEvent m){
                if(a.page!=PlayerPage.this||!e.player.isPlaying()||scrubbing)return;
                fast=true;e.player.setPlaybackSpeed(2f);
                hud.feedback("2× 快进");
            }
            public boolean onScroll(MotionEvent first,MotionEvent last,float dx,float dy){
                if(first==null||fast||!e.ready||e.failed||!e.seekable()||duration()<=0)return false;
                float distance=last.getX()-first.getX();
                if(!scrubbing&&(Math.abs(distance)<a.dp(18)||Math.abs(distance)<Math.abs(last.getY()-first.getY())*1.4f))return false;
                if(!scrubbing)e.beginSeek();scrubbing=dragging=true;
                long delta=(long)(distance/Math.max(1,stage.getWidth())*Math.min(180000,duration()/2));
                preview=Math.max(0,Math.min(startAt+delta,duration()-50));
                String stamp=time(preview);hud.feedback(stamp+"  /  "+time(duration()));
                hud.seek.setProgress((int)(preview*10000/duration()));change(hud.clock,stamp);return true;
            }
            public boolean onDoubleTap(MotionEvent m){
                if(a.page!=PlayerPage.this)return false;
                float x=m.getX()/Math.max(1,stage.getWidth());
                if(x<.35f||x>.65f)skip(x<.35f?-10000:10000);else pause();return true;
            }
        });
        stage.setOnTouchListener((v,m)->{
            detector.onTouchEvent(m);
            if(m.getActionMasked()==MotionEvent.ACTION_CANCEL||m.getActionMasked()==MotionEvent.ACTION_UP){
                if(scrubbing&&m.getActionMasked()==MotionEvent.ACTION_UP)e.seek(preview);
                endGesture();
            }
            return true;
        });
        subtitleMenu=new SubtitleMenu(this);
        shot=new FrameShot(this);hud=new Transport(this);
        caption=a.put(stage,a.text("",16,PAPER,true),F,W,BOTTOM);
        caption.setGravity(MID);caption.setShadowLayer(6,1,2,Color.BLACK);
        caption.setEllipsize(android.text.TextUtils.TruncateAt.END);
        stage.addOnLayoutChangeListener((view,l,t,r,b,ol,ot,or,ob)->{
            if(a.page==this&&(r-l!=or-ol||b-t!=ob-ot))hud.layout(r-l,b-t);
        });
        accessibility=a.getSystemService(android.view.accessibility.AccessibilityManager.class);
        details=a.add(layout,new ScrollView(a),F,0,1);details.setVerticalScrollBarEnabled(false);
        int inset=a.margin()+2;
        LinearLayout text=a.pad(a.col(),inset,23,inset,38);details.addView(text,new ScrollView.LayoutParams(F,W));
        LinearLayout top=a.add(text,a.row(),F,W);
        a.add(top,a.heading(f.title,26),0,W,1);a.gap(top,12);
        a.add(top,a.favorite(f,false),48,48);
        if(!f.alt.isEmpty()&&!f.alt.equals(f.title)){
            TextView alias=a.add(text,a.text(f.alt,16,a.DIM,false),F,W);a.original(alias,14);
        }
        a.gap(text,10);a.add(text,a.text(f.meta(),14,a.DIM,false),F,W);a.gap(text,22);
        LinearLayout actions=actions(text);
        source=action(actions,"tracks","选源","选择画质和片源",this::sources);
        subtitle=action(actions,"subs","字幕","选择字幕",subtitleMenu::show);
        LinearLayout tools=actions(text);
        selectedAudio=action(tools,"sound","音轨","切换音轨",this::audio);
        selectedRate=action(tools,"speed","1×","播放速度",this::rates);
        save=action(tools,"camera","留影","保存画面",shot::take);
        a.rule(text,0);
        a.gap(text,23);
        if(!f.director.isEmpty()){
            a.add(text,a.text("导演    "+f.director,14,a.DIM,false),F,W);a.gap(text,14);
        }
        if(!f.about.isEmpty()){
            TextView about=a.add(text,a.text(f.about,16,a.PAPER,false),F,W);
            about.setLineSpacing(a.dp(8),1);a.gap(text,25);
        }
        info=a.add(text,a.text("",12,a.DIM,false),F,W);
        info.setLineSpacing(a.dp(5),1);a.gap(text,14);
        TextView rights=a.add(text,a.text(f.credit,12,a.DIM,false),F,W);rights.setLineSpacing(a.dp(5),1);
        resize(a.getResources().getConfiguration().orientation==Configuration.ORIENTATION_LANDSCAPE);
        e.select(f,true,surface,once,magnet);show(true);a.ui.post(tick);
    }
    private LinearLayout actions(LinearLayout text){
        a.rule(text,0);
        LinearLayout row=a.add(text,a.row(),F,56);
        return row;
    }
    private TextView action(LinearLayout row,String kind,String label,String desc,Runnable callback){
        TextView t=a.add(row,a.iconText(kind,label,a.PAPER,14,false,callback),0,F,1);
        int pad=a.width()<350?3:9;
        a.pad(t,pad,0,pad,0);t.setCompoundDrawablePadding(a.dp(5));
        Transport.fit(t,10,14);t.setContentDescription(desc);return t;
    }
    String rateLabel(){return RATES[rateIndex];}
    void rates(){
        a.choices("播放速度",RATES,rateIndex,i->{
            if(a.page!=this||e.player==null)return;
            rateIndex=i;speed=SPEEDS[i];if(!fast)e.player.setPlaybackSpeed(speed);
            show(true);a.notice("播放速度 "+rateLabel());
        });
    }
    void audio(){
        if(e.player==null||a.page!=this)return;
        List<Playback.AudioTrack> tracks=Playback.audioTracks(e.player.getCurrentTracks());
        if(tracks.isEmpty()){a.notice(e.started?"未检测到可用音轨":"请在播放后选择音轨");return;}
        String[] labels=new String[tracks.size()+1];labels[0]="自动选择";int selected=0,serial=e.serial;
        TrackSelectionParameters params=e.player.getTrackSelectionParameters();
        for(int i=0;i<tracks.size();i++){
            Playback.AudioTrack track=tracks.get(i);
            if(track.active&&params.overrides.containsKey(track.group))selected=i+1;
            labels[i+1]=Film.join(track.label,track.active?"播放中":"");
        }
        a.choices("音轨",labels,selected,n->{
            if(a.page!=this||serial!=e.serial||!e.chooseAudio(n==0?null:tracks.get(n-1))){
                a.notice("线路已更换，请重新选择音轨");return;
            }
            show(true);a.notice(n==0?"已恢复自动音轨":"已选择音轨 "+n);
        });
    }
    void more(){
        Sheet sheet=new Sheet(a,"播放选项");
        sheet.row("画质与片源",hud.quality.getText().toString(),this::sources);
        sheet.row("播放速度",rateLabel(),this::rates);
        sheet.row("音轨",e.manualAudio()?"手动":"自动",this::audio);
        sheet.row("字幕",hud.subtitleOn?"开":"关",subtitleMenu::show);
        a.rule(sheet.content,20);
        sheet.row("保存画面","PNG",shot::take);
        sheet.show();
    }
    long duration(){
        long d=e.player.getDuration();return d>0?d:e.length(e.current)*1000L;
    }
    void endGesture(){
        if(fast){if(e.player!=null)e.player.setPlaybackSpeed(speed);fast=false;}
        if(scrubbing||dragging){scrubbing=dragging=false;show(true);}
        hud.feedback(null);
    }
    void show(boolean now){
        hideAt=SystemClock.elapsedRealtime()+3500;
        if(visible!=now){
            stage.setContentDescription(now?"收起播放控件":"显示播放控件");
            visible=now;hud.overlay.setVisibility(now?View.VISIBLE:View.INVISIBLE);hud.captionInsets();
            if(now&&e.player!=null&&e.current!=null)hud.update(duration(),e.position());
        }
    }
    void skip(int delta){
        if(!e.ready||e.failed||!e.seekable()||duration()<=0)return;
        e.seek(Math.max(0,Math.min(e.position()+delta,Math.max(0,duration()-250))));show(true);
    }
    void pause(){
        if(a.page!=this||e.player==null||e.paused)return;
        e.toggle();if(a.page==this)show(true);
    }
    void sources(){sources("");}
    void sources(String message){
        if(a.page!=this||e.player==null)return;
        e.showOffer=false;e.wanted=null;
        Sheet sheet=new Sheet(a,"画质与片源");
        String current=e.failed?e.reason:Film.join(e.current.provider(),e.current.size(),e.current.codec);
        String status=message.isEmpty()?current:message;
        if(e.failed||!message.isEmpty())status+="。可改选画质或手动选择线路。";
        sheet.body(status);
        if(e.magnet!=null){
            sheet.row("查找同片 BT 版本","切换画质或来源",()->BtPage.forFilm(a,f));
            sheet.row("搜索 BT 片库","",()->BtPage.show(a,""));
            sheet.row("交给外部客户端","",()->{
                try{a.startActivity(new android.content.Intent(android.content.Intent.ACTION_VIEW,android.net.Uri.parse(e.magnet)));}
                catch(android.content.ActivityNotFoundException missing){a.notice("未找到 BT 客户端");}
            });
            sheet.show();return;
        }
        for(Quality q:Quality.values()){
            int count=0;
            for(Source s:e.tracks)if(q.matches(s)&&e.compatible(s)
                &&(s==e.current&&!e.failed||e.canTry(s)))count++;
            String label=q==Quality.AUTO?"自动 · 最高可用":q==Quality.QHD?"2K · 1440p":q.label;
            String value=count==0?"暂无":!e.manual&&e.quality==q&&!e.failed&&q.matches(e.current)?"当前":count+" 路";
            sheet.row(label,value,()->{
                if(a.page!=this)return;
                if(!e.pickQuality(q))sources("暂未找到可用的 "+q.label+" 同版本线路");
                else show(true);
            });
        }
        a.rule(sheet.content,20);
        boolean candidateFilm=e.current!=null && !e.current.offline() &&
            (e.film.classic()||e.film.online()||a.catalog.stream().anyMatch(x->x.id.equals(e.film.id))) &&
            MovieQuery.safe(e.film.title);
        List<BtVerified.Record> bt=candidateFilm?a.btVerified.forFilm(e.film,null):Collections.emptyList();
        for(BtVerified.Record record:bt){
            sheet.row("BT "+BtCatalog.pretty(record.grade),record.source.provider+" · 边下边播",
                ()->{if(a.page==this)BtPage.resolveVerified(a,record);});
        }
        if(candidateFilm)
            sheet.row("查找同片 BT 版本","边下边播",()->{if(a.page==this)BtPage.forFilm(a,e.film);});
        else sheet.row("搜索 BT 片库","边下边播",()->{if(a.page==this)BtPage.show(a,"");});
        sheet.row("手动选择片源",e.tracks.size()+" 路",this::routes);
        if(a.discovery.enabled()&&MovieQuery.validYear(f.year)&&MovieQuery.safe(f.title)&&(f.seconds>=1200||f.online())){
            sheet.row("重新匹配社区片源","发送片名",()->{
                if(a.page!=this)return;
                a.discovery.supplement(e.film.preview());
                if(e.failed){e.tried.clear();e.showOffer=true;e.matchUntil=SystemClock.elapsedRealtime()+12000;}
                a.notice("正在匹配同年同片名的线路");
            });
        }
        if(e.failed)sheet.row("返回列表","",a::closePlayer);
        sheet.show();
    }
    private void routes(){
        List<Source> snapshot=new ArrayList<>(e.tracks);
        String[] entries=new String[snapshot.size()];
        for(int i=0;i<entries.length;i++){
            Source s=snapshot.get(i);String size=s.size();
            long rate=Quality.rate(s,e.film.seconds);
            String bitrate=rate>=1000?String.format(Locale.ROOT,s.hls()?"标称 %.1f Mbps":"约 %.1f Mbps",rate/1e6):"";
            entries[i]=Film.join(s.quality().equals(size)?"":s.quality(),size.isEmpty()?"尺寸待核":size,s.codec,
                s.openingLabel(),s.timelineLabel(),bitrate,
                s.data.optString("hdr").isEmpty()?"":"HDR",s.data.optString("audioCodec"),s.provider(),
                e.length(s)>0?time(e.length(s)*1000L):"",e.sameCut(s)?"":"版本待核",e.supported(s)?"":"兼容性有限");
        }
        a.choices("手动选择片源",entries,e.failed?-1:snapshot.indexOf(e.current),i->{
            if(a.page!=this)return;
            String key=snapshot.get(i).key();
            for(int j=0;j<e.tracks.size();j++)if(e.tracks.get(j).key().equals(key)){e.switchTo(j);show(true);return;}
            a.notice("线路已更新，请重新选择");
        });
    }
    void shield(boolean waiting){
        if(verification!=null)verification.setVisibility(waiting?View.VISIBLE:View.GONE);
    }
    void fitVideo(VideoSize video){
        if(surface==null||stage==null||video.width<=0||video.height<=0)return;
        int[] fit=CinemaPlan.fitVideo(stage.getWidth(),stage.getHeight(),video.width,video.height,video.pixelWidthHeightRatio);
        if(fit[0]==0||fit[1]==0)return;
        FrameLayout.LayoutParams p=(FrameLayout.LayoutParams)surface.getLayoutParams();
        if(p.width==fit[0]&&p.height==fit[1])return;
        p.width=fit[0];p.height=fit[1];surface.setLayoutParams(p);
    }
    void update(){
        long now=SystemClock.elapsedRealtime(),d=duration(),pos=e.position();
        if(a.foreground&&!dragging)e.stall();
        boolean playing=e.player.isPlaying();
        boolean pause=e.wantsPlayback()&&!e.failed&&e.player.getPlaybackState()!=Player.STATE_ENDED;
        boolean touchExplore=accessibility!=null&&accessibility.isTouchExplorationEnabled();
        if(playing&&visible&&!dragging&&!fast&&now>=hideAt&&!touchExplore)show(false);
        if(!visible&&((wasRunning&&!playing)||touchExplore||e.failed||e.suspended))show(true);
        wasRunning=playing;
        stage.setKeepScreenOn(pause&&a.foreground);
        change(caption,e.started&&!dragging?e.caption(pos):"");
        if(visible)hud.update(d,pos);
        VideoSize video=e.player.getVideoSize();
        if(video.width>0 && video.height>0 && full && !visible && !dragging){
            if(now>saveAt){e.record();saveAt=now+4000;}
            return;
        }
        String q=e.qualityName();
        change(hud.quality,q);hud.description(hud.quality,"画质与片源，"+q);
        change(source,q);hud.description(source,"画质与片源，"+q);
        boolean activeSubs=!e.embeddedLabel.isEmpty()||e.hls!=null||e.localTrack>=0||e.subtitle==-3;
        if(subtitle.isSelected()!=activeSubs){subtitle.setTextColor(activeSubs?a.RED:a.PAPER);subtitle.setSelected(activeSubs);}
        hud.description(subtitle,"选择字幕，"+e.subtitleName());
        change(selectedRate,rateLabel());hud.description(selectedRate,"播放速度，"+rateLabel());
        if(selectedRate.isSelected()!=(speed!=1f)){selectedRate.setSelected(speed!=1f);selectedRate.setTextColor(speed==1f?a.PAPER:a.RED);}
        if(selectedAudio.isSelected()!=hud.manualAudio){
            selectedAudio.setSelected(hud.manualAudio);selectedAudio.setTextColor(hud.manualAudio?a.RED:a.PAPER);
            selectedAudio.setContentDescription(hud.manualAudio?"切换音轨，已手动选择":"切换音轨，自动选择");
        }
        boolean available=shot.available();
        if(available!=save.isEnabled()){
            save.setEnabled(available);hud.capture.setEnabled(available);
            save.setAlpha(available?1:.45f);hud.capture.setAlpha(available?1:.45f);
        }
        change(info,e.failed?e.reason+"，点选源查看备选。":Film.join(
            e.current.provider(),e.bt==null?"":e.bt.stats,video.width>0?video.width+"×"+video.height:"",
            e.firstFrame>0?String.format(Locale.ROOT,"首帧 %.2f 秒",e.firstFrame*.001):"",
            playing?"已缓冲 "+Math.max(0,(e.player.getBufferedPosition()-pos)/1000)+" 秒":e.note));
        if(!dragging&&now>saveAt){e.record();saveAt=now+4000;}
    }
    void change(TextView view,String text){
        if(!text.contentEquals(view.getText()))view.setText(text);
    }
    void bars(boolean hide){
        if(Build.VERSION.SDK_INT>=30){
            WindowInsetsController c=a.getWindow().getInsetsController();
            if(c!=null){
                c.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
                if(hide)c.hide(WindowInsets.Type.systemBars());else c.show(WindowInsets.Type.systemBars());
            }
        }else a.getWindow().getDecorView().setSystemUiVisibility(hide?
            View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY|View.SYSTEM_UI_FLAG_FULLSCREEN|View.SYSTEM_UI_FLAG_HIDE_NAVIGATION:0);
        if(!hide)a.appearance(a.design);a.root.requestApplyInsets();
    }
    void resize(boolean landscape){
        full=landscape;
        details.setVisibility(full?View.GONE:View.VISIBLE);
        int w=a.width(),h=a.height();
        int sh=full?h:new CinemaPlan(w,h).stageHeight(w,h);
        stage.setLayoutParams(new LinearLayout.LayoutParams(F,full?F:a.dp(sh)));
        caption.setTextSize(full&&h>=320?20:16);
        bars(full);hud.layout(a.dp(w),a.dp(sh));show(true);
    }
    void toggleFullscreen(){
        resize(!full);
        a.setRequestedOrientation(full?ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE:ActivityInfo.SCREEN_ORIENTATION_PORTRAIT);
    }
    void unmount(){
        a.ui.removeCallbacks(tick);subtitleMenu.cancelImport();shot.dispose();e.release();full=false;bars(false);a.root.removeView(layout);
        a.setRequestedOrientation(ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED);
    }
}
