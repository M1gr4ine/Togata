package app.togata;

import java.util.*;
import java.util.regex.*;
import java.nio.ByteBuffer;
import java.nio.charset.*;

final class Captions {
    static final int MAX=3*1024*1024;
    static final class Line {
        final long start,end;final String text;
        Line(long s,long e,String t){start=s;end=e;text=t;}
    }
    private static final String TIME="(?:[0-9]{1,2}:)?[0-9]{1,2}:[0-9]{2}[.,][0-9]{1,3}";
    private static final Pattern RANGE=Pattern.compile("(?m)^\\s*("+TIME+")\\s*-->\\s*("+TIME+")[^\\n]*\\n");
    private static final Pattern ASS_STYLE=Pattern.compile("\\{\\\\[^}]{0,200}\\}");
    private static final Pattern TAG=Pattern.compile("<[^>]{0,200}>");
    private static final Pattern CONTROL=Pattern.compile("[\\p{Cf}\\x00]");
    static int rank(String raw){
        String name=raw.trim().toLowerCase(Locale.ROOT);
        if(name.matches(".*(?:繁|zh[-_](?:tw|hk|mo|hant)|cht|traditional).*"))return 1;
        if(name.matches(".*(?:简|中[文英字]|mandarin|chinese|(?<![a-z])(?:zh|chi|chs|cmn|zho)(?![a-z])).*"))return 0;
        if(name.matches(".*(?<![a-z])cc(?![a-z]).*")||name.contains("closed caption")||name.contains("听障"))return 2;
        if(name.contains("english")||name.startsWith("en")||name.contains("英语"))return 3;
        return 4;
    }
    static int preferred(List<Source> sources){return preferred(sources,Collections.emptySet());}
    static int preferred(List<Source> sources,Set<Integer> rejected){
        int n=-1,score=Integer.MAX_VALUE;
        for(int i=0;i<sources.size();i++){
            if(rejected.contains(i))continue;
            Source s=sources.get(i);int r=rank(s.label+" "+s.data.optString("language"));
            if(r<score){n=i;score=r;}
        }
        return n;
    }
    static String decode(byte[] data){return decode(data,null);}
    static String decode(byte[] data,Source catalogTrack){
        if(data.length>MAX)throw new IllegalArgumentException();
        if(catalogTrack!=null&&"windows-1252".equalsIgnoreCase(catalogTrack.data.optString("encoding")))
            return new String(data,Charset.forName("windows-1252"));
        if(data.length>=2&&(data[0]==-1&&data[1]==-2||data[0]==-2&&data[1]==-1))return new String(data,StandardCharsets.UTF_16);
        try{return StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(data)).toString();}
        catch(CharacterCodingException invalid){return new String(data,Charset.forName("GB18030"));}
    }
    static long stamp(String raw){
        String t=raw.trim().replace(',','.');
        int i=t.indexOf('.');if(i<=0)throw new IllegalArgumentException();
        long value=0;
        for(String part:t.substring(0,i).split(":")){
            if(part.length()>2)throw new IllegalArgumentException();
            value=value*60+Integer.parseInt(part);
        }
        return value*1000+Integer.parseInt((t.substring(i+1)+"000").substring(0,3));
    }
    private static void add(List<Line> result,String a,String b,String body){
        if(body.length()>4000||result.size()>=30000)return;
        try{
            long start=stamp(a),end=stamp(b);
            String text=ASS_STYLE.matcher(body).replaceAll("").replace("\\N","\n").replace("\\n","\n");
            text=TAG.matcher(text).replaceAll("").replace("&lt;","<").replace("&gt;",">").replace("&amp;","&")
                .replace("&nbsp;"," ");
            text=CONTROL.matcher(text).replaceAll("").trim();
            if(!text.isEmpty()&&start>=0&&end>start&&text.length()<1200)result.add(new Line(start,end,text));
        }catch(IllegalArgumentException ignored){}
    }
    static List<Line> parse(String input){
        if(input.length()>MAX)throw new IllegalArgumentException();
        String text=input.replaceFirst("^\\uFEFF","").replace("\r\n","\n").replace('\r','\n');
        List<Line> lines=new ArrayList<>();
        if(!text.startsWith("WEBVTT")&&text.contains("Dialogue:")){
            for(String row:text.split("\n"))if(row.startsWith("Dialogue:")){
                String[] v=row.substring(9).split(",",10);
                if(v.length==10)add(lines,v[1],v[2],v[9]);
            }
        }else{
            for(String block:text.split("\n[ \\t]*\n+")){
                Matcher m=RANGE.matcher(block);if(!m.find())continue;
                add(lines,m.group(1),m.group(2),block.substring(m.end()));
            }
        }
        if(lines.isEmpty())throw new IllegalArgumentException();
        lines.sort(Comparator.comparingLong(l->l.start));return lines;
    }
    static String at(List<Line> lines,long ms){
        int lo=0,hi=lines.size();
        while(lo<hi){int m=(lo+hi)>>>1;if(lines.get(m).start<=ms)lo=m+1;else hi=m;}
        for(int i=lo-1;i>=Math.max(0,lo-5);i--){Line l=lines.get(i);if(l.end>ms)return l.text;}
        return "";
    }
}
