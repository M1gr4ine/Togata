package app.togata;

import android.app.AlertDialog;
import android.text.Editable;
import android.text.InputType;
import android.text.TextWatcher;
import android.view.View;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.io.IOException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import static app.togata.Style.*;

/** User-operated API configuration. Opening a sheet never starts network work. */
final class TranslationSettings {
    private TranslationSettings() {}

    static void show(MainActivity a) {
        final List<TranslationProfiles.Profile> profiles;
        final TranslationProfiles.Profile current;
        try { profiles=TranslationProfiles.list(a); current=TranslationProfiles.current(a); }
        catch(IOException e) { a.notice("无法读取翻译配置"); return; }
        Sheet s=new Sheet(a,"翻译 API 配置");
        s.body("配置只保存在本机。使用 API 翻译时发送文字，服务商可能计费。");
        if(profiles.isEmpty()) s.body("还没有配置，先添加一套。");
        for(TranslationProfiles.Profile p:profiles) {
            String detail=p.provider()+" · "+p.model+" · "+p.masked();
            if(current!=null && current.id.equals(p.id)) detail+=" · 默认";
            LinearLayout row=a.add(s.content,a.tap(a.pad(a.col(),20,10,20,10),()->{
                s.dismiss();actions(a,p,current!=null && current.id.equals(p.id));
            }),F,W);
            row.setMinimumHeight(a.dp(64));
            a.add(row,a.text(p.name,16,a.PAPER,true),F,W);
            a.add(row,a.text(detail,13,a.DIM,false),F,W);
        }
        s.row("新增配置","",()->edit(a,null));
        s.show();
    }

    private static void actions(MainActivity a,TranslationProfiles.Profile p,boolean selected) {
        Sheet s=new Sheet(a,p.name);
        s.body(p.provider()+"\n"+p.model+"\n密钥 "+p.masked()+(selected?"\n默认配置":""));
        if(!selected) s.row("设为默认","",()->{
            try { TranslationProfiles.save(a,p); a.notice("已设为默认"); }
            catch(IOException e) { a.notice("无法设置默认配置"); }
            show(a);
        });
        s.row("编辑","",()->edit(a,p));
        s.row("删除","",()->new AlertDialog.Builder(a)
            .setTitle("删除翻译配置？").setMessage("将删除这套配置及其密钥。")
            .setNegativeButton("取消",(d,w)->show(a))
            .setPositiveButton("删除",(d,w)->{
                try { TranslationProfiles.delete(a,p.id); a.notice("已删除"); }
                catch(IOException e) { a.notice("无法删除配置"); }
                show(a);
            }).setOnCancelListener(d->show(a)).show());
        s.row("返回","",()->show(a));
        s.show();
    }

    private static void edit(MainActivity a,TranslationProfiles.Profile p) {
        new Editor(a,p).show();
    }

    private static final class Editor {
        final MainActivity a;
        final TranslationProfiles.Profile original;
        final Sheet sheet;
        final ExecutorService worker=Executors.newSingleThreadExecutor();
        final List<String> fetched=new ArrayList<>();
        EditText name,address,model,key;
        TextView status;
        TranslationApi request;
        Future<?> task;
        int generation;
        boolean allowSaved=true, closed;

        Editor(MainActivity a,TranslationProfiles.Profile p) {
            this.a=a;original=p;sheet=new Sheet(a,p==null?"新建翻译配置":"编辑翻译配置");
        }

        void show() {
            sheet.body("只有手动获取模型或测试连接才会联网。播放时仅发送当前需要翻译的文字；服务商可能计费，取消已发请求仍可能产生费用。");
            name=field("配置名称",original==null?"":original.name,false);
            sheet.stayingRow("选择供应商","预设或自定义",this::providers);
            ApiProvider initial=ApiProvider.ALL.get(0);
            address=field("API 地址",original==null?initial.endpoint:original.endpoint,false);
            model=field("模型 ID",original==null?initial.models.get(0):original.model,false);
            sheet.stayingRow("选择模型","预设及已获取的模型",this::models);
            key=field(original==null?"API 密钥":"API 密钥（留空保留当前地址的密钥）","",true);
            status=a.add(sheet.content,a.pad(a.text("",13,a.DIM,false),20,0,20,8),F,W);
            sheet.stayingRow("获取模型","仅在点击后联网",()->start(false));
            sheet.stayingRow("测试连接","可能产生费用",this::confirmTest);
            watch(address,()->{allowSaved=false;key.setText("");invalidate();});
            watch(key,this::invalidate);
            watch(model,()->{cancel();status.setText("");});
            LinearLayout footer=a.col();footer.setBackgroundColor(a.SURFACE);
            a.add(footer,a.tap(a.pad(a.text("保存并设为默认",16,a.RED,true),20,10,20,10),this::save),F,50);
            a.add(footer,a.tap(a.pad(a.text("返回",16,a.PAPER,false),20,10,20,10),()->{sheet.dismiss();TranslationSettings.show(a);}),F,50);
            sheet.dialog.setOnDismissListener(d->{
                closed=true;cancel();worker.shutdownNow();key.setText("");
            });
            sheet.showFixed(footer);
        }

