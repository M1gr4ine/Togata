package app.togata;

import androidx.media3.common.C;
import androidx.media3.datasource.DataSpec;
import androidx.media3.extractor.*;
import androidx.media3.extractor.mp4.Mp4Extractor;
import java.io.*;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.annotation.Config;
import static org.junit.Assert.*;

@RunWith(RobolectricTestRunner.class)
@Config(sdk=35,manifest=Config.NONE)
public class BtMediaChecks implements ExtractorOutput {
    private SeekMap map;
    private boolean video;
    @Override public TrackOutput track(int id,int type){
        video|=type==C.TRACK_TYPE_VIDEO;
        return new DiscardingTrackOutput();
    }
    @Override public void endTracks(){}
    @Override public void seekMap(SeekMap value){map=value;}

    @Test public void progressiveSeek()throws Exception{
        BtNativeChecks.check(new File(System.getProperty("bt.fixture")),this::extract);
    }
    private void extract(BtStream stream)throws Exception{
        BtDataSource source=new BtDataSource(stream);
        Mp4Extractor mp4=new Mp4Extractor();
        mp4.init(this);
        PositionHolder target=new PositionHolder();
        DataSpec file=new DataSpec(android.net.Uri.parse("bt:///video"));
        long length=stream.open().length;
        try{
            for(int percent:new int[]{0,80,30,95,10}){
                if(percent!=0){
                    SeekPoint point=map.getSeekPoints(map.getDurationUs()*percent/100).first;
                    target.position=point.position;
                    mp4.seek(point.position,point.timeUs);
                }
                int samples=0;
                for(int round=0;round<12&&samples<16;round++){
                    long start=target.position;
                    assertEquals(length-start,source.open(file.subrange(start)));
                    DefaultExtractorInput in=new DefaultExtractorInput(source,start,length);
                    while(samples<16){
                        int result=mp4.read(in,target);
                        if(result==Extractor.RESULT_SEEK)break;
                        assertEquals(Extractor.RESULT_CONTINUE,result);
                        samples++;
                    }
                    source.close();
                }
                assertEquals(16,samples);assertTrue(video);assertTrue(map.isSeekable());
                System.out.println("PASS Media3 MP4 "+percent+"% at byte "+target.position);
            }
            byte[] tail=new byte[64];
            assertEquals(49,source.open(file.subrange(length-49,60)));
            assertEquals(49,source.read(tail,3,60));
            assertEquals(C.RESULT_END_OF_INPUT,source.read(tail,0,1));
            assertEquals(0,source.read(tail,0,0));
            source.close();
            assertNull(source.getUri());
        }finally{source.close();mp4.release();}
    }
}
