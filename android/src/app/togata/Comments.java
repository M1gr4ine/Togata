package app.togata;

import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.util.*;
import java.util.regex.*;
import java.util.zip.*;
import javax.xml.parsers.SAXParserFactory;
import org.xml.sax.*;
import org.xml.sax.helpers.DefaultHandler;
import org.json.*;

/** Read-only public feeds and explicit imports. No account, cookies or user identity. */
final class Comments {
    static final int MAX=4*1024*1024,MAX_ROWS=20000;
    static final String BILI="https://api.bilibili.com/x/";
    private static final Pattern VIDEO=Pattern.compile("(?i:BV)[A-Za-z0-9]{10}|(?:av|ep)[1-9][0-9]{0,17}");
    static final class Feed {
        final String label,bvid;final int page,duration;final long cid;
        Feed(String title,String b,int p,long id,int d){label=clean(title,80);bvid=b;page=p;cid=id;duration=d;}
        boolean matches(int seconds){
            int length=seconds;
            return length>0&&Math.abs(seconds-duration)<=Math.max(5,Math.min(60,length/100));
        }
        String name(){return Film.join("B 站","P"+page,format(duration),label);}
    }
    static String format(int sec){
        if(sec<=0)return "";
        return (sec/60)+":"+(sec%60<10?"0":"")+sec%60;
    }
    static List<Feed> index(JSONArray data,Film film,int length){
        List<Feed> result=new ArrayList<>();Set<Long> seen=new HashSet<>();
        for(int i=0;i<data.length();i++){
            JSONObject o=data.optJSONObject(i);
            if(o==null||film.year<=0||film.year!=o.optInt("year"))continue;
            if((film.id.isEmpty()||!film.id.equals(o.optString("id")))&&
               (film.titleKey.isEmpty()||!film.titleKey.equals(Film.norm(o.optString("title")))))continue;
            String b=o.optString("bvid");int page=o.optInt("page",1),duration=o.optInt("duration");long cid=o.optLong("cid");
            if(VIDEO.matcher(b).matches()&&cid>0&&page>0&&duration>0&&duration<86400&&seen.add(cid))
                result.add(new Feed(o.optString("name"),b,page,cid,duration));
        }
        result.sort(Comparator.comparingInt((Feed x)->x.matches(length)?0:1).thenComparingInt(x->Math.abs(x.duration-length)));
        return result;
    }
    /** Materialized from local metadata only. Prefer the bundled edition when a seed repeats it. */
    static final class Shelves{
        final List<Film> captions=new ArrayList<>(),indexed=new ArrayList<>(),sound=new ArrayList<>();
        Shelves(Collection<Film> catalog,Collection<Film> featured,JSONArray feeds){
            Set<String> captionKeys=new HashSet<>(),seen=new HashSet<>(),soundKeys=new HashSet<>();
            for(Collection<Film> pool:Arrays.asList(catalog,featured))for(Film f:pool){
                if(f.titleKey.isEmpty()||f.year<=0)continue;
                if(pool==catalog&&!f.subtitles.isEmpty()&&captionKeys.add(f.key()))
                    captions.add(f);
                if(pool==catalog&&(f.id.startsWith("commons:")||f.modern||f.station())&&f.hasSound()&&soundKeys.add(f.key()))
                    sound.add(f);
                if(!seen.contains(f.key())&&!index(feeds,f,f.seconds).isEmpty()){
                    indexed.add(f);seen.add(f.key());
                }
            }
        }
    }
    static String[] parseBv(String raw)throws IOException{
        String value=raw.trim(),bvid;int p=1;
        if(value.length()>2048)throw new IOException();
        if(VIDEO.matcher(value).matches())bvid=value;
        else{
            URI u;
            try{u=new URI(value);}catch(Exception e){throw new IOException();}
            if(!"https".equalsIgnoreCase(u.getScheme())||u.getRawUserInfo()!=null||u.getPort()!=-1||
                    !Arrays.asList("bilibili.com","www.bilibili.com","m.bilibili.com").contains(u.getHost()))throw new IOException();
            String path=u.getPath();
            if(!path.matches("/video/(?:BV[A-Za-z0-9]{10}|av[1-9][0-9]{0,17})/?|/bangumi/play/ep[1-9][0-9]{0,17}/?"))throw new IOException();
            String[] parts=path.split("/");bvid=parts[parts.length-1];
            if(u.getRawQuery()!=null)for(String arg:u.getRawQuery().split("&"))
                if(arg.startsWith("p=")){
                    if(!arg.matches("p=[1-9][0-9]{0,3}"))throw new IOException();
                    p=Integer.parseInt(arg.substring(2));
                }
        }
        return new String[]{bvid.regionMatches(true,0,"BV",0,2)?"BV"+bvid.substring(2):bvid,""+p};
    }
    static List<Feed> pages(String bvid,Net.Transfer http)throws Exception{
        if(!VIDEO.matcher(bvid).matches())throw new IOException();
        boolean ep=bvid.startsWith("ep"),av=bvid.startsWith("av");
        String url=ep?"https://api.bilibili.com/pgc/view/web/season?ep_id="+bvid.substring(2):
            BILI+"web-interface/view?"+(av?"aid="+bvid.substring(2):"bvid="+bvid);
        return pagesFrom(bvid,object(http.get(url,2<<20).text()));
    }
    static List<Feed> pagesFrom(String bvid,JSONObject response)throws Exception{
        boolean ep=bvid.startsWith("ep"),av=bvid.startsWith("av");
        if(response.optInt("code",-1)!=0)throw new IOException();
        JSONObject data=response.getJSONObject(ep?"result":"data");
        if(!ep&&!av&&!data.optString("bvid",bvid).equals(bvid))throw new IOException();
        if(av&&!data.optString("aid").equals(bvid.substring(2)))throw new IOException();
        JSONArray pages=data.getJSONArray(ep?"episodes":"pages");
        List<Feed> result=new ArrayList<>();
        for(int i=0;i<Math.min(pages.length(),1000);i++){
            JSONObject o=pages.optJSONObject(i);if(o==null||ep&&!o.optString("id").equals(bvid.substring(2)))continue;
            long cid=o.optLong("cid");int duration=ep?(int)Math.round(o.optLong("duration")/1000d):o.optInt("duration");
            int page=ep?1:o.optInt("page",i+1);
            String label=Film.join(data.optString("title"),ep?o.optString("long_title"):o.optString("part"));
            if(cid>0&&duration>0&&duration<86400&&page>0)result.add(new Feed(label,bvid,page,cid,duration));
        }
        if(result.isEmpty())throw new IOException();
        return result;
    }
    static String root(String raw)throws IOException{
        String value=Net.resolve(null,raw.trim()).replaceFirst("/+$","");
        URI uri=URI.create(value);
        if(value.length()>512||uri.getRawQuery()!=null||!uri.getRawPath().matches("(?:/[A-Za-z0-9_-]+)*")||
            value.contains("/comment/"))throw new IOException();
        return value.endsWith("/api/v2")?value+"/":value+"/api/v2/";
    }
    static final class Episode{
        final String label;final long number;
        Episode(String label,long number){this.label=clean(label,128);this.number=number;}
    }
    static List<Episode> episodes(JSONObject data)throws IOException{
        JSONArray films=data.optJSONArray("animes");if(films==null)throw new IOException();
        List<Episode> list=new ArrayList<>();
        for(int i=0;i<films.length()&&list.size()<60;i++){
            JSONObject film=films.optJSONObject(i);if(film==null)continue;
            String name=film.optString("animeTitle");JSONArray rows=film.optJSONArray("episodes");
            if(name.isEmpty()||rows==null)continue;
            for(int j=0;j<rows.length()&&list.size()<60;j++){
                JSONObject item=rows.optJSONObject(j);if(item==null)continue;
                long key=item.optLong("episodeId");
                if(key>0)list.add(new Episode(Film.join(name,item.optString("episodeTitle")),key));
            }
        }
        if(list.isEmpty())throw new IOException();return list;
    }
    static List<Episode> search(String endpoint,String title,Net.Transfer http)throws Exception{
        if(!MovieQuery.safe(title))throw new IOException();
        String url=root(endpoint)+"search/episodes?anime="+URLEncoder.encode(title,"UTF-8");
        return episodes(object(http.get(url,2<<20).text()));
    }
    static String service(String raw)throws IOException{
        String value=Net.resolve(null,raw.trim());
        URI u=URI.create(value);
        if(value.length()>512||u.getRawQuery()!=null||!u.getRawPath().matches("/(?:[A-Za-z0-9_-]+/)*api/v2/comment/[1-9][0-9]{0,17}"))
            throw new IOException();
        return value;
    }
    static List<Item> fetch(Feed f,Net.Transfer http)throws Exception{
        if(f.cid<=0)throw new IOException();
        return parse(http.get(BILI+"v1/dm/list.so?oid="+f.cid,MAX).data);
    }
    static final class Item {
        final long ms;final int color,mode;final String text;
        Item(long ms,int color,int mode,String text){this.ms=ms;this.color=color;this.mode=mode;this.text=text;}
    }
    private static String clean(String input,int max){
        if(input.length()>max*5)input=input.substring(0,max*5);
        String clean=input.replaceAll("[\\p{Cc}\\p{Cf}\\s]+"," ").trim();
        return clean.substring(0,clean.offsetByCodePoints(0,Math.min(max,clean.codePointCount(0,clean.length()))));
    }
    private static final class Rows extends DefaultHandler{
        final List<Item> lines=new ArrayList<>();final StringBuilder body=new StringBuilder();
        String field;
        public InputSource resolveEntity(String p,String s)throws SAXException{throw new SAXException("external entity");}
        public void startElement(String u,String l,String q,Attributes at){
            if(q.equals("d")){body.setLength(0);field=at.getValue("p");}
        }
        public void characters(char[] chars,int from,int len){if(field!=null&&body.length()<600)body.append(chars,from,Math.min(600,len));}
        public void endElement(String u,String l,String q){
            if(q.equals("d")&&field!=null){add(field,body.toString(),true);field=null;}
        }
        void add(String p,String text,boolean xml){
            if(lines.size()>=MAX_ROWS||p.length()>256)return;
            String[] v=p.split(",",6);if(v.length<(xml?4:3))return;
            try{
                double time=Double.parseDouble(v[0]);int mode=Integer.parseInt(v[1]);
                if(!Double.isFinite(time)||time<0||time>86400||mode<1||mode>5)return;
                int color=Integer.parseInt(v[xml?3:2]);String msg=clean(text,80);
                if(!msg.isEmpty())lines.add(new Item(Math.round(time*1000),0xff000000|(color&0xffffff),mode,msg));
            }catch(NumberFormatException ignored){}
        }
    }
    private static byte[] inflate(byte[] data,boolean raw)throws IOException{
        Inflater inf=new Inflater(raw);
        try(InputStream in=new InflaterInputStream(new ByteArrayInputStream(data),inf)){return Net.read(in,MAX,false);}
        finally{inf.end();}
    }
    // Keep malformed, deeply nested JSON out of platform parsers that use recursion.
    private static void validateDepth(String text)throws IOException{
        int depth=0;boolean string=false;
        for(int i=0;i<text.length();i++){
            char c=text.charAt(i);
            if(string){if(c=='\\')i++;else if(c=='"')string=false;continue;}
            if(c=='"')string=true;
            else if(c=='{'||c=='['){if(++depth>30)throw new IOException();}
            else if(c=='}'||c==']'){if(--depth<0)throw new IOException();}
            else if(c=='/'||c=='\''||c=='#')throw new IOException();
        }
        if(string||depth!=0)throw new IOException();
    }
    private static JSONObject object(String text)throws Exception{
        validateDepth(text);return new JSONObject(text);
    }
    static List<Item> parse(byte[] data)throws Exception{
        if(data.length==0||data.length>MAX)throw new IOException();
        if(data.length>1&&data[0]==(byte)0x1f&&data[1]==(byte)0x8b){
            try(GZIPInputStream in=new GZIPInputStream(new ByteArrayInputStream(data))){data=Net.read(in,MAX,false);}
        }else{
            int i=0;while(i<data.length&&data[i]>=0&&data[i]<=32)i++;
            if(i==data.length)throw new IOException();
            if(data[i]!='<'&&data[i]!='['&&data[i]!='{'&&data[i]!=(byte)0xef){
                try{data=inflate(data,true);}catch(IOException e){data=inflate(data,false);}
            }
        }
        String raw=new String(data,StandardCharsets.UTF_8).replaceFirst("^\\uFEFF","").trim();
        Rows rows=new Rows();
        if(raw.startsWith("<")){
            if(raw.contains("<!DOCTYPE")||raw.contains("<!ENTITY"))throw new IOException();
            SAXParserFactory f=SAXParserFactory.newInstance();f.setValidating(false);f.setNamespaceAware(false);
            f.newSAXParser().parse(new InputSource(new StringReader(raw)),rows);
        }else{
            validateDepth(raw);
            JSONArray messages=raw.startsWith("[")?new JSONArray(raw):new JSONObject(raw).getJSONArray("comments");
            for(int i=0;i<Math.min(messages.length(),MAX_ROWS);i++){
                JSONObject o=messages.optJSONObject(i);
                if(o!=null)rows.add(o.optString("p"),o.optString("m"),false);
            }
        }
        if(rows.lines.isEmpty())throw new IOException();
        rows.lines.sort(Comparator.comparingLong(item->item.ms));
        Map<String,Long> previous=new HashMap<>();
        rows.lines.removeIf(item->{
            Long at=previous.get(item.text);
            if(at!=null&&item.ms-at<2500)return true;
            previous.put(item.text,item.ms);return false;
        });
        return rows.lines;
    }
    static int lowerBound(List<Item> items,long ms){
        int lo=0,hi=items.size();
        while(lo<hi){int mid=(lo+hi)>>>1;if(items.get(mid).ms<ms)lo=mid+1;else hi=mid;}
        return lo;
    }
}
