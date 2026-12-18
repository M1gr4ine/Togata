package app.togata;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Matrix;
import android.graphics.drawable.Drawable;
import android.widget.ImageView;

/** Keep the active figure in the frame when a cinema still is cropped to a phone. */
final class Still extends ImageView {
    private final float focus;
    Still(Context c,String id){
        super(c);
        switch(id){
            case "charge":focus=.82f;break;
            case "spring":focus=.56f;break;
            case "sprite-fright":focus=.62f;break;
            case "big-buck-bunny":case "dailydweebs":focus=.72f;break;
            case "sintel":focus=.68f;break;
            default:focus=.5f;break;
        }
        setScaleType(ScaleType.MATRIX);
    }
    @Override protected void onSizeChanged(int w,int h,int oldW,int oldH){
        super.onSizeChanged(w,h,oldW,oldH);crop();
    }
    @Override public void setImageBitmap(Bitmap b){super.setImageBitmap(b);crop();}
    private void crop(){
        Drawable d=getDrawable();if(d==null||getWidth()==0||getHeight()==0)return;
        int w=d.getIntrinsicWidth(),h=d.getIntrinsicHeight();
        float s=Math.max((float)getWidth()/w,(float)getHeight()/h);
        Matrix m=new Matrix();m.setScale(s,s);
        m.postTranslate(Math.round((getWidth()-w*s)*focus),Math.round((getHeight()-h*s)*.48f));setImageMatrix(m);
    }
}
