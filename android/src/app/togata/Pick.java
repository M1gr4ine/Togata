package app.togata;

import android.view.*;
import android.widget.*;
import java.util.*;
import static app.togata.Style.*;

final class Pick {
    private static final int[] budgets={15,20,30,45,60,75,90,120,180};
    final MainActivity a;
    final Sheet sheet;
    int index;
    LinearLayout scene;
    TextView budget;
    Film selected;
    final ArrayDeque<Film> queue=new ArrayDeque<>();
    Pick(MainActivity host){a=host;sheet=new Sheet(a,"按时长挑片");}
    void show(){
        LinearLayout content=sheet.content;
        LinearLayout time=a.add(content,a.pad(a.row(),20,8,20,0),F,W);
        a.add(time,a.text("最长片长",14,a.DIM,false),0,W,1);
        budget=a.add(time,a.figure(a.single("",18,a.RED,true)),W,W);
        SeekBar seek=a.add(content,a.pad(new SeekBar(a),21,0,21,0),F,48);a.slider(seek,false);
        seek.setContentDescription("最长片长");seek.setMax(budgets.length-1);
        index=Math.min(budgets.length-1,Math.max(0,a.library.prefs.getInt("minutes",3)));seek.setProgress(index);
        LinearLayout scale=a.add(content,a.pad(a.row(),20,0,20,0),F,W);
        a.add(scale,a.single("3 分钟",12,a.DIM,false),0,W,1);
        a.add(scale,a.single("3 小时",12,a.DIM,false),W,W);a.gap(content,18);
        scene=a.add(content,a.col(),F,W);
        LinearLayout act=a.add(content,a.pad(a.row(),20,0,20,8),F,W);
        a.add(act,a.iconText("shuffle","换一部",a.PAPER,15,false,()->next(false)),W,48);a.gap(act,18);
        a.add(act,a.button("play","播放",a.material?WHITE:a.BG,a.material?a.RED:a.PAPER,()->{
            if(selected!=null){sheet.dismiss();a.open(selected);}
        }),0,48,1);
        seek.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener(){
            public void onProgressChanged(SeekBar bar,int pos,boolean user){
                if(user){index=pos;budget.setText(budgets[index]+" 分钟");
                    bar.setContentDescription("最长片长 "+budgets[index]+" 分钟");
                    if(!bar.isPressed())next(true);}
            }
            public void onStartTrackingTouch(SeekBar bar){}
            public void onStopTrackingTouch(SeekBar bar){a.library.prefs.edit().putInt("minutes",index).apply();next(true);}
        });
        next(true);sheet.show();
    }
    private void next(boolean reset){
        int max=budgets[index];
        budget.setText(max+" 分钟");
        if(reset||queue.isEmpty()){
            List<Film> pool=new ArrayList<>();
            for(Film f:a.catalog)if(a.library.browse(f)&&f.seconds>0&&f.seconds<=max*60)pool.add(f);
            if(a.discovery.enabled())for(Film f:a.discovery.featured)
                if(a.discovery.supported(f)&&a.library.browse(f)&&f.seconds>0&&f.seconds<=max*60)pool.add(f);
            if(pool.isEmpty()){
                selected=null;queue.clear();scene.removeAllViews();
                a.add(scene,a.pad(a.text("当前画质和时长内暂无影片，请调整条件。",15,a.DIM,false),20,20,20,20),F,W);
                return;
            }
            Collections.shuffle(pool);
            pool.sort(Comparator.comparingInt(f->f==selected?3:a.library.recent.containsKey(f.key())?2:a.library.saved(f)?0:1));
            queue.clear();queue.addAll(pool);
        }
        Film f=selected=queue.removeFirst();scene.removeAllViews();
        int side=a.material?20:0;
        LinearLayout canvas=a.add(scene,a.pad(a.row(),side,0,side,0),F,W);
        FrameLayout photo=a.add(canvas,a.frame(),F,Math.min(225,Math.min(a.height()/4,a.width()*9/16)));
        photo.setBackground(a.shape(a.BG,a.design.radius));photo.setClipToOutline(true);
        Still image=a.put(photo,new Still(a,f.id),F,F,MID);
        a.photo(image,f.backdrop,850);
        a.qualityBadges(photo,f);
        a.add(scene,a.pad(a.heading(f.title,22),20,15,20,6),F,W);
        a.add(scene,a.pad(a.text(f.meta(),13,a.DIM,false),20,0,20,10),F,W);
        String summary=f.about.isEmpty()?Film.join(f.alt,f.data.optString("region"),f.director):f.about;
        TextView about=a.add(scene,a.pad(a.text(summary,14,a.DIM,false),20,0,20,18),F,W);
        about.setLineSpacing(a.dp(5),1);about.setMaxLines(3);about.setEllipsize(android.text.TextUtils.TruncateAt.END);
    }
}
