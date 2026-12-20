package app.togata;

import android.content.*;
import android.net.Uri;
import android.text.*;
import android.view.*;
import android.widget.*;
import java.util.*;
import static app.togata.Style.*;

/** Optional P2P index. Links are resolved only after the user selects an item. */
final class BtPage {
    static void show(MainActivity a,String initial){
        List<BtCatalog.Entry> all=BtCatalog.read(a.optionalArray("stations/bt-russia.json"),
            a.optionalArray("stations/bt-international.json"),a.optionalArray("stations/bt-qhd.json"));
        Sheet sheet=new Sheet(a,"BT 大片");
        sheet.body("片源站标称 4K / 2K，尚未验证播放。选择电影后再解析磁力链接。");
        EditText field=a.add(sheet.content,a.pad(new EditText(a),20,2,20,2),F,48);
        field.setSingleLine();field.setTextColor(a.PAPER);field.setHintTextColor(a.DIM);field.setTextSize(16);
        field.setHint("搜片名、年份、来源或 2K / 4K");
        TextView status=a.add(sheet.content,a.pad(a.text("",13,a.DIM,false),20,4,20,4),F,W);
        ListView list=a.add(sheet.content,new ListView(a),F,Math.max(a.dp(120),Math.min(a.dp(500),a.getResources().getDisplayMetrics().heightPixels-a.dp(260))));
        List<BtCatalog.Entry> visible=new ArrayList<>();
        BaseAdapter adapter=new BaseAdapter(){
            public int getCount(){return visible.size();}
            public BtCatalog.Entry getItem(int i){return visible.get(i);}
            public long getItemId(int i){return i;}
            public View getView(int i,View old,ViewGroup parent){
                TextView row=old instanceof TextView?(TextView)old:a.pad(a.text("",15,a.PAPER,false),20,12,20,12);
                row.setText(getItem(i).label());row.setLineSpacing(a.dp(4),1);return row;
            }
        };
        list.setAdapter(adapter);
        Runnable filter=()->{
            visible.clear();String q=field.getText().toString();
            for(BtCatalog.Entry e:all)if(BtCatalog.matches(e,q))visible.add(e);
            status.setText(visible.size()+" 条 · 站点标称画质");
            adapter.notifyDataSetChanged();
        };
        field.addTextChangedListener(new TextWatcher(){
            public void beforeTextChanged(CharSequence s,int st,int count,int after){}
            public void onTextChanged(CharSequence s,int st,int before,int count){filter.run();}
            public void afterTextChanged(Editable e){}
        });
        list.setOnItemClickListener((v,row,i,id)->{
            if(i<0||i>=visible.size())return;
            BtCatalog.Entry e=visible.get(i);
            sheet.dismiss();a.notice("正在读取 "+e.provider+" 的公开资源信息");
            a.searches.submit(()->{
                try{
                    Net.Reply reply=Net.get(e.request(),1024*1024,false);
                    String data=e.provider.equals("NNM-Club")?new String(reply.data,java.nio.charset.Charset.forName("windows-1251")):reply.text();
                    String link=BtCatalog.parse(e,data);
                    a.ui.post(()->{if(!a.isDestroyed()&&a.foreground)confirm(a,e,link);});
                }catch(Exception error){a.ui.post(()->{if(!a.isDestroyed()&&a.foreground)a.notice("解析失败，请稍后重试或换来源");});}
            });
        });
        field.setText(initial==null?"":initial);filter.run();sheet.present(sheet.content);
    }
    private static void confirm(MainActivity a,BtCatalog.Entry film,String link){
        Sheet confirm=new Sheet(a,film.title);
        confirm.body("BT 客户端可能向其他节点公开 IP、上传分片并占用流量。请仅使用有权使用的资源。站点标称画质，尚未核验。");
        confirm.row("交给 BT 客户端","",()->{
            try{a.startActivity(new Intent(Intent.ACTION_VIEW,Uri.parse(link)));}
            catch(ActivityNotFoundException e){a.notice("未找到 BT 客户端，可复制磁力链接");confirm(a,film,link);}
        });
        confirm.row("复制磁力链接","",()->{
            android.content.ClipboardManager clipboard=(android.content.ClipboardManager)a.getSystemService(Context.CLIPBOARD_SERVICE);
            if(clipboard!=null){clipboard.setPrimaryClip(ClipData.newPlainText("BT 磁力链接",link));a.notice("已复制磁力链接");}
        });
        confirm.show();
    }
}
