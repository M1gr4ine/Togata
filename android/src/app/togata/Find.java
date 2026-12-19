package app.togata;

import org.json.*;
import java.io.*;
import java.net.*;
import java.util.*;
import java.util.regex.*;
import java.util.function.Consumer;
import java.util.concurrent.ConcurrentHashMap;

final class Find {
    private static final Pattern BLOCK=Pattern.compile(
        "付费|付費|收费|收費|试看|試看|会员|會員|点播券|购片|购买|購買|包月|VIP|paywall|premium|限免|成人|伦理|倫理|情色|色情|福利姬|里番|裏番|无码|無碼|三级|三級|十八禁|18\\+|AV女优|AV女優|性爱|性愛|写真集|寫真集|(?<![a-z])(?:paid|av|xxx|adult|porn|hentai)(?![a-z])"+
        "|连续剧|連續劇|电视剧|電視劇|剧集|劇集|综艺|綜藝|短剧|短劇|[韩韓日美国國台港泰英网網漫]剧|海外剧|欧美剧|日韩剧|動漫劇|动漫剧|番剧|番劇|網絡劇|网络剧|漫劇|动态漫|動態漫|動漫連載|动漫连载|AI漫|AI短片|有声书|有聲書|广播剧|廣播劇|剧情解读|劇情解讀|解说|解說|演唱会|真人秀|讲解|講解|速看|混剪|影评|影評|电影剪辑|短视频|连续集|国产剧|國產劇|预告|預告|花絮|片段|精彩剪辑|trailer|teaser|preview"+
        "|第\\s*[一二三四五六七八九十0-9]+\\s*[季集话話期]|(?:全|更新至|共)\\s*\\d+\\s*[集期话話]|S\\d{1,2}E\\d+|^EP?\\d+|^(?:上|下)(?:集|部|篇)$|^Part\\s*\\d+",Pattern.CASE_INSENSITIVE);
    private static final Pattern SUFFIX=Pattern.compile(
        "[\\[（(【]?\\s*(?:国语版?|國語版?|粤语版?|粵語版?|原声版?|原聲版?|普通话版?|英语版?|日语版?|中字|中文字幕|高清|蓝光|正片|完整版|HD|BD|UHD|720p|1080p|1440p|2160p|2K|4K|(?:19|20)\\d\\d(?=[\\]）)】]))\\s*[\\]）)】]?$",Pattern.CASE_INSENSITIVE);
    private static final Pattern YEAR=Pattern.compile("(?<!\\d)(?:18[89]|19\\d|20\\d)\\d(?!\\d)");
    private final String name,endpoint;
    private final String query,norm;
    private final MovieQuery terms;
    private static final Map<String,Map<String,String>> classes=new ConcurrentHashMap<>();
    private final Quality quality;
    Find(JSONObject rule,String query){this(rule,query,Quality.AUTO);}
    Find(JSONObject rule,String query,Quality wanted){
        quality=wanted;
        name=rule.optString("name");endpoint=rule.optString("url");
        terms=new MovieQuery(query);this.query=terms.title;norm=terms.norm;
    }
    private static String field(JSONObject o,String k){return o==null||o.isNull(k)?"":o.optString(k).trim();}
    static boolean eligible(JSONObject item){
        if(item==null||!field(item,"vod_id").matches("[0-9]{1,18}")||
            field(item,"vod_name").isEmpty()||field(item,"vod_name").length()>512||
            field(item,"vod_play_url").length()>131072||field(item,"vod_play_from").length()>4096||
            item.optInt("vod_total")>1||field(item,"vod_status").equals("0")||
            !field(item,"vod_pwd").isEmpty()||!field(item,"vod_pwd_play").isEmpty())return false;
        for(String k:new String[]{"vod_points","vod_points_play","vod_points_down","vod_lock","vod_is_vip","vod_vip","is_vip","vod_pay","vod_is_pay","vod_trysee","vod_group_id","vod_price","is_pay","pay"})
            if(!field(item,k).matches("(?i)(0(?:\\.0+)?|false|no)?"))return false;
        if(!field(item,"is_free").matches("(?i)(1|true|yes)?"))return false;
        for(String k:new String[]{"vod_name","vod_sub","type_name","vod_class","vod_remarks","vod_tag","vod_version","vod_state"}){
            String value=field(item,k);
            if(k.equals("vod_name")&&(value.equals("爱的成人式")||value.equals("预告犯")))continue;
            if(BLOCK.matcher(value).find())return false;
        }
        return !BLOCK.matcher(field(item.optJSONObject("type"),"type_name")).find();
    }
    private static String clean(JSONObject item,int limit,String... names){
        for(String n:names){
            String s=field(item,n);
            if(s.isEmpty()||s.matches("(?i)未知|暂无|0|null|n/a"))continue;
            s=s.substring(0,Math.min(s.length(),limit*4)).replaceAll("<[^>]{0,200}>"," ").replace("&nbsp;"," ")
                .replace("&amp;","&").replaceAll("[\\s\\p{Cc}]+"," ").trim();
            return s.substring(0,Math.min(s.length(),limit));
        }
        return "";
    }
    Film parse(JSONObject item)throws JSONException {
        if(!eligible(item))return null;
        String raw=clean(item,160,"vod_name"),title=raw;
        for(int i=0;i<3;i++){
            String next=SUFFIX.matcher(title).replaceFirst("").trim();
            if(next.length()<2||next.equals(title))break;
            title=next;
        }
        Matcher ym=YEAR.matcher(clean(item,40,"vod_year","vod_pubdate")+" "+raw.substring(title.length()));
        int year=ym.find()?Integer.parseInt(ym.group()):0;
        if(!MovieQuery.validYear(year))return null;
        while(ym.find())if(Integer.parseInt(ym.group())!=year)return null;
        if(year>0&&title.length()>5&&title.endsWith(""+year)&&!Character.isDigit(title.charAt(title.length()-5)))
            title=title.substring(0,title.length()-4).trim();
        JSONArray variants=new JSONArray();
        Set<String> seen=new HashSet<>();
        String[] lines=field(item,"vod_play_url").split("\\$\\$\\$",25);
        String[] names=field(item,"vod_play_from").split("\\$\\$\\$",25);
        for(int i=0;i<Math.min(lines.length,24)&&variants.length()<8;i++){
            if(i<names.length&&BLOCK.matcher(names[i]).find())continue;
            String[] versions=lines[i].split("#",17);
            if(versions.length>16)continue;
            for(String v:versions){
                int sep=v.startsWith("https://")?-1:v.indexOf('$');
                String label=sep>0?v.substring(0,sep).trim():"";
                if(label.length()>48||BLOCK.matcher(label).find()||versions.length>1&&label.matches("[0-9]*"))continue;
                try{
                    String url=Net.resolve(null,v.substring(sep+1).trim());
                    String path=new URI(url).getPath();
                    if(!path.matches("(?i).*\\.(m3u8|mp4|webm|m4v)")||BLOCK.matcher(path).find()||!seen.add(url))continue;
                    variants.put(new JSONObject().put("url",url).put("label",Film.join(name,label)).put("provider",name));
                }catch(Exception ignored){}
            }
        }
        if(variants.length()==0||!MovieQuery.safe(title))return null;
        String id=Film.norm(title)+":"+year;
        String poster="";
        try{poster=Net.resolve(endpoint,clean(item,2048,"vod_pic","vod_pic_thumb"));}catch(Exception ignored){}
        String duration=clean(item,24,"vod_duration").replaceFirst("(?i)\\s*(分钟|分|min).*$","");
        int seconds=duration.matches("[1-9]\\d{0,2}")?Integer.parseInt(duration)*60:0;
        if(seconds>0&&seconds<1200)return null;
        JSONObject data=new JSONObject().put("id","web:"+id).put("title",title).put("year",year)
            .put("region",clean(item,36,"vod_area")).put("durationSeconds",seconds)
            .put("originalTitle",clean(item,100,"vod_sub","vod_original_title","vod_alias"))
            .put("director",clean(item,80,"vod_director")).put("description",clean(item,800,"vod_content","vod_blurb"))
            .put("genres",new JSONArray().put(clean(item,42,"vod_class","type_name")))
            .put("poster",poster).put("sources",variants).put("credit",name+"  ·  社区片源，授权状态未逐片核实。请仅观看有权使用的内容。");
        return new Film(data);
    }

