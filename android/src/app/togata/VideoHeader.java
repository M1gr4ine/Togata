package app.togata;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;

/** Bounded prefix inspection. Never allocate from untrusted box sizes.
 * A tail moov or incomplete header stays unclassified until Media3 selects a track. */
final class VideoHeader {
    static final int LIMIT=96*1024;
    int width,height,seconds;
    long index=-1;
    String codec="";
    private final ByteBuffer data;
    private VideoHeader(byte[] bytes){data=ByteBuffer.wrap(bytes);}
    static VideoHeader inspect(byte[] bytes)throws IOException{
        if(bytes.length<12||bytes.length>LIMIT)throw new IOException("无效视频头");
        VideoHeader header=new VideoHeader(bytes);
        if(header.data.getInt(4)==0x66747970)header.boxes(0,bytes.length,0);
        else if(header.data.getInt(0)==0x1a45dfa3)header.ebml(0,bytes.length,0);
        else throw new IOException("不支持的视频头");
        return header;
    }
    void complete(byte[] tail){
        if(tail.length>LIMIT||index<0)return;
        VideoHeader extra=new VideoHeader(tail);
        extra.boxes(0,tail.length,0);
        if(extra.width>0){size(extra.width,extra.height);codec=extra.codec;}
        if(extra.seconds>0)seconds=extra.seconds;
    }
    private void size(int w,int h){
        if(width==0&&w>=16&&h>=16&&w<=16384&&h<=16384){width=w;height=h;}
    }
    private void duration(double value){
        if(value>0&&value<=86400)seconds=(int)Math.round(value);
    }
    private void boxes(int p,int end,int depth){
        while(p+8<=end){
            long size=data.getInt(p)&0xffffffffL;
            String tag=new String(data.array(),p+4,4,StandardCharsets.US_ASCII);
            int body=p+8;
            if(size==1&&body+8<=end){size=data.getLong(body);body+=8;}
            if(size<body-p||size>Long.MAX_VALUE-p)return;
            if(depth==0&&tag.equals("mdat")&&p+size>=end)index=p+size;
            int stop=(int)Math.min(end,p+size);
            if(depth<6&&tag.equals(new String[]{"moov","trak","mdia","minf","stbl","stsd"}[depth])){
                if(depth<5)boxes(body,stop,depth+1);
                else if(stop-body>=44&&data.getInt(body+4)>0){
                    int entry=body+8;
                    String type=new String(data.array(),entry+4,4,StandardCharsets.US_ASCII);
                    if(data.getInt(entry)>=36&&width==0&&type.matches("avc1|avc3|hvc1|hev1|vp09|av01|mp4v")){
                        size(data.getShort(entry+32)&65535,data.getShort(entry+34)&65535);
                        codec=type.startsWith("avc")?"H.264":type.startsWith("h")?"H.265":type.equals("vp09")?"VP9":type.equals("av01")?"AV1":"";
                    }
                }
            }else if(depth==1&&tag.equals("mvhd")&&stop-body>=20){
                int version=data.get(body)&255;
                if(version==0)duration((data.getInt(body+16)&0xffffffffL)/(double)(data.getInt(body+12)&0xffffffffL));
                if(version==1&&stop-body>=32)duration(data.getLong(body+24)/(double)(data.getInt(body+20)&0xffffffffL));
            }
            p=stop;
        }
    }
    private long integer(int p,int len){
        long n=0;
        for(int i=0;i<len;i++)n=n<<8|(data.get(p+i)&255);
        return n;
    }
    private int vint(int p){return Integer.numberOfLeadingZeros(data.get(p)&255)-23;}
    private void ebml(int p,int end,int parent){
        int width=0,height=0,scale=1000000;
        double ticks=0;
        while(p<end){
            int idSize=vint(p);
            if(idSize>4||p+idSize>=end)break;
            int id=(int)integer(p,idSize);p+=idSize;
            int n=vint(p);
            if(n>8||p+n>end)break;
            long size=integer(p,n)&((1L<<(7*n))-1);p+=n;
            int stop=(int)Math.min(end,p+size);
            if(parent==0&&id==0x18538067||parent==0x18538067&&(id==0x1549a966||id==0x1654ae6b)
                ||parent==0x1654ae6b&&id==0xae||parent==0xae&&id==0xe0)ebml(p,stop,id);
            else if(size>0&&size<=8&&p+size<=end){
                if(parent==0xe0&&size<=4){
                    if(id==0xb0)width=(int)integer(p,(int)size);
                    if(id==0xba)height=(int)integer(p,(int)size);
                }else if(parent==0x1549a966){
                    if(id==0x2ad7b1&&size<=4)scale=(int)integer(p,(int)size);
                    if(id==0x4489)ticks=size==4?data.getFloat(p):size==8?data.getDouble(p):0;
                }
            }
            p=stop;
        }
        if(parent==0xe0)size(width,height);
        if(parent==0x1549a966)duration(ticks*scale/1e9);
    }
}
