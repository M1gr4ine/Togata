package app.togata;

import org.json.*;
import java.text.Normalizer;
import java.util.*;
import java.util.regex.*;

final class MovieQuery {
    private static final Pattern ESCAPE=Pattern.compile("%[0-9a-fA-F]{2}");
    private static final Pattern YEAR=Pattern.compile("^(.+?)(?:\\s+([12]\\d{3})|[（(\\[【]\\s*([12]\\d{3})\\s*[）)\\]】])$");
    private static final Pattern PRIVATE=Pattern.compile(
        "[/\\\\@\\p{Cc}]|(?<![\\p{L}\\p{N}_])[A-Za-z]:|(?:^|\\s)(?:https?|ftp|file|magnet|mailto|data|javascript):|"+
        "(?:^|\\s)[A-Za-z][A-Za-z0-9+.-]{1,20}:(?!\\s|\\p{IsHan})|"+
        "(?:^|\\s)(?:localhost\\b|\\d{1,3}(?:\\.\\d{1,3}){3}\\b)|"+
        "[\\p{L}\\d-]+\\.(?:[a-z]{2,24}|公司|中国|网络)(?:$|[^a-z])",Pattern.CASE_INSENSITIVE);
    static boolean safe(String input){
        if(input==null||input.length()>180||Film.norm(input).isEmpty())return false;
        String s=Normalizer.normalize(input,Normalizer.Form.NFKC);
        for(int i=0;i<3;i++){
            if(PRIVATE.matcher(s).find())return false;
            if(s.indexOf('%')<0||!ESCAPE.matcher(s).find())return true;
            try{s=java.net.URLDecoder.decode(s,"UTF-8");}catch(Exception e){return false;}
        }
        return false;
    }
    static boolean validYear(int y){return y>=1880&&y<=Calendar.getInstance().get(Calendar.YEAR)+1;}
    final String title,norm;final int year;
    MovieQuery(String raw){
        raw=raw.trim();
        Matcher m=YEAR.matcher(raw);
        int y=m.matches()?Integer.parseInt(m.group(2)!=null?m.group(2):m.group(3)):0;
        year=y>=1880&&y<=2100&&!Film.norm(m.group(1)).isEmpty()?y:0;
        title=year>0?m.group(1).trim():raw;norm=Film.norm(title);
    }
    boolean matches(Film f){return (year==0||year==f.year)&&f.matches(norm);}
    int rank(Film f){return f.titleKey.equals(norm)?0:f.altKey.equals(norm)?1:f.titleKey.contains(norm)?2:3;}
    String lookup(String original,List<Film> local,List<Film> featured){
        Film candidate=null;
        for(List<Film> pool:Arrays.asList(local,featured))for(Film f:pool){
            if(year!=0&&year!=f.year)continue;
            if(f.titleKey.equals(norm))return original;
            if(!f.altKey.equals(norm))continue;
            if(candidate!=null&&!candidate.key().equals(f.key()))return original;
            candidate=f;
        }
        return candidate==null?original:candidate.title+(year==0?"":" "+year);
    }
}

