package app.togata;

import android.graphics.*;
import android.view.*;
import android.widget.*;
import static app.togata.Style.*;

/** A tiny, resolution-independent view of the same page in each reading style. */
final class Looks extends View {
    final Design d;
    final Typeface preview;
    final Paint p=new Paint(Paint.ANTI_ALIAS_FLAG);
    Looks(MainActivity a,Design d){super(a);this.d=d;preview=d==Design.EDITORIAL?a.displayFace():null;setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO);}
    void block(Canvas canvas,int color,float x,float y,float w,float h,float radius){
        p.setColor(color);canvas.drawRoundRect(x,y,x+w,y+h,radius,radius,p);
    }
    @Override protected void onDraw(Canvas c){
        c.save();c.scale(getWidth()/160f,getHeight()/102f);
        boolean material=d==Design.MATERIAL;
        float corner=d.radius*.4f;
        block(c,d.bg,0,0,160,102,corner);
        p.setTextSize(13);p.setColor(d.ink);p.setTypeface(Typeface.create(d==Design.EDITORIAL?"serif":"sans-serif",
            d==Design.EDITORIAL?Typeface.BOLD_ITALIC:Typeface.BOLD));c.drawText("togata",9,15,p);
        if(material)block(c,d.selected,78,5,72,10,5);
        else {p.setColor(d.accent);c.drawCircle(146,10,3,p);}
        block(c,0xff463b35,9,21,142,43,corner);
        p.setColor(0xfff6bd89);c.drawCircle(108,37,12,p);
        if(material)block(c,0xfff6f2eb,16,46,42,4,1);
        else {
            p.setTypeface(preview);p.setTextSize(14);p.setColor(WHITE);
            c.drawText("大象之梦",16,50,p);
        }
        block(c,material?d.selected:0xfff6f2eb,16,54,23,2,1);
        for(int i=0;i<4;i++){
            int color=i%2==0?d.selected:d.dim;
            block(c,color,9+i*37,70,31,24,corner*.55f);
        }
        c.restore();
    }
    static void show(MainActivity a){
        Sheet s=new Sheet(a,"外观");Design[] all=Design.values();
        LinearLayout row=a.add(s.content,a.pad(a.row(),18,5,18,6),F,W);
        for(Design d:all){
            boolean active=d==a.design;
            if(row.getChildCount()>0)a.gap(row,14);
            LinearLayout option=a.add(row,a.tap(a.col(),()->{s.dismiss();a.setDesign(d);}),0,W,1);
            option.setSelected(active);option.setContentDescription(d.label+(active?"，当前外观":""));
            a.add(option,new Looks(a,d),F,Math.min(133,(a.width()-78)*31/100));
            TextView label=a.add(option,a.single(d.label,14,active?a.RED:a.PAPER,true),F,42);
            if(active)label.setCompoundDrawablesWithIntrinsicBounds(null,null,new Glyph("check",a.RED,a.dp(18)),null);
        }
        s.show();
    }
}