    private JSONObject fetch(String params)throws Exception{
        String s=Net.get(endpoint+"?ac="+params,3<<20,false).text();
        if(!s.startsWith("{"))throw new IOException("非 JSON 数据");
        JSONObject o=new JSONObject(s);
        if(!field(o,"code").matches("(1|200)?"))throw new IOException("接口拒绝请求");
        return o;
    }
    private JSONArray rows(String params)throws Exception{return fetch("detail&"+params).getJSONArray("list");}

    private Map<String,String> categories()throws Exception{
        Map<String,String> known=classes.get(endpoint);if(known!=null)return known;
        JSONArray types=fetch("list&pg=1").getJSONArray("class");
        Map<String,String> valid=new HashMap<>();
        for(int i=0;i<Math.min(types.length(),240);i++){
            JSONObject t=types.optJSONObject(i);
            String k=field(t,"type_name").replace("记录片","纪录片").replace("动漫电影","动画片");
            String id=field(t,"type_id");
            if(id.matches("[1-9][0-9]{0,6}")&&k.matches("(科幻|动作|喜剧|爱情|剧情|恐怖|战争|纪录|动画|悬疑|犯罪|惊悚|家庭|历史|灾难)片"))
                valid.put(k.substring(0,k.length()-1),id);
        }
        if(!valid.isEmpty())classes.put(endpoint,valid);
        return valid;
    }
    static final class Listing {
        final List<Film> films=new ArrayList<>();
        final int pages;
        Listing(int pages){this.pages=pages;}
    }
    Listing browse(String genre,int page)throws Exception{
        String id=categories().get(genre);
        if(id==null||page<=0||page>20000||Thread.currentThread().isInterrupted())return new Listing(0);
        JSONObject doc=fetch("detail&t="+id+"&pg="+page);
        JSONArray rows=doc.getJSONArray("list");
        int count=doc.optInt("pagecount",page);
        if(page>count||doc.optInt("page",page)!=page)return new Listing(count);
        Listing list=new Listing(count);
        for(int i=0;i<Math.min(rows.length(),40);i++){
            JSONObject raw=rows.optJSONObject(i);
            if(!id.equals(field(raw,"type_id")))continue;
            if(field(raw,"vod_remarks").matches("(?i).*(枪版|抢先|待映|预售|TC版|TS版|CAM版).*"))continue;
            Film f=parse(raw);
            if(f==null||f.year<=0)continue;
            list.films.add(new Film(f.data.put("pending",true)));
        }
        return list;
    }
    private List<Film> lookup() throws Exception {
        if(!MovieQuery.safe(query)||Thread.currentThread().isInterrupted())return Collections.emptyList();
        JSONArray rows=rows("pg=1&wd="+URLEncoder.encode(query,"UTF-8"));
        List<Film> films=new ArrayList<>();
        Set<String> missing=new LinkedHashSet<>();
        for(int i=0;i<Math.min(24,rows.length());i++){
            JSONObject row=rows.optJSONObject(i);
            if(!eligible(row))continue;
            if(field(row,"vod_play_url").isEmpty()){missing.add(field(row,"vod_id"));continue;}
            Film f=parse(row);if(f!=null&&terms.matches(f))films.add(f);
        }
        if(!missing.isEmpty()){
            JSONArray extra=rows("ids="+String.join(",",missing));
            for(int i=0;i<Math.min(24,extra.length());i++){
                JSONObject row=extra.optJSONObject(i);
                if(!missing.contains(field(row,"vod_id")))continue;
                Film f=parse(row);if(f!=null&&terms.matches(f))films.add(f);
            }
        }
        films.sort(Comparator.comparingInt((Film f)->f.exact(norm)?0:1).thenComparingInt(f->-f.year));
        return films;
    }
    void search(Consumer<Film> found) throws Exception {
        long end=System.nanoTime()+19_000_000_000L;
        List<Film> all=lookup();
        for(Film film:all.subList(0,Math.min(7,all.size()))){
            probe(film,found,end);
        }
    }
    void resolve(Film preview,Consumer<Film> found)throws Exception{
        if(!MovieQuery.validYear(preview.year)||!MovieQuery.safe(preview.title)||!MovieQuery.safe(query)
                ||!preview.titleKey.equals(norm)||preview.year!=terms.year)return;
        long end=System.nanoTime()+18_000_000_000L;
        JSONArray direct=new JSONArray();
        for(Source s:preview.sources)if(name.equals(s.data.optString("provider"))&&!s.data.optBoolean("community"))direct.put(s.data);
        Consumer<Film> matched=f->{
            if(f.key().equals(preview.key())&&(preview.seconds<=0||Source.sameCut(preview.seconds,f.sources.get(0).duration(0))))
                found.accept(f);
        };
        if(direct.length()!=0){
            JSONObject row=new JSONObject(preview.data.toString()).put("sources",direct)
                .put("credit",name+"  ·  社区片源，授权状态未逐片核实。请仅观看有权使用的内容。");
            probe(new Film(row),matched,end);return;
        }
        for(Film film:lookup())if(film.key().equals(preview.key())){
            probe(film,matched,end);break;
        }
    }
    private void emit(Film film,Source original,int width,int height,int seconds,String codec,String variant,int bitrate,
                      long start,Consumer<Film> found){
        if(seconds>0&&(seconds<1200||film.seconds>0&&!Source.sameCut(film.seconds,seconds)))return;
        try{
            JSONObject row=new JSONObject(film.data.toString());
            JSONObject source=new JSONObject(original.data.toString())
                .put("width",width).put("height",height).put("codec",codec).put("variant",variant).put("bitrate",bitrate)
                .put("latency",(System.nanoTime()-start)/1_000_000L)
                .put("community",true).put("verifiedAt",System.currentTimeMillis());
            if(seconds>0){row.put("durationSeconds",seconds);source.put("durationSeconds",seconds);}
            else source.remove("durationSeconds");
            found.accept(new Film(row.put("pending",false).put("sources",new JSONArray().put(source))));
        }catch(JSONException ignored){}
    }
    private void probe(Film film,Consumer<Film> found,long end){
        for(Source s:film.sources.subList(0,Math.min(8,film.sources.size()))){
            long start=System.nanoTime();
            if(start>=end||Thread.currentThread().isInterrupted())return;
            try{
                if(s.hls()){
                    Stream.scan(s.url,quality,"",end,Net::get,stream->{
                        emit(film,s,stream.w,stream.h,stream.seconds,stream.codec,stream.variant,stream.bitrate,start,found);
                        return true;
                    });
                }else{
                    Net.Reply header=Net.get(s.url,VideoHeader.LIMIT,true);
                    if(header.data.length<4096)continue;
                    VideoHeader v=VideoHeader.inspect(header.data);
                    if(v.width==0&&v.index>=VideoHeader.LIMIT&&v.index<header.length&&System.nanoTime()<end){
                        try{v.complete(Net.videoIndex(s.url,v.index));}catch(IOException ignored){}
                    }
                    if(Thread.currentThread().isInterrupted())return;
                    int rate=v.seconds>0&&header.length>0&&header.length<=(512L<<30)?
                        (int)Math.min(Integer.MAX_VALUE,header.length*8/v.seconds):0;
                    emit(film,s,v.width,v.height,v.seconds,v.codec,"",rate,start,found);
                }
            }catch(IOException|IllegalArgumentException ignored){}
        }
    }
}
