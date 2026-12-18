package app.togata;

import java.io.*;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.*;
import java.util.regex.*;

/** No untrusted manifest tags reach Media3. WebVTT travels outside the video loader. */
final class HlsText {
    static final int CAP=2<<20;
    static final String VIDEO="https://video.togata.invalid/checked.m3u8";
    private static final Pattern ATTRIBUTE=Pattern.compile("([A-Z0-9-]{1,40})=(?:\"([^\"\\p{Cc}\\\\]*)\"|([^,\\s\"\\\\]+))(?:,|$)");
    private static final Pattern STAMP=Pattern.compile("(?m)^X-TIMESTAMP-MAP=([^\\n\\r]{1,200})");
    static void check(boolean ok)throws IOException{if(!ok)throw new IOException("字幕或清单不受支持");}
    private static Map<String,String> attributes(String line,String allowed)throws IOException{
        Map<String,String> attrs=new HashMap<>();Matcher matcher=ATTRIBUTE.matcher(line);
        int pos=line.indexOf(':')+1;check(pos>0&&pos<line.length()&&!line.endsWith(","));
        while(pos<line.length()){
            check(matcher.region(pos,line.length()).lookingAt());
            String key=matcher.group(1),value=matcher.group(2);
            if(value==null)value=matcher.group(3);
            check(allowed.contains(" "+key+" ")&&value.length()<=4096&&attrs.put(key,value)==null);
            pos=matcher.end();
        }
        return attrs;
    }
    static final class Track{
        final String group,name,lang,channel,url,label;
        final int rank;
        Track(String root,Map<String,String> m)throws IOException{
            group=m.getOrDefault("GROUP-ID","");name=m.getOrDefault("NAME","");
            lang=m.getOrDefault("LANGUAGE","");channel=m.getOrDefault("INSTREAM-ID","");
            check(!group.isEmpty()&&group.length()<=128&&!name.isEmpty()&&name.length()<=120&&lang.matches("[A-Za-z0-9-]{0,36}"));
            if("SUBTITLES".equals(m.get("TYPE"))){
                check(!m.containsKey("INSTREAM-ID")&&m.containsKey("URI"));
                url=Net.resolve(root,m.get("URI"));
            }else{
                check("CLOSED-CAPTIONS".equals(m.get("TYPE"))&&!m.containsKey("URI")&&
                    channel.matches("CC[1-4]|SERVICE(?:[1-9]|[1-5][0-9]|6[0-3])"));
                url="";
            }
            label=Film.join(name,lang,channel);rank=Captions.rank(label);
        }
    }
    static final class Variant{
        final String url,subtitles,closed;
        final List<Track> text=new ArrayList<>(),cc=new ArrayList<>();
        int width,height,bandwidth;
        Variant(String url,Map<String,String> m)throws IOException{
            check(m.getOrDefault("HDCP-LEVEL","NONE").equals("NONE"));
            this.url=url;subtitles=m.getOrDefault("SUBTITLES","");closed=m.getOrDefault("CLOSED-CAPTIONS","");
            if(m.containsKey("RESOLUTION")){
                String value=m.get("RESOLUTION");check(value.matches("[0-9]{1,5}x[0-9]{1,5}"));
                String[] sizes=value.split("x");width=Integer.parseInt(sizes[0]);height=Integer.parseInt(sizes[1]);
                check(width>=1&&height>=1&&width<=16384&&height<=16384);
            }
            String rate=m.getOrDefault("BANDWIDTH","1");check(rate.matches("[0-9]{1,9}"));
            bandwidth=Math.max(1,Integer.parseInt(rate));
        }
        byte[] master(){
            if(cc.isEmpty()&&!"NONE".equals(closed))return null;
            StringBuilder out=new StringBuilder("#EXTM3U\n#EXT-X-VERSION:7\n");
            for(Track t:cc){
                // Never reuse a remote URI, title or tag here. Channel and language are allowlisted.
                out.append("#EXT-X-MEDIA:TYPE=CLOSED-CAPTIONS,GROUP-ID=\"cc\",NAME=\"").append(t.channel)
                    .append("\",INSTREAM-ID=\"").append(t.channel).append('"');
                if(!t.lang.isEmpty())out.append(",LANGUAGE=\"").append(t.lang).append('"');
                out.append('\n');
            }
            out.append("#EXT-X-STREAM-INF:BANDWIDTH=").append(bandwidth).append(",CLOSED-CAPTIONS=")
                .append(cc.isEmpty()?"NONE":"\"cc\"").append('\n').append(VIDEO).append('\n');
            return out.toString().getBytes(StandardCharsets.UTF_8);
        }
    }
    static List<Variant> variants(String root,List<String> lines)throws IOException{
        List<Variant> variants=new ArrayList<>();List<Track> media=new ArrayList<>();
        for(int i=1;i<lines.size();i++){
            String line=lines.get(i);
            if(Stream.ignore(line))continue;
            if(line.startsWith("#EXT-X-MEDIA:")){
                check(media.size()<32);
                media.add(new Track(root,attributes(line," TYPE GROUP-ID NAME LANGUAGE ASSOC-LANGUAGE AUTOSELECT DEFAULT FORCED CHARACTERISTICS INSTREAM-ID URI ")));
                continue;
            }
            check(line.startsWith("#EXT-X-STREAM-INF:")&&++i<lines.size()&&!lines.get(i).startsWith("#")&&variants.size()<32);
            variants.add(new Variant(Net.resolve(root,lines.get(i)),attributes(line,
                " BANDWIDTH AVERAGE-BANDWIDTH PROGRAM-ID CODECS SUPPLEMENTAL-CODECS RESOLUTION FRAME-RATE HDCP-LEVEL VIDEO-RANGE SUBTITLES CLOSED-CAPTIONS ")));
        }
        for(Variant v:variants){
            for(Track t:media){
                if(!t.url.isEmpty()&&t.group.equals(v.subtitles))v.text.add(t);
                if(!t.channel.isEmpty()&&t.group.equals(v.closed)&&!"NONE".equals(v.closed))v.cc.add(t);
            }
            check(v.cc.size()<=16&&v.text.size()<=24);
            v.text.sort(Comparator.comparingInt(t->t.rank));
        }
        check(!variants.isEmpty());
        variants.sort(Comparator.comparingLong((Variant v)->-(long)v.width*v.height).thenComparingInt(v->-v.bandwidth));
        return variants;
    }