final class Film {
    private static final Pattern SKIP=Pattern.compile("[^\\p{L}\\p{N}]");
    final String titleKey,altKey,lookup;
    final String id, title, alt, director, about, genres, region, poster, backdrop, credit;
    final int year, seconds;
    final List<Source> sources = new ArrayList<>();
    final List<Source> subtitles = new ArrayList<>();
    final JSONObject data;
    final boolean modern;
    Film(JSONObject o){this(o,false);}
    Film(JSONObject o,boolean fromModernCatalog) {
        modern=fromModernCatalog;
        data=o;
        id=o.optString("id"); title=o.optString("title"); alt=o.optString("originalTitle");
        director=o.optString("director"); year=o.optInt("year"); seconds=o.optInt("durationSeconds");
        about=o.optString("description"); credit=o.optString("credit");
        region=o.optString("region");
        poster=o.optString("poster"); backdrop=o.optString("backdrop",poster);
        JSONArray a=o.optJSONArray("genres");
        String g="";
        if(a!=null) for(int i=0;i<Math.min(a.length(),3);i++) g=join(g,a.optString(i));
        genres=g;
        titleKey=norm(title);altKey=norm(alt);
        lookup=titleKey+altKey+norm(join(director,genres,o.optString("region"),""+year));
        read(o.optJSONArray("sources"),sources);
        read(o.optJSONArray("subtitles"),subtitles);
    }
    private static void read(JSONArray list, List<Source> dst) {
        if(list==null)return;
        for(int i=0;i<list.length();i++){
            JSONObject o=list.optJSONObject(i);
            if(o!=null)dst.add(new Source(o));
        }
    }
    enum Recent {
        MOVIES("近年高清长片"), DOCS("近年纪录片"), STAGE("舞台实录");
        final String title;
        Recent(String title){this.title=title;}
    }
    Recent recent(){
        if(!id.startsWith("recent:"))return null;
        return genres.contains("舞台")?Recent.STAGE:genres.contains("纪录")?Recent.DOCS:Recent.MOVIES;
    }
    boolean station(){return recent()!=null||id.startsWith("modern:svs-")||id.startsWith("doc:")||id.startsWith("world:");}
    boolean classic(){return station()||id.startsWith("archive:")||id.startsWith("commons:")||id.startsWith("modern:");}
    boolean longEnough(){return seconds<=0||seconds>=900;}
    boolean online(){return id.startsWith("web:")||pending();}
    boolean hasSound(){
        return sources.stream().anyMatch(s->!s.community()&&!s.data.optString("audioCodec").trim().isEmpty());
    }
    String edition(int grade){
        if(recent()==null)return "";
        for(Source s:sources)if(!s.community()&&s.score()==grade){
            if(s.label.contains("重制版"))return "重制版";
            if(s.label.contains("原版"))return "原版";
        }
        return "";
    }
    String soundHint(){return id.startsWith("commons:")&&!hasSound()?"未标音轨":"";}
    boolean pending(){return data.optBoolean("pending");}
    boolean community(){return online()||sources.stream().anyMatch(Source::community);}
    Film bookmark(){
        try{
            JSONObject o=new JSONObject(data.toString());
            o.remove("subtitles");
            return new Film(o.put("pending",community()).put("sources",new JSONArray()));
        }catch(JSONException ex){throw new IllegalArgumentException(ex);}
    }
    Film preview(){
        try{return new Film(new JSONObject(data.toString()).put("pending",true).put("sources",new JSONArray()));}
        catch(JSONException ex){throw new IllegalArgumentException(ex);}
    }
    Film displayAs(Film seed){
        try{
            JSONObject copy=new JSONObject(data.toString());
            for(String k:new String[]{"poster","backdrop","director","description","originalTitle","region","genres"})
                if(seed.data.has(k)&&!seed.data.optString(k).isEmpty()&&!seed.data.optString(k).equals("[]")){
                    copy.put(k,seed.data.get(k));
                    if(k.equals("poster"))copy.put("posterProvider",seed.data.optString("posterProvider"));
                }
            return new Film(copy);
        }catch(JSONException ex){return this;}
    }
    String key(){return year>0 ? titleKey+":"+year : id;}
    String meta(){return join(year>0?""+year:"",seconds>0?Math.max(1,Math.round(seconds/60f))+" 分钟":"",region,genres);}
    static String join(String... items){
        StringJoiner j=new StringJoiner("  ·  ");
        for(String v:items)if(v!=null&&!v.trim().isEmpty())j.add(v);
        return j.toString();
    }
    static String norm(String s){
        return SKIP.matcher(Normalizer.normalize(s,Normalizer.Form.NFKC).toLowerCase(Locale.ROOT)).replaceAll("");
    }
    boolean matches(String q){return lookup.contains(q)||(titleKey+year).contains(q);}
    boolean exact(String q){return titleKey.equals(q)||altKey.equals(q);}
    String badge() {
        if(pending())return "";
        if(sources.stream().anyMatch(Source::offline))return "离线";
        return sources.stream().max(Comparator.comparingInt(Source::score)).map(Source::quality).orElse("");
    }
    Film merge(Film other){
        if(!key().equals(other.key()))return this;
        Film base=online()&&!other.online()||pending()&&!other.pending()?other:this;
        Film add=base==this?other:this;
        if(base.pending()!=add.pending()){
            if(!base.online())return base;
            if(add.seconds>0&&!Source.sameCut(add.seconds,base.sources.get(0).duration(0)))return add;
            return base.displayAs(add);
        }
        try{
            JSONObject merged=new JSONObject(base.data.toString());
            JSONArray list=merged.getJSONArray("sources");
            for(Source s:add.sources){
                if(!base.online()&&s.community()&&!Source.sameCut(base.seconds,s.duration(0)))continue;
                if(base.sources.stream().noneMatch(t->t.key().equals(s.key())||t.conflicts(s)))list.put(s.data);
            }
            for(String p:new String[]{"poster","description","director","originalTitle","region","genres"})
                if(merged.optString(p).isEmpty()||p.equals("genres")&&merged.optString(p).equals("[]")){
                    if(add.data.has(p))merged.put(p,add.data.get(p));
                    if(p.equals("poster"))merged.put("posterProvider",add.data.optString("posterProvider"));
                }
            return new Film(merged);
        }catch(JSONException ex){return base;}
    }
}

