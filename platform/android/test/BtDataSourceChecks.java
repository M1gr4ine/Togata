package app.togata.next;

import android.net.Uri;
import androidx.media3.common.C;
import androidx.media3.datasource.DataSpec;
import java.io.*;
import java.util.Arrays;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.annotation.Config;
import static org.junit.Assert.*;

@RunWith(RobolectricTestRunner.class)
@Config(sdk=35,manifest=Config.NONE)
public class BtDataSourceChecks {
    @Test public void readsAndSeeks()throws Exception{
        File root=new File(System.getProperty("bt.fixture"));
        BtNativeChecks.check(root,stream->{
            BtDataSource source=new BtDataSource(stream);
            DataSpec spec=new DataSpec(Uri.parse("bt:///video"));
            long length=stream.open().length;
            try(RandomAccessFile expected=new RandomAccessFile(new File(root,"seed/movie/film.mp4"),"r")){
                for(long at:new long[]{0,length-100,length/2,32767}){
                    int wanted=(int)Math.min(100000,length-at);
                    assertEquals(length-at,source.open(spec.subrange(at)));
                    byte[] actual=new byte[wanted],reference=new byte[wanted];
                    expected.seek(at);expected.readFully(reference);
                    int done=0;
                    while(done<wanted){
                        int n=source.read(actual,done,wanted-done);
                        assertTrue(n>0);done+=n;
                    }
                    assertArrayEquals(reference,actual);
                    source.close();
                }
                assertEquals(49,source.open(spec.subrange(length-49,60)));
                byte[] tail=new byte[70];
                assertEquals(49,source.read(tail,3,60));
                assertEquals(C.RESULT_END_OF_INPUT,source.read(tail,0,1));
                assertEquals(0,source.read(tail,0,0));
                source.close();
                assertNull(source.getUri());
                try{source.open(spec.subrange(length+1));fail("past end");}catch(EOFException expectedFailure){}
                assertEquals(0,source.open(spec.subrange(length)));
                assertEquals(C.RESULT_END_OF_INPUT,source.read(tail,0,1));
                source.close();
                assertNull(source.getUri());
            }finally{source.close();}
        });
    }
}
