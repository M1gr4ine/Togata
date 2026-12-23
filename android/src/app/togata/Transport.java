package app.togata;

import android.content.res.ColorStateList;
import android.graphics.*;
import android.graphics.drawable.*;
import android.os.Build;
import android.util.TypedValue;
import android.view.*;
import android.widget.*;
import androidx.media3.common.Player;
import static app.togata.Style.*;
import static app.togata.CinemaPlan.*;

/** Film controls over the video, shared by both colour schemes. */
final class Transport {
    final PlayerPage page;
    final MainActivity a;
    final Playback e;
    final FrameLayout overlay,middle;
    final LinearLayout header,footer,transport,extras,rail;
    final ImageView toggle,rewind,forward,sound,capture,expand,cc;
    final TextView title,notice,quality,rate,clock,end,gesture;
    final CinemaSeekBar seek;
    final int ink,accent;
    int mode=-1,safeX,safeBottom,availableHeight,visibleTop;
    long announced=-1;
    boolean subtitleOn,manualAudio;
    CinemaPlan plan;
    Transport(PlayerPage p){
        page=p;a=p.a;e=p.e;ink=WHITE;accent=Design.EDITORIAL.accent;
        overlay=a.put(p.stage,a.frame(),F,F,MID);
        overlay.setBackground(new GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,
            new int[]{0xc1090908,0x19090908,0x10090908,0xcd070707}));
        header=a.put(overlay,a.row(),F,56,TOP);
        ImageView back=icon("back","返回",22,a::onBackPressed);
        a.add(header,back,48,48);
        LinearLayout names=a.add(header,a.col(),0,F,1);names.setGravity(VC|LEFT);a.pad(names,2,0,6,0);
        title=a.add(names,a.display(a.single(page.f.title,19,ink,false)),F,W);
        fit(title,12,19);
        title.setShadowLayer(a.dp(4),0,a.dp(1),0x98000000);
        notice=a.add(names,a.single("",11,ink,false),F,W);notice.setVisibility(View.GONE);
        fit(notice,9,11);notice.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        extras=a.row();
        rate=a.add(extras,label("1×",13,page::rates),60,48);
        sound=a.add(extras,icon("sound","切换音轨",21,page::audio),48,48);
        capture=a.add(extras,icon("camera","保存画面",22,page.shot::take),48,48);
        a.add(header,extras,W,F);
        quality=a.add(header,a.iconText("down","选源",ink,13,true,()->act(page::sources)),QUALITY_WIDTH,48);
        fit(quality,10,13);ripple(quality,18);
        LinearLayout group=a.add(header,a.row(),W,48);
        cc=a.add(group,icon("subs","选择字幕",22,page.subtitleMenu::show),48,48);
        a.add(group,icon("more","更多播放选项",21,page::more),48,48);
        middle=a.put(overlay,a.frame(),F,68,TOP);
        transport=a.put(middle,a.row(),W,F,MID);
        rewind=icon("rewind","后退 10 秒",29,()->page.skip(-10000));
        forward=icon("forward","前进 10 秒",29,()->page.skip(10000));
        toggle=icon("play","播放",32,page::pause);
        a.add(transport,rewind,54,54);a.gap(transport,10);
        a.add(transport,toggle,64,64);a.gap(transport,10);a.add(transport,forward,54,54);
        GradientDrawable disc=a.shape(0x78090908,32);
        disc.setStroke(Math.max(1,a.dp(1)),0x9cf5f2ec);toggle.setBackground(disc);
        rewind.setBackground(a.shape(0x42090908,26));forward.setBackground(a.shape(0x42090908,26));
        ripple(toggle,32);ripple(rewind,27);ripple(forward,27);
        gesture=a.put(middle,a.pad(a.single("",14,ink,true),16,0,16,0),W,40,MID);
        gesture.setGravity(MID);gesture.setTypeface(Typeface.MONOSPACE);
        gesture.setBackground(a.shape(0xe3191918,4));gesture.setVisibility(View.GONE);
        footer=a.put(overlay,a.row(),F,72,BOTTOM);
        rail=a.add(footer,a.col(),0,F,1);
        clock=stamp(accent);end=stamp(ink);
        seek=new CinemaSeekBar(a);
        seek.setMax(10000);seek.setContentDescription("播放进度");
        expand=a.add(footer,icon("full","进入全屏",21,page::toggleFullscreen),48,48);
        bindSeek();
    }
    private void act(Runnable action){
        if(a.page!=page||!a.foreground||e.player==null)return;
        page.show(true);action.run();
        if(a.page==page&&e.player!=null)update(page.duration(),e.position());
    }
    static void fit(TextView label,int min,int max){
        // setSingleLine enables horizontal scrolling, which would prevent fitting to the actual width.
        label.setHorizontallyScrolling(false);
        label.setAutoSizeTextTypeUniformWithConfiguration(min,max,1,TypedValue.COMPLEX_UNIT_SP);
    }
    private TextView stamp(int color){
        TextView label=a.single("00:00",12,color,false);
        label.setHorizontallyScrolling(false);label.setTypeface(Typeface.MONOSPACE);label.setTextDirection(View.TEXT_DIRECTION_LTR);
        // The track remains usable with long films, compact screens and large system fonts.
        label.setAutoSizeTextTypeUniformWithConfiguration(a.dp(8),a.dp(13),1,TypedValue.COMPLEX_UNIT_PX);
        return label;
    }
    private TextView label(String text,int size,Runnable action){
        TextView t=a.tap(a.single(text,size,ink,true),()->act(action));
        t.setGravity(MID);fit(t,11,size);ripple(t,24);return t;
    }
    private ImageView icon(String kind,String desc,int size,Runnable action){
        ImageView icon=a.tap(a.icon(kind,ink,size,desc),()->act(action));
        ripple(icon,24);return icon;
    }
    private void ripple(View v,int radius){
        // Separate focus and pressed feedback for touch, keyboards and switch access.
        StateListDrawable focus=new StateListDrawable();
        GradientDrawable rim=a.shape(0x00000000,radius);rim.setStroke(a.dp(2),ink);
        focus.addState(new int[]{android.R.attr.state_focused},rim);
        focus.addState(new int[0],new ColorDrawable(Color.TRANSPARENT));
        v.setForeground(new RippleDrawable(ColorStateList.valueOf(0x42fff5ea),focus,a.shape(Color.WHITE,radius)));
    }
    private void bindSeek(){
        seek.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener(){
            public void onStartTrackingTouch(SeekBar b){page.dragging=true;e.beginSeek();}
            public void onStopTrackingTouch(SeekBar b){
                page.dragging=false;feedback(null);
                if(a.page!=page||e.player==null)return;
                long length=page.duration();
                if(!seek.cancelling&&length>0)e.seek(length*b.getProgress()/10000);
                page.show(true);
            }
            public void onProgressChanged(SeekBar b,int value,boolean user){
                if(!user||a.page!=page||e.player==null)return;
                long length=page.duration(),target=length*value/10000;
                if(length<=0)return;
                page.change(clock,time(target));
                if(page.dragging)feedback(time(target)+"  /  "+time(length));
                else e.seek(target);
            }
        });
    }
    void feedback(String value){
        if(value!=null){page.show(true);page.change(gesture,value);}
        transport.setVisibility(value==null?View.VISIBLE:View.INVISIBLE);
        gesture.setVisibility(value==null?View.GONE:View.VISIBLE);
    }
    private void setRail(){
        for(View child:new View[]{seek,clock,end}){
            if(child.getParent()!=null)((ViewGroup)child.getParent()).removeView(child);
        }
        rail.removeAllViews();
        rail.setOrientation(LinearLayout.HORIZONTAL);rail.setGravity(VC);
        clock.setGravity(MID);end.setGravity(MID);
        a.add(rail,clock,plan.timeWidth,48);a.add(rail,seek,0,48,1);a.add(rail,end,plan.timeWidth,48);
    }
    private void child(View v,int w,int h){
        LinearLayout.LayoutParams p=(LinearLayout.LayoutParams)v.getLayoutParams();
        p.width=a.dp(w);p.height=a.dp(h);v.setLayoutParams(p);
    }
    private void band(View v,int height,int top,int bottom){
        FrameLayout.LayoutParams p=(FrameLayout.LayoutParams)v.getLayoutParams();
        p.height=a.dp(height);p.topMargin=a.dp(top);p.bottomMargin=a.dp(bottom);
        v.setLayoutParams(p);
    }
    void layout(int width,int height){
        if(width<=0||height<=0)return;
        int cutX=0,cutY=0,cutTop=0;
        WindowInsets in=page.stage.getRootWindowInsets();
        if(page.full&&in!=null&&Build.VERSION.SDK_INT>=28&&in.getDisplayCutout()!=null){
            DisplayCutout c=in.getDisplayCutout();
            cutX=Math.max(c.getSafeInsetLeft(),c.getSafeInsetRight());
            cutY=c.getSafeInsetBottom();cutTop=c.getSafeInsetTop();
        }
        float dp=a.getResources().getDisplayMetrics().density;
        safeX=page.full?Math.max(16,(int)Math.ceil(cutX/dp)+4):0;
        safeBottom=page.full?Math.max(8,(int)Math.ceil(cutY/dp)):0;
        int safeTop=(int)Math.ceil(cutTop/dp);
        int w=(int)(width/dp)-2*safeX,h=(int)(height/dp)-safeBottom-safeTop;
        if(w<=0||h<=0)return;
        availableHeight=h;plan=new CinemaPlan(w,h);
        a.pad(overlay,safeX,safeTop,safeX,safeBottom);
        a.pad(header,2,0,2,0);
        a.pad(footer,12,0,0,0);
        band(header,plan.top,0,0);band(footer,plan.foot,0,0);
        band(middle,plan.main,plan.centerY-plan.main/2,0);
        visibleTop=plan.top+safeTop;
        quality.setVisibility(plan.quality?View.VISIBLE:View.GONE);
        extras.setVisibility(plan.wide?View.VISIBLE:View.GONE);
        cc.setVisibility(plan.cc?View.VISIBLE:View.GONE);
        child(rewind,plan.side,Math.min(plan.side,plan.main));
        child(forward,plan.side,Math.min(plan.side,plan.main));
        child(toggle,plan.main,plan.main);
        child(transport.getChildAt(1),plan.space,1);child(transport.getChildAt(3),plan.space,1);
        setRail();
        expand.setImageDrawable(new Glyph(page.full?"shrink":"full",ink,a.dp(21)));
        expand.setContentDescription(page.full?"退出全屏":"进入全屏");
        captionInsets();
    }
    void captionInsets(){
        if(plan==null)return;
        int bottom=safeBottom+(page.visible?plan.foot+3:page.full?16:12);
        int room=a.dp(availableHeight-plan.foot-3-plan.centerY-(plan.main+1)/2);
        int lines=room/Math.max(page.caption.getLineHeight(),1);
        page.caption.setVisibility(page.visible&&lines<1?View.INVISIBLE:View.VISIBLE);
        page.caption.setMaxLines(page.visible?Math.max(1,Math.min(plan.captionLines,lines)):4);
        a.pad(page.caption,12+safeX,0,12+safeX,bottom);
    }
    void update(long d,long position){
        int state=e.player.getPlaybackState();
        int next=e.failed?3:state==Player.STATE_ENDED?2:e.wantsPlayback()?1:0;
        if(mode!=next){
            mode=next;String symbol=mode>1?"again":mode==1?"pause":"play";
            toggle.setImageDrawable(new Glyph(symbol,ink,a.dp(29)));
            toggle.setContentDescription(new String[]{"播放","暂停","重新播放","重试播放"}[mode]);
        }
        boolean canSkip=e.ready&&d>0&&!e.failed&&e.seekable();
        if(rewind.isEnabled()!=canSkip){
            rewind.setEnabled(canSkip);forward.setEnabled(canSkip);
            rewind.setAlpha(canSkip?1:.45f);forward.setAlpha(canSkip?1:.45f);
        }
        boolean canSeek=d>0&&!e.suspended&&!e.failed&&e.player.getMediaItemCount()>0&&e.seekable();
        if(seek.isEnabled()!=canSeek){seek.setEnabled(canSeek);seek.setAlpha(canSeek?1:.5f);}
        if(!page.dragging){
            page.change(clock,time(position));page.change(end,time(d));
            seek.setProgress(d>0?(int)(position*10000/d):0);
            seek.setSecondaryProgress(d>0?(int)(e.player.getBufferedPosition()*10000/d):0);
            if(d>0)seek.setKeyProgressIncrement((int)Math.max(1,Math.min(10000,100000000/d)));
            if(announced!=position/1000){
                announced=position/1000;
                if(Build.VERSION.SDK_INT>=30)seek.setStateDescription(time(position)+" / "+time(d));
            }
        }
        String stateLabel=e.wanted!=null?"正在匹配 "+e.wanted.label:e.failed&&e.note.isEmpty()?"加载失败，点重试":e.note;
        page.change(notice,stateLabel);notice.setVisibility(stateLabel.isEmpty()?View.GONE:View.VISIBLE);
        boolean selected=!e.embeddedLabel.isEmpty()||e.hls!=null||e.localTrack>=0||e.subtitle==-3;
        if(selected!=subtitleOn){
            subtitleOn=selected;cc.setSelected(selected);
            cc.setImageDrawable(new Glyph("subs",selected?accent:ink,a.dp(22)));
            cc.setBackground(selected?a.shape(0x37ff795c,8):null);
        }
        boolean manual=e.manualAudio();
        if(manual!=manualAudio){
            manualAudio=manual;sound.setSelected(manual);
            sound.setImageDrawable(new Glyph("sound",manual?accent:ink,a.dp(21)));
        }
        String label=e.subtitleName();
        description(cc,"选择字幕，"+label);
        description(sound,manual?"切换音轨，已手动选择":"切换音轨，自动选择");
        String speed=page.rateLabel();
        page.change(rate,speed);
        if(rate.isSelected()!=(page.speed!=1f)){rate.setSelected(page.speed!=1f);rate.setTextColor(page.speed==1f?ink:accent);}
        description(rate,"播放速度，"+speed);
    }
    void description(View v,String desc){if(!desc.contentEquals(v.getContentDescription()==null?"":v.getContentDescription()))v.setContentDescription(desc);}
}

