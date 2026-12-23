package app.togata;

import android.view.View;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.util.concurrent.*;
import static app.togata.Style.*;

/** A single settings row checks manually, then opens the verified official asset. */
final class Updates {
    private final MainActivity a;
    private final ExecutorService worker=Executors.newSingleThreadExecutor();
    private Net.Transfer transfer;
    private Future<?> task;
    private int generation;
    private boolean busy;
    private UpdateRelease available;
    private Sheet bound;
    private LinearLayout row;
    private TextView label,value,notes;
    Updates(MainActivity a){this.a=a;}
    String current(){
        try{
            String version=a.getPackageManager().getPackageInfo(a.getPackageName(),0).versionName;
            return version==null?"":version;
        }catch(Exception e){return "";}
    }
    void bind(Sheet sheet){
        bound=sheet;
        row=sheet.stayingRow("检查更新"," ",()->activate(sheet));
        label=(TextView)row.getChildAt(0);value=(TextView)row.getChildAt(2);
        notes=a.add(sheet.content,a.pad(a.text("",13,a.DIM,false),20,0,20,12),F,W);
        notes.setLineSpacing(a.dp(3),1);
        sheet.dialog.setOnDismissListener(d->{
            if(bound==sheet){bound=null;row=null;label=value=notes=null;}
        });
        render();
    }
    private void render(){
        if(bound==null)return;
        label.setText(available==null?"检查更新":"更新");
        value.setText(busy?"检查中…":available==null?current():available.tag);
        row.setEnabled(!busy);
        String summary=available==null?"":available.notes;
        notes.setText(summary);
        notes.setVisibility(summary.isEmpty()?View.GONE:View.VISIBLE);
    }
    private void activate(Sheet sheet){
        if(busy)return;
        if(available!=null){
            String url=available.apkUrl();
            sheet.dismiss();a.external(url);
        }else check();
    }
    void check(){
        if(busy||!a.foreground)return;
        String installed=current();
        if(installed.isEmpty()){a.notice("无法获取当前版本，请稍后重试");return;}
        busy=true;int token=++generation;
        Net.Transfer request=new Net.Transfer();transfer=request;render();
        task=worker.submit(()->{
            UpdateRelease release=null;boolean newer=false;
            try{
                Net.Reply reply=request.get(UpdateRelease.API,256*1024);
                if(!UpdateRelease.API.equals(reply.url))throw new java.io.IOException("更新地址发生跳转");
                release=UpdateRelease.parse(reply.text());newer=release.newerThan(installed);
            }catch(Exception ignored){release=null;}
            final UpdateRelease result=release;final boolean newerResult=newer;
            a.ui.post(()->{
                if(token!=generation||!a.foreground||a.isFinishing()||a.isDestroyed())return;
                busy=false;transfer=null;task=null;
                receive(result,newerResult);
            });
        });
    }
    void receive(UpdateRelease release,boolean newer){
        available=release!=null&&newer&&release.hasApk?release:null;
        render();
        if(release==null)a.notice("检查更新失败，请稍后重试");
        else if(newer&&!release.hasApk)a.notice("新版本暂未提供 Android 安装包");
        else if(newer)a.notice("发现新版本，点击更新下载");
        else a.notice("当前已是最新稳定版");
    }
    void stop(){
        ++generation;busy=false;
        if(transfer!=null)transfer.cancel();
        if(task!=null)task.cancel(true);
        transfer=null;task=null;render();
    }
    void close(){stop();worker.shutdownNow();}
}
