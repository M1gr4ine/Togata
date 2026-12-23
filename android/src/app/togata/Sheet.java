package app.togata;

import android.app.Dialog;
import android.graphics.Color;
import android.graphics.drawable.ColorDrawable;
import android.view.*;
import android.widget.*;
import java.util.function.IntConsumer;
import static app.togata.Style.*;

/** Short sheets scroll as a whole. Long lists recycle rows and start at the current choice. */
final class Sheet {
    final Style a;final Dialog dialog;final LinearLayout content;
    Sheet(Style a,String title){this(a,title,false);}
    private Sheet(Style a,String title,boolean library){
        this.a=a;dialog=new Dialog(a,android.R.style.Theme_Material_Dialog_NoActionBar);
        dialog.setTitle(title);dialog.setCanceledOnTouchOutside(true);
        Window w=dialog.getWindow();w.setGravity(BOTTOM);w.setDimAmount(.54f);
        w.setBackgroundDrawable(new ColorDrawable(Color.TRANSPARENT));
        w.addFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND);
        content=a.pad(a.col(),0,5,0,14);
        content.setBackgroundColor(a.SURFACE);
        LinearLayout top=a.add(content,a.pad(a.row(),20,4,6,0),F,W);
        TextView name=a.add(top,a.heading(title,20),0,W,1);
        name.setMinHeight(a.dp(56));
        if(library)a.add(top,a.pad(a.iconText("back","返回片库",a.PAPER,14,false,dialog::dismiss),6,0,10,0),W,48);
        else a.add(top,a.tap(a.icon("exit",a.DIM,20,"关闭"),dialog::dismiss),48,48);
    }
    TextView row(String label,String value,Runnable action){
        LinearLayout row=a.add(content,a.tap(a.pad(a.row(),20,8,16,8),()->{dismiss();action.run();}),F,W);
        row.setMinimumHeight(a.dp(56));a.add(row,a.text(label,16,a.PAPER,false),0,W,1);a.gap(row,8);
        TextView detail=value.isEmpty()?null:a.add(row,a.single(value,14,a.DIM,false),W,W);
        a.gap(row,8);a.add(row,a.icon("next",a.DIM,15,""),18,21);
        return detail;
    }
    LinearLayout stayingRow(String label,String value,Runnable action){
        LinearLayout row=a.add(content,a.tap(a.pad(a.row(),20,8,16,8),action),F,W);
        row.setMinimumHeight(a.dp(56));a.add(row,a.text(label,16,a.PAPER,false),0,W,1);a.gap(row,8);
        a.add(row,a.single(value,14,a.DIM,false),W,W);
        a.gap(row,8);a.add(row,a.icon("next",a.DIM,15,""),18,21);
        return row;
    }
    void body(String text){TextView t=a.add(content,a.pad(a.text(text,15,a.PAPER,false),20,8,20,16),F,W);t.setLineSpacing(a.dp(6),1);}
    void dismiss(){dialog.dismiss();}
    void show(){
        ScrollView scroll=new ScrollView(a);scroll.setVerticalScrollBarEnabled(false);
        scroll.addView(content,new ScrollView.LayoutParams(F,W));present(scroll);
    }
    // A scrolling body with a persistent action area for long forms.
    void showFixed(View footer){
        LinearLayout container=a.col();
        container.setBackground(a.shape(a.SURFACE,0));
        ScrollView scroll=new ScrollView(a);scroll.setVerticalScrollBarEnabled(false);
        scroll.addView(content,new ScrollView.LayoutParams(F,W));
        container.addView(scroll,new LinearLayout.LayoutParams(F,0,1));
        container.addView(footer,new LinearLayout.LayoutParams(F,W));
        dialog.setContentView(container);dialog.show();
        int inset=0;
        dialog.getWindow().setLayout(a.dp(Math.min(554,a.width()-2*inset)),
            a.dp(Math.max(220,Math.min(700,a.height()-2*inset-16))));
        WindowManager.LayoutParams p=dialog.getWindow().getAttributes();p.y=a.dp(inset);
        dialog.getWindow().setAttributes(p);
    }
    void present(View root){
        dialog.setContentView(root);dialog.show();
        int inset=0;
        dialog.getWindow().setLayout(a.dp(Math.min(554,a.width()-2*inset)),W);
        WindowManager.LayoutParams p=dialog.getWindow().getAttributes();p.y=a.dp(inset);
        dialog.getWindow().setAttributes(p);
    }
    static void options(Style a,String title,String[] values,int current,IntConsumer chosen){
        options(a,title,values,current,chosen,null);
    }
    static void options(Style a,String title,String[] values,int current,IntConsumer chosen,String note){
        BaseAdapter rows=new BaseAdapter(){
            public int getCount(){return values.length;}
            public String getItem(int n){return values[n];}
            public long getItemId(int n){return n;}
            public View getView(int n,View recycled,ViewGroup parent){
                TextView row=recycled instanceof TextView?(TextView)recycled:a.pad(a.text("",16,a.PAPER,false),20,12,20,12);
                boolean active=n==current;
                row.setText(values[n]);row.setMinHeight(a.dp(52));row.setLineSpacing(a.dp(4),1);
                row.setTextColor(active?a.RED:a.PAPER);row.setCompoundDrawablePadding(a.dp(12));
                row.setCompoundDrawablesRelativeWithIntrinsicBounds(null,null,active?new Glyph("check",a.RED,a.dp(19)):null,null);
                row.setContentDescription(values[n]+(active?"，已选":""));return row;
            }
        };
        options(a,title,rows,current,chosen,note,note!=null);
    }
    static void options(Style a,String title,BaseAdapter rows,int current,IntConsumer chosen,String note,boolean library){
        Sheet sheet=new Sheet(a,title,library);
        int height=Math.max(80,Math.min(a.height()*2/3,rows.getCount()*a.touch(17)+16));
        ListView list=a.add(sheet.content,new ListView(a),F,height);
        list.setDivider(null);list.setDividerHeight(0);list.setVerticalScrollBarEnabled(false);
        if(note!=null){
            TextView hint=a.pad(a.text(note,13,a.DIM,false),20,6,20,14);
            hint.setLineSpacing(a.dp(3),1);list.addHeaderView(hint,null,false);
        }
        list.setAdapter(rows);
        list.setOnItemClickListener((view,v,n,id)->{
            int i=n-list.getHeaderViewsCount();if(i<0||i>=rows.getCount())return;
            sheet.dismiss();chosen.accept(i);
        });
        if(current>0)list.setSelection(Math.max(0,current-1));
        sheet.present(sheet.content);
    }
}
