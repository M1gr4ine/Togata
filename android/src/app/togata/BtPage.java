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
        List<BtCatalog.Entry> all=new ArrayList<>();
        Sheet sheet=new Sheet(a,"BT 大片");
        sheet.body("长片优先展示原有低清版本的升级候选。输入 4K、2K、1080p 或 720p 分档。");
        EditText field=a.add(sheet.content,a.pad(new EditText(a),20,2,20,2),F,48);
        field.setSingleLine();field.setTextColor(a.PAPER);field.setHintTextColor(a.DIM);field.setTextSize(16);
        field.setHint("搜片名、年份、画质或「升级」");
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
            for(BtCatalog.Entry e:all)if(q.isEmpty()||BtCatalog.matches(e,q))visible.add(e);
            status.setText(all.isEmpty()?"正在读取长片目录…":visible.size()+" 条 · 站点标称画质");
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
            sheet.dismiss();
            String typed=field.getText().toString().trim().toLowerCase(Locale.ROOT);
            if(typed.equals("4k"))typed="2160p";
            if(typed.equals("2k"))typed="1440p";
            if(e.has(typed)){resolve(a,e,typed);return;}
            if(Integer.bitCount(e.grades)==1){resolve(a,e,e.quality);return;}
            Sheet versions=new Sheet(a,e.title);
            for(String q:BtCatalog.TIERS)if(e.has(q) && (!typed.equals("升级") || BtCatalog.bit(q)>BtCatalog.bit(e.prior+"p")))
                versions.row(BtCatalog.pretty(q),"站点标称",()->resolve(a,e,q));
            versions.show();
        });
        field.setText(initial==null?"":initial);filter.run();sheet.present(sheet.content);
        a.searches.submit(()->{
            List<BtCatalog.Entry> data=BtCatalog.expanded(a.optionalArray("stations/bt-features.json"),
                BtCatalog.read(a.optionalArray("stations/bt-russia.json"),a.optionalArray("stations/bt-international.json"),
                    a.optionalArray("stations/bt-qhd.json"),a.optionalArray("stations/bt-upgrades.json")));
            a.ui.post(()->{
                if(a.isDestroyed()||!sheet.dialog.isShowing())return;
                all.addAll(data);filter.run();
                if(all.isEmpty())status.setText("未能载入片单");
            });
        });
    }
    private static void resolve(MainActivity a,BtCatalog.Entry e,String grade){
        resolve(a,e,grade,null);
    }
    static void resolveVerified(MainActivity a,BtVerified.Record record){
        if(!record.valid(System.currentTimeMillis())){a.notice("验证记录已过期，请重新核验");return;}
        resolve(a,record.source,record.grade,record);
    }
    private static void resolve(MainActivity a,BtCatalog.Entry e,String grade,BtVerified.Record record){
        a.notice("正在读取 "+e.provider+" 的公开资源信息");
        a.searches.submit(()->{
            try{
                BtCatalog.Entry route=e;
                if(record!=null && e.provider.equals("NNM-Club")){
                    for(BtCatalog.Entry candidate:BtCatalog.read(a.optionalArray("stations/bt-qhd.json")))
                        if(candidate.url.equals(e.url) && candidate.provider.equals(e.provider) &&
                            candidate.year==e.year && candidate.has(grade) &&
                            (candidate.imdb.isEmpty()||candidate.imdb.equals(e.imdb))){route=candidate;break;}
                }
                Net.Reply reply=Net.get(route.request(),1024*1024,false);
                String data=route.provider.equals("NNM-Club")?new String(reply.data,java.nio.charset.Charset.forName("windows-1251")):reply.text();
                String link=BtCatalog.parse(route,data,grade,record);
                if(record!=null){
                    if(!record.valid(System.currentTimeMillis()))throw new java.io.IOException("验证记录已过期");
                    record.verify(link);
                }
                a.ui.post(()->{if(!a.isDestroyed()&&a.foreground)confirm(a,e,link);});
            }catch(Exception error){a.ui.post(()->{if(!a.isDestroyed()&&a.foreground)a.notice("解析失败，请稍后重试或换来源");});}
        });
    }
    private static void confirm(MainActivity a,BtCatalog.Entry film,String link){
        Sheet confirm=new Sheet(a,film.title);
        confirm.body("BT 客户端可能向其他节点公开 IP、上传分片并占用流量。请仅使用有权分享的资源。Android 端只传递磁力链接，无法扫描外部客户端接收的文件。请先检查文件清单，勿打开可执行附件。");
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