        EditText field(String hint,String value,boolean secret) {
            EditText e=a.add(sheet.content,a.pad(new EditText(a),20,6,20,10),F,W);
            e.setSingleLine(true);e.setHint(hint);e.setTextColor(a.PAPER);e.setHintTextColor(a.DIM);
            e.setInputType(InputType.TYPE_CLASS_TEXT|(secret?InputType.TYPE_TEXT_VARIATION_PASSWORD:
                InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS));
            e.setSaveEnabled(false);e.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
            e.setText(value);return e;
        }

        void watch(EditText field,Runnable changed) {
            field.addTextChangedListener(new TextWatcher(){
                public void beforeTextChanged(CharSequence s,int start,int count,int after){}
                public void onTextChanged(CharSequence s,int start,int before,int count){changed.run();}
                public void afterTextChanged(Editable value){}
            });
        }

        void invalidate() { cancel();fetched.clear();if(status!=null)status.setText(""); }
        void cancel() {
            ++generation;
            if(request!=null)request.cancel();
            if(task!=null)task.cancel(true);
            request=null;task=null;
        }

        void providers() {
            String[] labels=new String[ApiProvider.ALL.size()+1];labels[0]="自定义地址";
            for(int i=0;i<ApiProvider.ALL.size();i++)labels[i+1]=ApiProvider.ALL.get(i).name;
            a.choices("选择供应商",labels,-1,n->{
                if(closed)return;
                allowSaved=false;key.setText("");invalidate();
                if(n>0){
                    ApiProvider provider=ApiProvider.ALL.get(n-1);
                    address.setText(provider.endpoint);
                    if(!provider.models.isEmpty())model.setText(provider.models.get(0));
                } else {address.setText("");model.setText("");}
            });
        }

        void models() {
            ApiProvider provider=ApiProvider.find(address.getText().toString().trim());
            LinkedHashSet<String> ids=new LinkedHashSet<>();
            if(provider!=null)ids.addAll(provider.models);
            ids.addAll(fetched);
            if(ids.isEmpty()){a.notice("可手动填写模型 ID，或点击获取模型");return;}
            List<String> values=new ArrayList<>(ids),labels=new ArrayList<>();
            for(String id:values)labels.add(provider==null?id:provider.modelLabel(id));
            a.choices("选择模型",labels.toArray(new String[0]),values.indexOf(model.getText().toString().trim()),
                n->{if(!closed)model.setText(values.get(n));});
        }

        String secret() throws IOException {
            String entered=key.getText().toString().trim();
            if(!entered.isEmpty())return entered;
            if(allowSaved && original!=null && original.reuse(address.getText().toString().trim()))return original.key;
            throw new IOException("请填写此地址的 API 密钥");
        }

        void confirmTest() {
            new AlertDialog.Builder(a).setTitle("测试连接？")
                .setMessage("将发送一句虚构台词进行翻译，服务商可能计费。")
                .setNegativeButton("取消",null)
                .setPositiveButton("测试",(d,w)->{if(!closed)start(true);}).show();
        }

        void start(boolean test) {
            cancel();
            final String endpoint=address.getText().toString().trim();
            String selected=model.getText().toString().trim();
            if(test && selected.isEmpty()){a.notice("请填写模型 ID");return;}
            if(selected.isEmpty())selected="model";
            try { request=new TranslationApi(endpoint,selected,secret()); }
            catch(IOException invalid){a.notice("请检查地址、模型和密钥");return;}
            final TranslationApi active=request;
            final int ticket=generation;
            status.setText(test?"正在测试…":"正在获取模型…");
            task=worker.submit(()->{
                List<String> result=null;
                try { result=test?active.translate(Collections.singletonList("The moon is bright tonight.")):active.models(); }
                catch(Exception ignored){}
                final List<String> received=result;
                a.ui.post(()->{
                    if(closed || ticket!=generation || a.isDestroyed() || a.isFinishing())return;
                    request=null;task=null;
                    if(received==null){status.setText(test?"测试失败，请检查配置":"获取失败，仍可使用预设或手动填写");return;}
                    if(test){status.setText("连接成功");return;}
                    fetched.clear();fetched.addAll(received);
                    status.setText("已获取 "+fetched.size()+" 个模型，请按需选择");
                });
            });
        }

        void save() {
            try {
                String label=name.getText().toString().trim();
                if(label.isEmpty())throw new IOException("请填写配置名称");
                TranslationProfiles.save(a,new TranslationProfiles.Profile(original==null?"":original.id,
                    label,address.getText().toString().trim(),model.getText().toString().trim(),secret()));
                sheet.dismiss();a.notice("配置已保存并设为默认");TranslationSettings.show(a);
            } catch(IOException ex) { a.notice(ex.getMessage()==null?"无法保存配置":ex.getMessage()); }
        }
    }
}