final class CinemaSeekBar extends SeekBar {
    final Paint pen=new Paint(Paint.ANTI_ALIAS_FLAG);
    final float dp;
    final int accent;
    boolean cancelling;
    CinemaSeekBar(MainActivity a){
        super(a);dp=a.getResources().getDisplayMetrics().density;accent=Design.EDITORIAL.accent;
        setProgressDrawable(null);setThumb(null);setThumbOffset(0);setBackground(null);
        setLayoutDirection(View.LAYOUT_DIRECTION_LTR);setSplitTrack(false);
        int pad=a.dp(7);setPadding(pad,0,pad,0);
    }
    @Override public boolean onTouchEvent(MotionEvent event){
        cancelling=event.getActionMasked()==MotionEvent.ACTION_CANCEL;
        try{return super.onTouchEvent(event);}finally{cancelling=false;}
    }
    @Override protected synchronized void onDraw(Canvas c){
        float left=getPaddingLeft(),right=getWidth()-getPaddingRight(),span=right-left;
        if(span<=0)return;
        float x=left+span*getProgress()/getMax(),y=getHeight()*.5f;
        float loaded=left+span*getSecondaryProgress()/getMax();
        boolean active=isPressed()||isFocused();
        float half=dp*(active?1.8f:1.1f);
        float gap=0;
        strip(c,x+gap,right,y,half,0x58fff8ef);
        strip(c,x+gap,loaded,y,half,0xaffff9ef);
        strip(c,left,x-gap,y,half,accent);
        pen.setColor(accent);
        if(active){pen.setColor(0x57ff795c);c.drawCircle(x,y,dp*11,pen);pen.setColor(accent);}
        c.drawCircle(x,y,dp*(active?6:4.5f),pen);
    }
    private void strip(Canvas c,float l,float r,float y,float h,int color){
        if(r<=l)return;
        pen.setColor(color);c.drawRoundRect(l,y-h,r,y+h,h,h,pen);
    }
}
