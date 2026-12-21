package app.togata;

import android.app.*;
import android.widget.*;
import android.content.*;
import android.graphics.*;
import android.graphics.drawable.*;
import android.util.LruCache;
import android.util.TypedValue;
import android.text.TextUtils;
import android.view.*;
import android.os.*;
import android.content.res.ColorStateList;
import java.io.*;
import java.util.*;
import java.util.concurrent.*;
import java.util.function.IntConsumer;

abstract class Style extends Activity {
    static final int WHITE=0xfff5f2ec, BLACK=0xff111110;
    int BG,PAPER,RED,DIM,SURFACE,RULE;
    Design design;
    boolean material,cinema;
    void appearance(Design d){
        design=d;material=d==Design.MATERIAL;
        BG=d.bg;PAPER=d.ink;RED=d.accent;DIM=d.dim;SURFACE=d.surface;RULE=d.rule;
        if(cinema&&material){
            BG=CinemaPlan.COCOA;PAPER=CinemaPlan.CREAM;RED=CinemaPlan.PEACH;DIM=CinemaPlan.QUIET;
            SURFACE=CinemaPlan.PLATE;RULE=CinemaPlan.SEAM;
        }
        boolean light=d.light()&&!cinema;
        Window win=getWindow();
        win.setStatusBarColor(BG);win.setNavigationBarColor(material?SURFACE:BG);
        win.setBackgroundDrawable(new ColorDrawable(BG));
        if(Build.VERSION.SDK_INT>=30){
            int mask=WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS|WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
            // During onCreate the phone window may not have installed its decor yet.
            WindowInsetsController c=win.getDecorView().getWindowInsetsController();
            if(c!=null)c.setSystemBarsAppearance(light?mask:0,mask);
        }else win.getDecorView().setSystemUiVisibility(light?View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR|View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR:0);
    }
    GradientDrawable panel(int radius){return shape(SURFACE,radius);}
    static final int F=-1,W=-2, MID=Gravity.CENTER, LEFT=Gravity.START, RIGHT=Gravity.END, TOP=Gravity.TOP,BOTTOM=Gravity.BOTTOM, VC=Gravity.CENTER_VERTICAL;
    final Handler ui=new Handler(Looper.getMainLooper());
    final ExecutorService images=Executors.newFixedThreadPool(3);
    final LruCache<String,Bitmap> photos=new LruCache<String,Bitmap>(20*1024*1024){
        @Override protected int sizeOf(String s,Bitmap b){return b.getAllocationByteCount();}
    };
    final Map<String,List<ImageView>> waiting=new HashMap<>();
    private static class Art {
        final String path,key;
        final int max;
        boolean sent;
        Art(String p,int size){path=p;max=size;key=p+"#"+size;}
    }
    private final Map<ImageView,Art> pending=new LinkedHashMap<>();
    private final Rect bounds=new Rect();
    private final ViewTreeObserver.OnScrollChangedListener scrollListener=this::checkArtSoon;
    private final ViewTreeObserver.OnGlobalLayoutListener layoutListener=this::checkArtSoon;
    private final Runnable scan=this::checkArt;
    private volatile int artGeneration;
    private boolean scheduled,artActive;
    private void checkArtSoon(){
        if(!scheduled&&artActive&&!pending.isEmpty()){
            scheduled=true;getWindow().getDecorView().postOnAnimation(scan);
        }
    }
    private void checkArt(){
        scheduled=false;
        if(!artActive||isDestroyed())return;
        for(ImageView view:new ArrayList<>(pending.keySet())){
            if(waiting.size()>=5)break;
            Art item=pending.get(view);
            if(item==null||item.sent||!view.isAttachedToWindow()||!view.isShown()||!view.getGlobalVisibleRect(bounds)||bounds.isEmpty())continue;
            Bitmap cached=photos.get(item.key);
            if(cached!=null){pending.remove(view);view.setImageBitmap(cached);continue;}
            item.sent=true;loadArt(view,item.path,item.max,item.key,artGeneration);
        }
    }
    @Override protected void onResume(){
        super.onResume();artActive=true;
        ViewTreeObserver tree=getWindow().getDecorView().getViewTreeObserver();
        tree.addOnScrollChangedListener(scrollListener);tree.addOnGlobalLayoutListener(layoutListener);
        checkArtSoon();
    }
    @Override protected void onPause(){
        artActive=scheduled=false;++artGeneration;
        View decor=getWindow().getDecorView();decor.removeCallbacks(scan);
        ViewTreeObserver tree=decor.getViewTreeObserver();
        if(tree.isAlive()){tree.removeOnScrollChangedListener(scrollListener);tree.removeOnGlobalLayoutListener(layoutListener);}
        waiting.clear();for(Art item:pending.values())item.sent=false;
        super.onPause();
    }
    private static volatile okhttp3.OkHttpClient artTransport;
    private okhttp3.OkHttpClient posters(){
        if(artTransport==null)synchronized(Style.class){
            if(artTransport==null){
                okhttp3.Cache cache=new okhttp3.Cache(new File(getCacheDir(),"posters"),24L*1024*1024);
                artTransport=Net.client.newBuilder().cache(cache).build();
            }
        }
        return artTransport;
    }
    int dp(float n){return Math.round(getResources().getDisplayMetrics().density*n);}
    int width(){
        int available=getWindow().getDecorView().getWidth();
        int configured=getResources().getConfiguration().screenWidthDp;
        int horizontal=0;
        if(Build.VERSION.SDK_INT>=30){
            WindowInsets in=getWindow().getDecorView().getRootWindowInsets();
            if(in!=null){
                android.graphics.Insets bounds=in.getInsets(WindowInsets.Type.systemBars()|WindowInsets.Type.displayCutout());
                horizontal=bounds.left+bounds.right;
            }
        }
        int measured=Math.round((available-horizontal)/getResources().getDisplayMetrics().density);
        return measured>0&&Math.abs(measured-configured)<100?Math.min(configured,measured):configured;
    }
    int margin(){return LayoutSpec.margin(width());}
    int touch(int sp){return Math.max(48,Math.round(sp*getResources().getConfiguration().fontScale*1.6f+16));}
    int height(){return getResources().getConfiguration().screenHeightDp;}
    int px(int n){return n<0?n:dp(n);}
    <T extends View>T pad(T v,int l,int t,int r,int b){v.setPadding(dp(l),dp(t),dp(r),dp(b));return v;}
    LinearLayout box(boolean row){
        LinearLayout b=new LinearLayout(this);b.setOrientation(row?0:1);b.setGravity(row?VC:LEFT);return b;
    }
    LinearLayout row(){return box(true);}
    LinearLayout col(){return box(false);}
    FrameLayout frame(){return new FrameLayout(this);}
    <T extends View>T add(LinearLayout b,T v,int w,int h,float weight){
        b.addView(v,new LinearLayout.LayoutParams(px(w),px(h),weight));return v;
    }
    <T extends View>T add(LinearLayout b,T v,int w,int h){return add(b,v,w,h,0);}
    <T extends View>T put(FrameLayout b,T v,int w,int h,int g,int l,int t,int r,int d){
        FrameLayout.LayoutParams p=new FrameLayout.LayoutParams(px(w),px(h),g);
        p.setMargins(dp(l),dp(t),dp(r),dp(d));b.addView(v,p);return v;
    }
    <T extends View>T put(FrameLayout b,T v,int w,int h,int g){return put(b,v,w,h,g,0,0,0,0);}
    void gap(LinearLayout b,int n){add(b,new Space(this),n,n);}
    TextView text(String s,int size,int color,boolean bold){
        TextView t=new TextView(this);t.setText(s);t.setTextSize(TypedValue.COMPLEX_UNIT_SP,size);
        t.setTextColor(color);t.setGravity(LEFT|VC);t.setIncludeFontPadding(false);
        if(bold)t.setTypeface(Typeface.create("sans-serif-medium",Typeface.NORMAL));
        return t;
    }
    private Typeface displayFamily;
    Typeface displayFace(){
        if(displayFamily==null)displayFamily=Typeface.createFromAsset(getAssets(),"fonts/SmileySans-Oblique.ttf");
        return displayFamily;
    }
    TextView display(TextView v){
        if(material)return v;
        v.setTypeface(displayFace());
        v.setLetterSpacing(.014f);
        // The oblique face goes beyond the last glyph's advance, especially for Latin capitals.
        int edge=Math.max(v.getPaddingRight(),Math.round(v.getTextSize()*.15f));
        v.setPadding(v.getPaddingLeft(),v.getPaddingTop(),edge,v.getPaddingBottom());
        return v;
    }
    TextView original(TextView v,int size){
        if(material)return v;
        v.setTypeface(Typeface.SANS_SERIF);v.setTextSize(size);v.setLetterSpacing(.055f);return v;
    }
    TextView heading(String s,int size){
        TextView t=text(s,size,PAPER,false);
        if(material){t.setTypeface(Typeface.create("sans-serif",Typeface.BOLD));t.setLetterSpacing(-.018f);}
        else display(t);
        if(Build.VERSION.SDK_INT>=28)t.setAccessibilityHeading(true);return t;
    }
    TextView serif(TextView t,boolean bold){
        t.setTypeface(Typeface.create("serif",bold?Typeface.BOLD_ITALIC:Typeface.ITALIC));return t;
    }
    TextView figure(TextView t){
        t.setFontFeatureSettings("tnum");return t;
    }
    LinearLayout libraryFilterBar(LinearLayout target,String label,boolean selected,Runnable chooseType,Runnable chooseFilter){
        int edge=margin();
        LinearLayout bar=add(target,pad(row(),material?edge:edge-4,0,material?edge:4,0),F,W);
        LinearLayout filters=add(bar,row(),F,W);
        if(material){filters.setBackground(panel(28));pad(filters,8,0,2,0);}
        TextView type=add(filters,iconText("down",label,PAPER,17,true,chooseType),W,52);
        type.setContentDescription("类型，"+label);
        gap(filters,10);
        TextView refine=add(filters,iconText("filter","筛选",selected?RED:DIM,14,false,chooseFilter),0,52,1);
        refine.setGravity(LEFT|VC);refine.setContentDescription("筛选电影，地区、年代、类型和画质");
        if(width()<350||getResources().getConfiguration().fontScale>1.12f)refine.setText("");
        return filters;
    }
    void rule(LinearLayout container,int inset){
        View v=new View(this);v.setBackgroundColor(RULE);
        LinearLayout.LayoutParams params=new LinearLayout.LayoutParams(F,1);
        params.setMargins(dp(inset),0,dp(inset),0);container.addView(v,params);
    }
    void slider(SeekBar seek,boolean video){
        int color=video?WHITE:PAPER;
        seek.setProgressTintList(ColorStateList.valueOf(video?Design.EDITORIAL.accent:RED));
        seek.setProgressBackgroundTintList(ColorStateList.valueOf(0x50000000|(color&0xffffff)));
        seek.setSecondaryProgressTintList(ColorStateList.valueOf(0xa0000000|(color&0xffffff)));
        seek.setThumbTintList(ColorStateList.valueOf(color));
        seek.setSplitTrack(false);
        GradientDrawable thumb=shape(color,6);thumb.setSize(dp(11),dp(11));seek.setThumb(thumb);
    }
    TextView single(String s,int size,int color,boolean bold){
        TextView t=text(s,size,color,bold);t.setSingleLine();t.setEllipsize(TextUtils.TruncateAt.END);return t;
    }
    GradientDrawable shape(int color,int radius){
        GradientDrawable d=new GradientDrawable();d.setColor(color);d.setCornerRadius(dp(radius));return d;
    }
    <T extends View>T tap(T v,Runnable action){
        v.setForeground(new RippleDrawable(ColorStateList.valueOf(design.light()&&!cinema?0x22121519:0x26f5f2ec),null,shape(-1,design.radius)));
        v.setFocusable(true);v.setOnClickListener(e->action.run());return v;
    }
    ImageView icon(String kind,int color,int size,String label){
        ImageView i=new ImageView(this);i.setImageDrawable(new Glyph(kind,color,dp(size)));
        i.setScaleType(ImageView.ScaleType.CENTER);
        if(!label.isEmpty())i.setContentDescription(label);
        else i.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        return i;
    }
    TextView iconText(String kind,String title,int color,int size,boolean trailing,Runnable click){
        TextView t=single(title,size,color,false);t.setGravity(MID);t.setMinimumWidth(dp(48));
        Drawable mark=new Glyph(kind,color,dp(trailing?16:19));
        t.setCompoundDrawablesRelativeWithIntrinsicBounds(trailing?null:mark,null,trailing?mark:null,null);
        t.setCompoundDrawablePadding(dp(trailing?5:8));return tap(t,click);
    }
    TextView button(String kind,String title,int color,int bg,Runnable onClick){
        TextView t=single(title,15,color,true);t.setGravity(MID);
        t.setBackground(shape(bg,material?28:3));
        if(!kind.isEmpty()){
            t.setCompoundDrawablesWithIntrinsicBounds(new Glyph(kind,color,dp(17)),null,null,null);
            t.setCompoundDrawablePadding(dp(7));
        }
        pad(t,16,0,16,0);return tap(t,onClick);
    }
    void notice(String msg){Toast.makeText(this,msg,Toast.LENGTH_SHORT).show();}
    void choices(String name,String[] entries,int current,IntConsumer chosen){
        if(entries.length==0)return;
        Sheet.options(this,name,entries,current,chosen);
    }
    String asset(String name){
        try(InputStream input=getAssets().open(name)){
            return new String(Net.read(input,name.endsWith(".json")?8<<20:name.startsWith("subtitles/")?Captions.MAX:2<<20,false),java.nio.charset.StandardCharsets.UTF_8);
        }catch(IOException ex){return "";}
    }
    ImageView picture(String path,int max,int radius){
        ImageView v=new ImageView(this);v.setScaleType(ImageView.ScaleType.CENTER_CROP);
        v.setBackground(shape(SURFACE,radius));v.setClipToOutline(true);
        photo(v,path,max);return v;
    }
    void photo(ImageView v,String path,int max){
        Art item=new Art(path,max);v.setTag(item.key);
        Bitmap cache=photos.get(item.key);
        if(cache!=null){v.setImageBitmap(cache);return;}
        if(path.isEmpty()||images.isShutdown())return;
        pending.put(v,item);
        v.addOnAttachStateChangeListener(new View.OnAttachStateChangeListener(){
            public void onViewAttachedToWindow(View attached){checkArtSoon();}
            public void onViewDetachedFromWindow(View detached){pending.remove(v);v.removeOnAttachStateChangeListener(this);}
        });
        v.addOnLayoutChangeListener((view,l,t,r,b,ol,ot,or,ob)->{if(pending.containsKey(v))checkArtSoon();});
        checkArtSoon();
    }
    private void loadArt(ImageView v,String path,int max,String key,int generation){
        List<ImageView> targets=waiting.computeIfAbsent(key,unused->new ArrayList<>());
        targets.add(v);if(targets.size()>1)return;
        images.submit(()->{
            Bitmap decoded=null;
            try{
                if(generation!=artGeneration)return;
                byte[] bytes;
                if(path.startsWith("images/")){
                    try(InputStream in=getAssets().open(path)){bytes=Net.read(in,4<<20,false);}
                }else bytes=Net.get(posters(),path,3<<20,false).data;
                BitmapFactory.Options opts=new BitmapFactory.Options();
                opts.inJustDecodeBounds=true;BitmapFactory.decodeByteArray(bytes,0,bytes.length,opts);
                int full=Math.max(opts.outWidth,opts.outHeight);
                if(full<=0||full>16000)return;
                opts.inJustDecodeBounds=false;
                opts.inSampleSize=1;
                while(full/opts.inSampleSize>max*1.65)opts.inSampleSize*=2;
                Bitmap b=BitmapFactory.decodeByteArray(bytes,0,bytes.length,opts);
                if(b==null)return;
                photos.put(key,b);decoded=b;
            }catch(Exception ignored){
            }finally{
                final Bitmap shown=decoded;
                ui.post(()->{
                    if(generation!=artGeneration||isDestroyed())return;
                    waiting.remove(key);
                    for(ImageView target:targets)if(key.equals(target.getTag())){
                        pending.remove(target);
                        if(shown!=null&&target.isAttachedToWindow())target.setImageBitmap(shown);
                    }
                    checkArtSoon();
                });
            }
        });
    }
    static String time(long ms){
        long s=Math.max(0,ms)/1000;
        long m=(s/60)%60,r=s%60;
        return (s>=3600?s/3600+":":"")+(m<10?"0":"")+m+":"+(r<10?"0":"")+r;
    }
    @Override protected void onDestroy(){
        images.shutdownNow();photos.evictAll();pending.clear();waiting.clear();ui.removeCallbacksAndMessages(null);super.onDestroy();
    }
    /** The same stroke weight from toolbar to transport controls. */
    static final class Glyph extends Drawable {
        final int size;final Paint p=new Paint(Paint.ANTI_ALIAS_FLAG);final String name;
        final Path path=new Path();
        Glyph(String n,int c,int s){
            size=s;name=n;p.setColor(c);p.setStyle(Paint.Style.STROKE);
            p.setStrokeCap(Paint.Cap.ROUND);p.setStrokeJoin(Paint.Join.ROUND);
        }
        public int getIntrinsicWidth(){return size;}
        public int getIntrinsicHeight(){return size;}
        public void setAlpha(int a){p.setAlpha(a);invalidateSelf();}
        public void setColorFilter(ColorFilter c){p.setColorFilter(c);invalidateSelf();}
        public int getOpacity(){return PixelFormat.TRANSLUCENT;}
        void line(Canvas c,float... points){
            path.rewind();path.moveTo(points[0],points[1]);
            for(int i=2;i<points.length;i+=2)path.lineTo(points[i],points[i+1]);c.drawPath(path,p);
        }
        public void draw(Canvas c){
            Rect r=getBounds();if(r.width()<=0)return;
            c.save();c.translate(r.left,r.top);c.scale(r.width()/24f,r.height()/24f);
            p.setStyle(Paint.Style.STROKE);p.setStrokeWidth(1.62f*24f*(c.getDensity()/160f)/r.width());
            if(p.getStrokeWidth()==0)p.setStrokeWidth(1.65f);
            switch(name){
                case "play":p.setStyle(Paint.Style.FILL);
                    path.rewind();path.moveTo(6,4);path.quadTo(6,2,8,3.2f);path.lineTo(20.8f,11);
                    path.quadTo(22.4f,12,20.8f,13);path.lineTo(8,20.8f);path.quadTo(6,22,6,20);path.close();c.drawPath(path,p);break;
                case "pause":p.setStyle(Paint.Style.FILL);c.drawRoundRect(6,4,10,20,1,1,p);c.drawRoundRect(14,4,18,20,1,1,p);break;
                case "add":line(c,4,12,20,12);line(c,12,4,12,20);break;
                case "check":line(c,4,12,9,17,20,6);break;
                case "exit":line(c,5.5f,5.5f,18.5f,18.5f);line(c,18.5f,5.5f,5.5f,18.5f);break;
                case "saved":case "kept":
                    if(name.equals("kept"))p.setStyle(Paint.Style.FILL);
                    path.rewind();path.moveTo(5.5f,21);path.lineTo(5.5f,4.5f);path.quadTo(5.5f,3,7,3);
                    path.lineTo(17,3);path.quadTo(18.5f,3,18.5f,4.5f);path.lineTo(18.5f,21);
                    path.lineTo(12,16.6f);path.close();c.drawPath(path,p);break;
                case "home":
                    c.drawRoundRect(2,4,22,18,2.5f,2.5f,p);line(c,9,21,15,21);
                    line(c,10,8,15,11,10,14,10,8);break;
                case "grid":
                    c.drawRoundRect(3,4,7.5f,20,1,1,p);line(c,11,4,11,20);line(c,15,5,20.5f,19);break;
                case "clock":
                    c.drawArc(3.4f,3.4f,20.6f,20.6f,205,302,false,p);
                    line(c,3.4f,4,3.4f,9,8.4f,9);line(c,12,7.3f,12,12,15.4f,14.2f);break;
                case "back":line(c,20,12,4,12);line(c,11,5,4,12,11,19);break;
                case "prev":line(c,15,5,8,12,15,19);break;
                case "next":line(c,9,5,16,12,9,19);break;
                case "down":line(c,5,9,12,16,19,9);break;
                case "shuffle":
                    line(c,3,6,6,6,16,18,21,18);line(c,18,15,21,18,18,21);
                    line(c,3,18,6,18,9,14.5f);line(c,14,8.5f,16,6,21,6);line(c,18,3,21,6,18,9);break;
                case "search":c.drawCircle(10.3f,10.3f,7.3f,p);line(c,15.5f,15.5f,21,21);break;
                case "appearance":
                    c.drawCircle(12,12,9,p);p.setStyle(Paint.Style.FILL);c.drawArc(3,3,21,21,90,180,true,p);break;
                case "options":line(c,3,7,11,7);line(c,17,7,21,7);c.drawCircle(14,7,2.7f,p);
                    line(c,3,17,6,17);line(c,12,17,21,17);c.drawCircle(9,17,2.7f,p);break;
                case "filter":line(c,2,5,22,5);line(c,6,12,18,12);line(c,10,19,14,19);break;
                case "subs":c.drawRoundRect(2,4,22,20,2,2,p);line(c,6,11,8,11);line(c,12,11,18,11);
                    line(c,6,15,13,15);line(c,17,15,18,15);break;
                case "tracks":line(c,2,7,12,2.5f,22,7,12,11.5f,2,7);line(c,2,12,12,16.5f,22,12);
                    line(c,2,17,12,21.5f,22,17);break;
                case "full":for(int i=0;i<4;i++){line(c,3,9,3,3,9,3);c.rotate(90,12,12);}break;
                case "shrink":for(int i=0;i<4;i++){line(c,3,9,9,9,9,3);c.rotate(90,12,12);}break;
                case "more":
                    p.setStyle(Paint.Style.FILL);for(int x=5;x<=19;x+=7)c.drawCircle(x,12,1.57f,p);break;
                case "sound":
                    line(c,3,9,7,9,12,5,12,19,7,15,3,15,3,9);
                    c.drawArc(10,7,18,17,-58,116,false,p);c.drawArc(7,3,21,21,-55,110,false,p);break;
                case "camera":
                    line(c,3,7,7.5f,7,9,4.5f,15,4.5f,16.5f,7,21,7);
                    path.rewind();path.moveTo(21,7);path.quadTo(22,7,22,9);path.lineTo(22,17);
                    path.quadTo(22,19.5f,19.5f,19.5f);path.lineTo(4.5f,19.5f);path.quadTo(2,19.5f,2,17);
                    path.lineTo(2,9);path.quadTo(2,7,3,7);c.drawPath(path,p);c.drawCircle(12,13,3.75f,p);break;
                case "comments":
                    path.rewind();path.moveTo(5,4);path.lineTo(19,4);path.quadTo(22,4,22,7);path.lineTo(22,15);
                    path.quadTo(22,18,19,18);path.lineTo(12,18);path.lineTo(7,21);path.lineTo(7,18);path.lineTo(5,18);
                    path.quadTo(2,18,2,15);path.lineTo(2,7);path.quadTo(2,4,5,4);c.drawPath(path,p);
                    line(c,6,9,15,9);line(c,10,13,18,13);break;
                case "speed":
                    c.drawArc(2,3,22,23,154,232,false,p);line(c,12,13,17,8);
                    p.setStyle(Paint.Style.FILL);c.drawCircle(12,13,1.65f,p);break;
                case "again":
                    c.drawArc(3,3,21,21,210,315,false,p);line(c,4,2,4,8,10,8);break;
                case "forward":case "rewind":
                    boolean forward=name.equals("forward");c.drawArc(3,4,21,22,forward?-98:-82,forward?-286:286,false,p);
                    if(forward)line(c,10,1,14,4,10,7);else line(c,14,1,10,4,14,7);
                    p.setStyle(Paint.Style.FILL);p.setTextAlign(Paint.Align.CENTER);p.setTextSize(9);
                    p.setTypeface(Typeface.create("sans-serif-medium",Typeface.NORMAL));c.drawText("10",12,16.3f,p);break;
            }
            c.restore();
        }
    }
}