    interface Loader{Net.Reply get(String url,int limit)throws IOException;}
    static final class Chunk{
        final String url;final long from,to;
        List<Captions.Line> text;
        Chunk(String url,long from,long to){this.url=url;this.from=from;this.to=to;}
        boolean covers(long ms){return from<=ms&&ms<to;}
    }
    // Instance belongs to one selected track. A single worker loads at most one chunk per request.
    static final class Reader{
        final List<Chunk> chunks=new ArrayList<>();
        final Loader loader;final Track track;final int seconds;final long origin;
        int remaining=CAP,count;boolean initialized;
        Reader(Track track,int seconds,long origin,Loader loader){
            this.track=track;this.seconds=seconds;this.origin=origin;this.loader=loader;
        }
        private Net.Reply get(String url)throws IOException{
            check(remaining>0&&!Thread.currentThread().isInterrupted());
            Net.Reply data=loader.get(url,remaining);
            check(data.data.length>0&&data.data.length<=remaining);
            remaining-=data.data.length;return data;
        }
        private String utf8(Net.Reply r)throws IOException{
            return StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(r.data)).toString().replaceFirst("^\\uFEFF","").trim();
        }
        private void start()throws IOException{
            Net.Reply root=get(track.url);String text=utf8(root);
            if(text.startsWith("WEBVTT")){
                Chunk one=new Chunk(root.url,0,Long.MAX_VALUE);one.text=decode(one,text);chunks.add(one);
            }else{
                List<String> lines=Stream.lines(text);
                boolean ended=false;double start=0,pending=0;
                for(int i=1;i<lines.size();i++){
                    String line=lines.get(i);if(Stream.ignore(line))continue;
                    check(!ended);
                    if(line.equals("#EXT-X-ENDLIST")){ended=true;continue;}
                    if(line.equals("#EXT-X-KEY:METHOD=NONE")||line.equals("#EXT-X-PLAYLIST-TYPE:VOD")||
                        line.matches("#EXT-X-MEDIA-SEQUENCE:[0-9]{1,15}")||line.matches("#EXT-X-TARGETDURATION:[0-9]{1,5}"))continue;
                    if(line.startsWith("#EXTINF:")){
                        String value=line.substring(8).split(",",2)[0];check(pending==0&&value.matches("[0-9]{1,5}(?:\\.[0-9]{1,12})?"));
                        pending=Double.parseDouble(value);check(pending>0&&pending<=86400);continue;
                    }
                    check(!line.startsWith("#")&&pending>0&&chunks.size()<64);
                    chunks.add(new Chunk(Net.resolve(root.url,line),Math.round(start*1000),Math.round((start+pending)*1000)));
                    start+=pending;pending=0;
                }
                check(ended&&pending==0&&!chunks.isEmpty()&&Math.abs(start-seconds)<=Math.max(5,Math.min(60,seconds*.01)));
            }
            initialized=true;
        }
        private List<Captions.Line> decode(Chunk part,String text)throws IOException{
            check(text.equals("WEBVTT")||text.startsWith("WEBVTT\n")||text.startsWith("WEBVTT\r")||
                text.startsWith("WEBVTT ")||text.startsWith("WEBVTT\t"));
            check(!text.contains("#EXT-X-")&&!text.contains("#EXTM3U"));
            try{
                long shift=0;
                Matcher m=STAMP.matcher(text);
                if(m.find()){
                    long local=-1,pts=-1;
                    for(String entry:m.group(1).split(",")){
                        String pair=entry.trim();
                        if(pair.startsWith("LOCAL:"))local=Captions.stamp(pair.substring(6));
                        else if(pair.matches("MPEGTS:[0-9]{1,10}"))pts=Long.parseLong(pair.substring(7));
                    }
                    check(local>=0&&pts>=0&&pts<(1L<<33));
                    long delta=pts-(origin>=0?origin:0);
                    if(delta>1L<<32)delta-=1L<<33;
                    if(delta<-(1L<<32))delta+=1L<<33;
                    shift=Math.round(delta/90.0)-local;
                }
                if(!text.contains("-->"))return Collections.emptyList();
                List<Captions.Line> raw=Captions.parse(text);
                count+=raw.size();check(count<=20000);
                List<Captions.Line> out=new ArrayList<>(raw.size());
                for(Captions.Line cue:raw){
                    long from=cue.start+shift,to=cue.end+shift;
                    if(to>part.from&&from<part.to&&from<seconds*1000L)out.add(new Captions.Line(from,to,cue.text));
                }
                return out;
            }catch(IllegalArgumentException ex){throw new IOException("无效 WebVTT");}
        }
        Chunk at(long ms)throws IOException{
            if(!initialized)start();
            for(Chunk part:chunks)if(part.covers(ms)){
                if(part.text==null)part.text=decode(part,utf8(get(part.url)));
                return part;
            }
            Chunk end=new Chunk("",chunks.get(chunks.size()-1).to,Long.MAX_VALUE);
            end.text=Collections.emptyList();return end;
        }
    }
}