/** Only the active bundled catalogue participates. Classify the video host, never the film's origin. */
final class ForeignCatalog {
    static final String ALL="全部站点",NASA="NASA",ARCHIVE="互联网档案馆",COMMONS="维基共享资源";
    // The producer publishes two progressive renditions of this documentary.
    // Keep playback URLs confined to the bundled source rows, never labels or preferences.
    private static final Pattern UMBILICAL=Pattern.compile(
        "https://player\\.vimeo\\.com/progressive_redirect/download/770644720/rendition/(2160|1440)p/"+
        "umbilical_cord_%282022%29_-_independent_documentary_film_-_english_subtitles%20%28\\1p%29\\.mp4"+
        "\\?loc=external&signature=[a-fA-F0-9]{64}");
    private static final Pattern DOMINION=Pattern.compile(
        "https://www\\.dropbox\\.com/scl/fi/arwfs8qf1z4gw3m1e51k2/DOMINION-20mbps-25fps-4K-original\\.mp4"+
        "\\?rlkey=[A-Za-z0-9]{25}&raw=1");
    static boolean dominion(String url){return DOMINION.matcher(url).matches();}
    static boolean validRecent(Film film){
        if(film.recent()==null||film.year<2018||film.seconds<3600||film.online())return false;
        boolean high=false;
        for(Source s:film.sources){
            if(s.community()||s.score()<=0||s.bytes<=0||s.duration(0)<3600||
                !Source.sameCut(film.seconds,s.duration(0))||s.data.optString("audioCodec").trim().isEmpty()||
                !recentAddress(film.id,s.url))return false;
            if(s.score()>=1440)high=true;
        }
        return high;
    }
    private static boolean recentAddress(String id,String url){
        if(id.equals("recent:world-dominion"))return dominion(url);
        if(id.equals("recent:docs-umbilical-cord"))return UMBILICAL.matcher(url).matches();
        if(url.matches("(?i).*(?:/\\.{1,2}/|%2e|%2f|%5c|%25|\\\\).*"))return false;
        okhttp3.HttpUrl parsed=okhttp3.HttpUrl.parse(url);
        if(parsed==null||parsed.query()!=null||parsed.fragment()!=null||parsed.pathSegments().contains(""))return false;
        if(id.startsWith("recent:ia-"))return url.startsWith("https://archive.org/download/")&&
            parsed.pathSize()>=3&&parsed.pathSize()<=5;
        if(id.startsWith("recent:world-"))return url.startsWith("https://upload.wikimedia.org/wikipedia/commons/")&&
            parsed.pathSize()==5;
        return id.startsWith("recent:docs-")&&url.startsWith("https://images-assets.nasa.gov/video/")&&
            parsed.pathSize()==3;
    }
    static final class Entry {
        final Film film;final String site;final int grade;
        Entry(Film f,String name,int g){film=f;site=name;grade=g;}
        String label(){
            return Film.join(film.title,""+film.year)+"\n"+
                Film.join(site,Quality.gradeLabel(grade),film.edition(grade),film.subtitles.isEmpty()?"":"随片字幕");
        }
    }
    final List<Entry> entries=new ArrayList<>();
    static String host(String url){
        if(!url.startsWith("https://"))return "";
        okhttp3.HttpUrl parsed=okhttp3.HttpUrl.parse(url);
        if(parsed==null||parsed.port()!=443||!parsed.username().isEmpty()||!parsed.password().isEmpty())return "";
        String domain=parsed.host();
        if(domain.equals("www.dropbox.com")&&dominion(url))return "Dropbox";
        if(domain.equals("player.vimeo.com")&&UMBILICAL.matcher(url).matches())return "Vimeo";
        if(domain.equals("archive.org")||domain.endsWith(".archive.org"))return ARCHIVE;
        if(domain.equals("upload.wikimedia.org"))return COMMONS;
        if(domain.endsWith(".nasa.gov")||domain.equals("nasa.gov"))return NASA;
        if(domain.equals("www.eso.org"))return "欧洲南方天文台";
        if(domain.equals("www.valkaama.com"))return "Valkaama";
        return "";
    }
    ForeignCatalog(List<Film> catalog){
        for(Film f:catalog){
            if(f.online()||!f.longEnough())continue;
            for(Source s:f.sources){
                if(s.community()||s.score()<720||f.seconds>0&&!Source.aligned(f.seconds,s.duration(f.seconds)))continue;
                String name=host(s.url);
                if(!name.isEmpty())entries.add(new Entry(f,name,s.score()));
            }
        }
        entries.sort(Comparator.comparingInt((Entry e)->e.film.recent()!=null?e.film.recent().ordinal():e.film.station()?3:4)
            .thenComparing(e->e.film.subtitles.isEmpty()).thenComparingInt(e->-e.grade));
    }
    List<Entry> select(String site,boolean captions,Quality fixed){
        Map<String,Entry> distinct=new LinkedHashMap<>();
        for(Entry e:entries){
            if(!site.equals(ALL)&&!site.equals(e.site)||captions&&e.film.subtitles.isEmpty()||
                fixed!=Quality.AUTO&&fixed.grade!=e.grade)continue;
            distinct.putIfAbsent(e.film.key(),e);
        }
        return new ArrayList<>(distinct.values());
    }
    static List<Film> preview(List<Entry> entries){
        Set<String> represented=new HashSet<>();
        List<Film> films=new ArrayList<>();
        for(Entry entry:entries)if(entry.film.station()&&represented.add(entry.site))films.add(entry.film);
        for(Entry entry:entries){
            if(films.size()>=12)break;
            if(!films.contains(entry.film))films.add(entry.film);
        }
        return films;
    }
}

