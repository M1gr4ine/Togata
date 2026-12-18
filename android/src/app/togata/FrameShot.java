package app.togata;

import android.content.*;
import android.graphics.Bitmap;
import android.net.Uri;
import android.view.PixelCopy;
import java.io.*;
import java.text.SimpleDateFormat;
import java.util.*;

/** User-initiated capture of the unadorned SurfaceView. No continuous readback, gallery or storage permission. */
final class FrameShot {
    static final int SAVE=83;
    final PlayerPage page;
    final MainActivity a;
    Bitmap pending;
    boolean copying;
    FrameShot(PlayerPage p){page=p;a=p.a;}
    boolean available(){
        android.view.Surface surface=page.surface.getHolder().getSurface();
        return page.e.started&&!page.e.failed&&surface!=null&&surface.isValid()&&
            page.surface.getWidth()>0&&page.surface.getHeight()>0&&!copying&&pending==null;
    }
    void take(){
        if(!available()){a.notice(copying?"正在取景":"请在画面出现后留影");return;}
        int[] size=CinemaPlan.captureSize(page.surface.getWidth(),page.surface.getHeight(),Runtime.getRuntime().maxMemory());
        Bitmap frame;
        try{frame=Bitmap.createBitmap(size[0],size[1],Bitmap.Config.ARGB_8888);}
        catch(OutOfMemoryError|IllegalArgumentException unavailable){a.notice("没有足够空间保存画面");return;}
        int serial=page.e.serial;copying=true;
        try{
            PixelCopy.request(page.surface,frame,result->{
                copying=false;
                if(a.page!=page||!a.foreground||serial!=page.e.serial||a.isDestroyed()){frame.recycle();return;}
                if(result!=PixelCopy.SUCCESS){frame.recycle();a.notice("当前画面无法保存");return;}
                pending=frame;
                String name="Togata-"+new SimpleDateFormat("yyyyMMdd-HHmmss",Locale.ROOT).format(new Date())+".png";
                Intent save=new Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                    .setType("image/png").putExtra(Intent.EXTRA_TITLE,name);
                try{a.startActivityForResult(save,SAVE);}
                catch(ActivityNotFoundException|SecurityException ex){dispose();a.notice("系统未提供保存位置");}
            },a.ui);
        }catch(RuntimeException ex){copying=false;frame.recycle();a.notice("当前画面无法保存");}
    }
    void result(Uri uri){
        Bitmap frame=pending;pending=null;
        if(frame==null)return;
        if(uri==null||!"content".equals(uri.getScheme())){frame.recycle();return;}
        a.engine.fetch.submit(()->{
            String message;
            try(OutputStream out=a.getContentResolver().openOutputStream(uri,"w")){
                if(out==null||!frame.compress(Bitmap.CompressFormat.PNG,100,out))throw new IOException();
                message="已保存画面";
            }catch(IOException|RuntimeException ex){message="画面保存失败";}
            finally{frame.recycle();}
            String result=message;a.ui.post(()->{if(!a.isDestroyed())a.notice(result);});
        });
    }
    void dispose(){if(pending!=null){pending.recycle();pending=null;}}
}
