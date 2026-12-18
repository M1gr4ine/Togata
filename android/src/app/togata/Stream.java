package app.togata;

import androidx.media3.container.NalUnitUtil;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.util.*;
import java.util.regex.*;

/** Only render our checked clear VOD playlists. Media3 never gets the raw remote playlist. */
final class Stream {
    final byte[] manifest;
    final String first;
    final int seconds;
    int w,h;
    long origin=-1;
    byte[] master;
    List<HlsText.Track> text=Collections.emptyList();
    String codec="";
    private final long time=System.nanoTime();
    private static final LinkedHashMap<String,Stream> memory=new LinkedHashMap<>();
    private static void check(boolean ok)throws IOException{if(!ok)throw new IOException("不支持的播放清单或分片");}

    static Stream open(String url) throws IOException {
        synchronized(memory){
            Stream cached=memory.get(url);
            if(cached!=null&&System.nanoTime()-cached.time<180_000_000_000L)return cached;
        }
        Net.Reply root=Net.get(url,2<<20,false);
        List<String> lines=lines(root.text());
        Stream result=null;
        if(root.text().contains("#EXT-X-STREAM-INF:")){
            List<HlsText.Variant> variants=HlsText.variants(root.url,lines);
            for(HlsText.Variant v:variants.subList(0,Math.min(4,variants.size()))){
                try{
                    Net.Reply r=Net.get(v.url,2<<20,false);
                    Stream s=new Stream(r.url,lines(r.text()));
                    s.probe();
                    if(s.w==0){s.w=v.width;s.h=v.height;}
                    s.attach(v);result=s;break;
                }catch(IOException ignored){}
            }
            check(result!=null);
        }else{
            result=new Stream(root.url,lines);
            result.probe();
        }
        synchronized(memory){
            memory.put(url,result);
            long weight=0;
            for(Stream s:memory.values())weight+=s.manifest.length;
            while(memory.size()>18||weight>6*1024*1024)weight-=memory.remove(memory.keySet().iterator().next()).manifest.length;
        }
        return result;
    }
    void attach(HlsText.Variant v){text=Collections.unmodifiableList(v.text);master=v.master();}
    byte[] playlist(String root,String requested)throws IOException{
        if(requested.equals(root))return master==null?manifest:master;
        if(master!=null&&requested.equals(HlsText.VIDEO))return manifest;
        throw new IOException("未识别的子清单");
    }
    static List<String> lines(String s)throws IOException {
        List<String> result=new ArrayList<>();
        for(String line:s.split("\n",20002)){
            line=line.trim();
            check(line.length()<=8192&&result.size()<20000);
            if(!line.isEmpty())result.add(line);
        }
        check(!result.isEmpty()&&result.get(0).equals("#EXTM3U"));
        return result;
    }
    static boolean ignore(String line){
        return line.startsWith("#")&&!line.startsWith("#EXT")||line.startsWith("#EXT-X-VERSION:")||
            line.equals("#EXT-X-INDEPENDENT-SEGMENTS");
    }
    Stream(String base,List<String> lines) throws IOException {
        boolean ended=false;
        double total=0,pending=0;
        long seq=0;
        int longest=0,count=0;
        String head=null;
        StringBuilder body=new StringBuilder();
        for(int i=1;i<lines.size();i++){
            String line=lines.get(i);
            if(ignore(line))continue;
            check(!ended);
            if(line.equals("#EXT-X-ENDLIST")){ended=true;continue;}
            if(line.equals("#EXT-X-KEY:METHOD=NONE")||line.equals("#EXT-X-PLAYLIST-TYPE:VOD")||
               line.startsWith("#EXT-X-PROGRAM-DATE-TIME:"))continue;
            if(line.equals("#EXT-X-DISCONTINUITY")){body.append(line).append('\n');continue;}
            if(line.matches("#EXT-X-TARGETDURATION:[0-9]{1,3}")){
                int n=Integer.parseInt(line.substring(line.indexOf(':')+1));check(n>=1&&n<=180);
                longest=Math.max(n,longest);continue;
            }
            if(line.matches("#EXT-X-MEDIA-SEQUENCE:[0-9]{1,15}")){
                seq=Long.parseLong(line.substring(line.indexOf(':')+1));continue;
            }
            if(line.startsWith("#EXTINF:")){
                String value=line.substring(8).split(",",2)[0];
                check(pending==0&&value.matches("[0-9]{1,3}(?:\\.[0-9]{1,12})?"));
                pending=Double.parseDouble(value);check(pending>=.001&&pending<=180);continue;
            }
            check(!line.startsWith("#")&&pending>0&&++count<=6000);
            String url=Net.resolve(base,line);
            if(head==null)head=url;
            body.append("#EXTINF:").append(pending).append(",\n").append(url).append('\n');
            check(body.length()<=1536*1024);
            total+=pending;longest=Math.max(longest,(int)Math.ceil(pending));pending=0;
        }
        check(ended&&head!=null&&pending==0&&total>=1200&&total<=86400);
        first=head;seconds=(int)Math.round(total);
        manifest=("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-TARGETDURATION:"+longest+
            "\n#EXT-X-MEDIA-SEQUENCE:"+seq+"\n"+body+"#EXT-X-ENDLIST\n").getBytes(StandardCharsets.UTF_8);
    }
    private void probe()throws IOException{dimensions(Net.get(first,64*1024,true).data);}
    void dimensions(byte[] ts)throws IOException {
        byte[] es=new byte[ts.length];
        int video=-1,n=0;
        check(ts.length>=564);
        for(int p=0;p+188<=ts.length;p+=188){
            int f=ts[p+3]&255;
            check(ts[p]==0x47&&(ts[p+1]&128)==0&&(f&192)==0&&(f&48)!=0);
            int pid=((ts[p+1]&31)<<8)+(ts[p+2]&255);
            int offset=p+((f&32)==0?4:5+(ts[p+4]&255));
            if((f&16)==0||offset>=p+188)continue;
            if((ts[p+1]&64)!=0){
                if(offset+9>p+188||ts[offset]!=0||ts[offset+1]!=0||ts[offset+2]!=1||(ts[offset+3]&240)!=224)continue;
                if(origin<0&&offset+14<=p+188&&(ts[offset+7]&128)!=0&&(ts[offset+8]&255)>=5){
                    origin=((ts[offset+9]&14L)<<29)|((ts[offset+10]&255L)<<22)|((ts[offset+11]&254L)<<14)|
                        ((ts[offset+12]&255L)<<7)|((ts[offset+13]&254L)>>1);
                }
                offset+=9+(ts[offset+8]&255);
                if(offset>=p+188)continue;
                video=pid;
            }
            if(pid==video){int len=p+188-offset;System.arraycopy(ts,offset,es,n,len);n+=len;}
        }
        check(n>0);
        for(int i=3;i+8<n;i++){
            if(es[i-3]!=0||es[i-2]!=0||es[i-1]!=1)continue;
            try{
                if((es[i]&159)==7){
                    NalUnitUtil.SpsData s=NalUnitUtil.parseSpsNalUnit(es,i,n);
                    w=s.width;h=s.height;codec="H.264";
                }else if(es[i]==0x42&&(es[i+1]&7)!=0){
                    NalUnitUtil.H265SpsData s=NalUnitUtil.parseH265SpsNalUnit(es,i,n);
                    w=s.width;h=s.height;codec="H.265";
                }else continue;
                check(w>=16&&w<=16384&&h>=16&&h<=16384);return;
            }catch(RuntimeException ignored){return;}
        }
    }
}
