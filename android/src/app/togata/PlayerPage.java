package app.togata;

import android.view.*;
import android.content.pm.ActivityInfo;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.Typeface;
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
    FrameLayout stage,controls;
    SurfaceView surface;
    ScrollView details;
    ImageView toggle,expand;
    TextView caption,clock,end,info,source,subtitle,notice,quality,gesture;
    TextView bubble;
    CommentLayer comments;
    SeekBar seek;
    boolean full,dragging,visible=true,wasPlaying,fast,scrubbing;
    long hideAt,saveAt,startAt,preview;
    final Runnable tick=new Runnable(){public void run(){if(a.page==PlayerPage.this){update();a.ui.postDelayed(this,220);}}};
    PlayerPage(MainActivity a,Film f){this.a=a;this.f=f;e=a.engine;}
    void mount(){
        layout=a.put(a.root,a.col(),F,F,MID);layout.setBackgroundColor(a.BG);
        stage=a.add(layout,a.frame(),F,220);stage.setBackgroundColor(Color.BLACK);
        surface=a.put(stage,new SurfaceView(a),F,F,MID);
        stage.setOnClickListener(v->show(!visible));
        GestureDetector detector=new GestureDetector(a,new GestureDetector.SimpleOnGestureListener(){
            public boolean onDown(MotionEvent m){startAt=e.position();return true;}
            public boolean onSingleTapConfirmed(MotionEvent m){if(a.page==PlayerPage.this)stage.performClick();return true;}
            public void onLongPress(MotionEvent m){
                if(a.page!=PlayerPage.this||!e.player.isPlaying()||scrubbing)return;
                fast=true;e.player.setPlaybackSpeed(2f);
                gesture.setText("2× 快进");gesture.setVisibility(View.VISIBLE);
            }
            public boolean onScroll(MotionEvent first,MotionEvent last,float dx,float dy){
                if(first==null||fast||!e.ready||duration()<=0)return false;
                float distance=last.getX()-first.getX();
                if(!scrubbing&&(Math.abs(distance)<a.dp(18)||Math.abs(distance)<Math.abs(last.getY()-first.getY())*1.4f))return false;
                if(!scrubbing)e.beginSeek();scrubbing=dragging=true;
                long delta=(long)(distance/Math.max(1,stage.getWidth())*Math.min(180000,duration()/2));
                preview=Math.max(0,Math.min(startAt+delta,duration()-50));
                String stamp=time(preview);change(gesture,stamp+"  /  "+time(duration()));gesture.setVisibility(View.VISIBLE);
                seek.setProgress((int)(preview*10000/duration()));change(clock,stamp);return true;
            }
            public boolean onDoubleTap(MotionEvent m){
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
        comments=a.put(stage,new CommentLayer(this),F,F,MID);
        caption=a.put(stage,a.text("",16,PAPER,true),F,W,BOTTOM);
        caption.setGravity(MID);caption.setShadowLayer(6,1,2,Color.BLACK);
        controls=a.put(stage,a.frame(),F,F,MID);
        controls.setBackground(new android.graphics.drawable.GradientDrawable(android.graphics.drawable.GradientDrawable.Orientation.TOP_BOTTOM,
            new int[]{0xac000000,0x26000000,0x32000000,0xc5000000}));
        LinearLayout title=a.put(controls,a.row(),F,48,TOP);
        a.add(title,a.tap(a.icon("back",PAPER,21,"返回"),a::onBackPressed),48,48);
        a.add(title,a.display(a.single(f.title,15,PAPER,false)),0,F,1);
        quality=a.add(title,a.iconText("down","选源",PAPER,13,true,this::sources),W,F);a.pad(quality,7,0,9,0);
        bubble=a.add(title,a.tap(a.single("弹",16,PAPER,true),comments::toggle),48,F);
        bubble.setGravity(MID);bubble.setOnLongClickListener(v->{comments.menu();return true;});comments.button();
        a.add(title,a.tap(a.icon("subs",PAPER,21,"选择字幕"),comments::subtitles),48,F);
        LinearLayout middle=a.put(controls,a.row(),W,60,MID);
        a.add(middle,a.tap(a.icon("rewind",PAPER,29,"后退 10 秒"),()->skip(-10000)),58,54);
        a.gap(middle,16);toggle=a.add(middle,a.tap(a.icon("play",PAPER,32,"播放"),this::pause),56,56);
        toggle.setBackground(a.shape(0x49000000,28));
        a.gap(middle,16);a.add(middle,a.tap(a.icon("forward",PAPER,29,"前进 10 秒"),()->skip(10000)),58,54);
        notice=a.put(controls,a.text("",12,PAPER,true),W,22,BOTTOM|Gravity.CENTER_HORIZONTAL,0,0,0,46);
        notice.setShadowLayer(5,1,1,Color.BLACK);
        LinearLayout progress=a.put(controls,a.pad(a.row(),13,0,0,0),F,48,BOTTOM);
        clock=a.add(progress,a.single("00:00",11,PAPER,false),W,F);
        seek=a.add(progress,new SeekBar(a),0,F,1);a.slider(seek,true);seek.setMax(10000);seek.setContentDescription("播放进度");
        end=a.add(progress,a.single("00:00",11,PAPER,false),W,F);
        clock.setTypeface(Typeface.MONOSPACE);end.setTypeface(Typeface.MONOSPACE);
        expand=a.add(progress,a.tap(a.icon("full",PAPER,21,"切换全屏"),this::toggleFullscreen),48,F);
        seek.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener(){
            public void onStartTrackingTouch(SeekBar bar){dragging=true;e.beginSeek();}
            public void onStopTrackingTouch(SeekBar bar){
                dragging=false;gesture.setVisibility(View.GONE);long length=duration();if(length>0)e.seek(length*bar.getProgress()/10000);
                show(true);
            }
            public void onProgressChanged(SeekBar bar,int v,boolean user){
                if(!user)return;
                long target=duration()*v/10000;String stamp=time(target);change(clock,stamp);
                if(dragging){
                    change(gesture,stamp+"  /  "+time(duration()));gesture.setVisibility(View.VISIBLE);
                }else if(duration()>0)e.seek(target);
            }
        });
        gesture=a.put(stage,a.pad(a.single("",14,PAPER,true),13,0,13,0),W,34,TOP|Gravity.CENTER_HORIZONTAL,0,48,0,0);
        gesture.setGravity(MID);gesture.setBackground(a.shape(0xc516171a,9));gesture.setVisibility(View.GONE);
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
        if(!a.material)a.rule(text,0);
        LinearLayout actions=a.add(text,a.row(),F,56);
        if(a.material){actions.setBackground(a.panel(25));a.pad(actions,13,0,13,0);}
        source=a.add(actions,a.iconText("tracks","切换线路",a.PAPER,14,false,this::sources),0,52,1);
        source.setGravity(LEFT|VC);source.setContentDescription("选择画质和片源");
        a.gap(actions,8);subtitle=a.add(actions,a.iconText("subs","字幕",a.PAPER,14,false,comments::subtitles),W,52);
        subtitle.setMaxWidth(a.dp(92));subtitle.setContentDescription("选择字幕");
        TextView dm=a.add(actions,a.tap(a.single("弹幕",14,a.PAPER,false),comments::menu),56,52);dm.setGravity(MID);
        if(!a.material)a.rule(text,0);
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
        e.select(f,true,surface);show(true);tick.run();
    }
    long duration(){
        long d=e.player.getDuration();return d>0?d:e.length(e.current)*1000L;
    }
    void endGesture(){
        if(fast){e.player.setPlaybackSpeed(1f);fast=false;}
        if(scrubbing){scrubbing=dragging=false;show(true);}
        gesture.setVisibility(View.GONE);
    }
    void show(boolean now){
        visible=now;controls.setVisibility(now?View.VISIBLE:View.INVISIBLE);hideAt=SystemClock.elapsedRealtime()+3000;
        a.pad(caption,12,0,12,now?49:full?24:12);
    }
    void skip(int delta){
        if(!e.ready)return;
        e.seek(Math.max(0,Math.min(e.position()+delta,Math.max(0,duration()-250))));show(true);
    }
    void pause(){
        if(a.page!=this||e.player==null||e.paused)return;
        e.toggle();if(a.page==this)show(true);
    }
    void sources(){
        List<Source> snapshot=new ArrayList<>(e.tracks);
        String[] entries=new String[snapshot.size()];
        for(int i=0;i<entries.length;i++){
            Source s=snapshot.get(i);String size=s.w>0&&s.h>0?s.w+"×"+s.h:s.quality();
            entries[i]=Film.join(s.w>=3840?s.quality():"",size,s.codec,
                s.data.optString("hdr").isEmpty()?"":"HDR",s.data.optString("audioCodec"),s.label,
                e.length(s)>0?time(e.length(s)*1000L):"",e.sameCut(s)?"":"版本待核",e.supported(s)?"":"兼容性有限");
        }
        a.choices("画质与片源",entries,snapshot.indexOf(e.current),i->{e.switchTo(e.tracks.indexOf(snapshot.get(i)));show(true);});
    }
    void update(){
        long now=SystemClock.elapsedRealtime(),d=duration(),pos=e.position();
        if(a.foreground&&!dragging)e.stall();
        int state=e.player.getPlaybackState();boolean playing=e.player.isPlaying();
        boolean pause=e.wantsPlayback()&&!e.failed&&state!=Player.STATE_ENDED;
        if(wasPlaying!=pause){
            wasPlaying=pause;toggle.setImageDrawable(new Glyph(pause?"pause":"play",PAPER,a.dp(32)));
            toggle.setContentDescription(pause?"暂停":"播放");
        }
        if(!dragging){
            change(clock,time(pos));change(end,time(d));
            seek.setProgress(d>0?(int)(pos*10000/d):0);
            seek.setSecondaryProgress(d>0?(int)(e.player.getBufferedPosition()*10000/d):0);
        }
        if(playing&&visible&&!dragging&&now>=hideAt)show(false);
        if(!visible&&!playing)show(true);
        stage.setKeepScreenOn(pause&&a.foreground);
        change(caption,e.started&&!dragging?e.caption(pos):"");comments.tick();
        change(notice,e.failed?"加载失败 · 点击播放重试":e.note);
        VideoSize video=e.player.getVideoSize();
        if(video.width>0&&video.height>0){
            float ratio=(float)video.width*video.pixelWidthHeightRatio/video.height;
            int width=Math.min(stage.getWidth(),Math.round(stage.getHeight()*ratio));
            int height=Math.round(width/ratio);
            if(width>0&&height>0&&(surface.getWidth()!=width||surface.getHeight()!=height)){
                FrameLayout.LayoutParams p=(FrameLayout.LayoutParams)surface.getLayoutParams();
                p.width=width;p.height=height;surface.setLayoutParams(p);
            }
        }
        if(video.width>0 && video.height>0 && full && !visible && !dragging){
            if(now>saveAt){e.record();saveAt=now+4000;}
            return;
        }
        String q=video.width>0?Source.quality(video.width,video.height):e.current.quality();
        change(quality,q.isEmpty()?"选源":q);
        change(source,Film.join(q,e.current.label.isEmpty()?"选择片源":e.current.label));
        change(subtitle,e.subtitleName());
        change(info,e.failed?"请重试或选择其他片源。":Film.join(
            video.width>0?video.width+"×"+video.height:"",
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
        stage.setLayoutParams(new LinearLayout.LayoutParams(F,full?F:a.dp(Math.max(214,Math.min(a.width()*9/16,a.height()/2)))));
        a.pad(controls,full?28:0,0,full?28:0,full?7:0);
        expand.setImageDrawable(new Glyph(full?"shrink":"full",PAPER,a.dp(21)));
        caption.setTextSize(full?20:16);show(true);bars(full);
    }
    void toggleFullscreen(){
        resize(!full);
        a.setRequestedOrientation(full?ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE:ActivityInfo.SCREEN_ORIENTATION_PORTRAIT);
    }
    void unmount(){
        a.ui.removeCallbacks(tick);comments.pause();e.release();full=false;bars(false);a.root.removeView(layout);
        a.setRequestedOrientation(ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED);
    }
}