final class Source {
    final String url, label, codec;
    final int w,h,latency;
    final long bytes;
    final JSONObject data;
    Source(JSONObject d){
        data=d;url=d.optString("url");label=d.optString("label");codec=d.optString("codec");
        w=d.optInt("width");h=d.optInt("height");latency=d.optInt("latency",Integer.MAX_VALUE);
        bytes=d.optLong("bytes");
    }
    int score(){return Quality.grade(w,h);}
    String variant(){return data.optString("variant");}
    String provider(){return community()?data.optString("provider",label):label;}
    String key(){return url+"\n"+variant();}
    String size(){return w>0&&h>0?w+"×"+h:"";}
    Source measured(int width,int height,int seconds){
        try{
            JSONObject copy=new JSONObject(data.toString()).put("width",width).put("height",height);
            if(seconds>0)copy.put("durationSeconds",seconds);
            return new Source(copy);
        }catch(JSONException ex){throw new IllegalArgumentException(ex);}
    }
    boolean offline(){return url.startsWith("videos/");}
    boolean community(){return data.optBoolean("community")||data.has("provider");}
    boolean verified(long now){
        long at=data.optLong("verifiedAt");
        return data.optBoolean("community")&&at>0&&at<=now&&now-at<180000;
    }
    boolean hls(){return url.split("\\?",2)[0].toLowerCase(Locale.ROOT).endsWith(".m3u8");}
    int duration(int assumed){return data.optInt("durationSeconds",assumed);}
    boolean frequentResets(){
        int resets=data.optInt("discontinuities"),seconds=duration(0);
        return resets>=20&&seconds>0&&60L*resets>=seconds;
    }
    String timelineLabel(){
        return frequentResets()?"时间轴重置频繁（"+data.optInt("discontinuities")+" 次）":"";
    }
    String openingLabel(){
        int kbps=data.optInt("openingKbps");
        if(kbps<=0)return "";
        return kbps<1000?"首段 "+kbps+" kb/s":String.format(Locale.ROOT,"首段 %.2f Mb/s",kbps/1000d);
    }
    // Different renditions of the same presentation must have the same timeline,
    // even if two different releases of a feature would otherwise be close enough.
    boolean conflicts(Source other){
        return hls()&&url.equals(other.url)&&duration(0)>0&&other.duration(0)>0
            &&Math.abs(duration(0)-other.duration(0))>12;
    }
    // Catalogue durations may be rounded to whole minutes. A playback position,
    // however, only transfers between closely aligned timelines.
    static boolean aligned(int first,int second){
        return first>0&&second>0&&Math.abs(first-second)<=Math.max(2,Math.min(12,Math.min(first,second)/100));
    }
    static boolean sameCut(int first,int second){
        return first>0&&second>0&&Math.abs(first-second)<=Math.max(60,Math.min(first,second)/20);
    }
    String quality(){return score()==2160&&w<3840?size():quality(w,h);}
    static String quality(int w,int h){return Quality.label(w,h);}
}
