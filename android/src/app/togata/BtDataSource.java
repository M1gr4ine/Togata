package app.togata;

import android.net.Uri;
import androidx.media3.common.C;
import androidx.media3.datasource.BaseDataSource;
import androidx.media3.datasource.DataSpec;
import java.io.*;

/** ProgressiveMediaSource reopens this source at exact container offsets after a seek. */
final class BtDataSource extends BaseDataSource {
    private final BtStream stream;
    private RandomAccessFile input;
    private long position,remaining;
    private Uri uri;
    BtDataSource(BtStream stream){super(true);this.stream=stream;}
    @Override public long open(DataSpec spec)throws IOException{
        transferInitializing(spec);
        BtStream.Video video=stream.open();
        position=spec.position;
        if(position>video.length)throw new EOFException();
        remaining=video.length-position;
        if(spec.length!=C.LENGTH_UNSET)remaining=Math.min(remaining,spec.length);
        if(remaining>0){
            stream.permit(position,1);
            input=new RandomAccessFile(video.file,"r");
            input.seek(position);
        }
        uri=spec.uri;transferStarted(spec);
        return remaining;
    }
    @Override public int read(byte[] dst,int offset,int count)throws IOException{
        if(count==0)return 0;
        if(remaining==0)return C.RESULT_END_OF_INPUT;
        int n=stream.permit(position,(int)Math.min(count,remaining));
        input.readFully(dst,offset,n);
        position+=n;remaining-=n;bytesTransferred(n);
        return n;
    }
    @Override public Uri getUri(){return uri;}
    @Override public void close()throws IOException{
        try{if(input!=null)input.close();}
        finally{input=null;if(uri!=null){uri=null;transferEnded();}}
    }
}
