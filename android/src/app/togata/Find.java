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
    private final boolean indexedOnly;
    private final String query,norm;
    private final MovieQuery terms;
    interface Request {JSONObject read(String params)throws Exception;}
    private final Request request;
    private static final Map<String,Map<String,String>> classes=new ConcurrentHashMap<>();
    static void clearCatalogCache(){classes.clear();}
    // Bundled site IDs are scoped to the endpoint. They are hints, never media URLs.
    private static volatile Map<String,Map<String,List<IndexedFilm>>> siteIndex=Collections.emptyMap();
    static final class IndexedFilm{
        final String title,poster,region;final int year;final List<String> ids,genres;
        IndexedFilm(String t,int y,List<String> i,String p,String r,List<String> g){title=t;year=y;ids=i;poster=p;region=r;genres=g;}
    }
    static String indexedPoster(String endpoint,String raw){
        String host=endpoint.equals("https://suoniapi.com/api.php/provide/vod")?"snzypic.vip":
            endpoint.equals("https://caiji.shandianzy.vip/api.php/provide/vod")?"shandianpic.vip":
            endpoint.equals("https://cj.yayazy.net/api.php/provide/vod")?"pic.yayazy.info":"";
        if(host.isEmpty()||raw==null||!raw.matches("https://"+Pattern.quote(host)+
            "/upload/vod/[0-9]{8}-[0-9]+/[0-9a-f]{32}\\.jpg"))return "";
        return raw;
    }
    private static String indexedText(String raw,int limit){
        String s=raw==null?"":raw.trim();
        return s.length()<=limit&&s.matches("[\\p{L}\\p{N} .·/、-]*")?s:"";
    }
    static void installIndex(JSONArray entries){
        Map<String,Map<String,List<IndexedFilm>>> index=new HashMap<>();
        for(int i=0;i<Math.min(entries.length(),100);i++){
            JSONObject site=entries.optJSONObject(i);if(site==null)continue;
            String endpoint=site.optString("url");JSONArray films=site.optJSONArray("films");
            if(endpoint.isEmpty()||films==null)continue;
            Map<String,List<IndexedFilm>> titles=index.computeIfAbsent(endpoint,k->new LinkedHashMap<>());
            for(int n=0;n<films.length();n++){
                JSONObject film=films.optJSONObject(n);if(film==null)continue;
                String title=film.optString("title").trim();int year=film.optInt("year");
                JSONArray ids=film.optJSONArray("ids");
                if(!MovieQuery.safe(title)||!MovieQuery.validYear(year)||ids==null)continue;
                List<String> valid=new ArrayList<>();
                for(int j=0;j<Math.min(ids.length(),40);j++){
                    String id=ids.optString(j);
                    if(id.matches("[1-9][0-9]{0,17}")&&!valid.contains(id))valid.add(id);
                }
                List<String> genres=new ArrayList<>();
                JSONArray provided=film.optJSONArray("genres");
                if(provided!=null)for(int j=0;j<Math.min(5,provided.length());j++){
                    String g=indexedText(provided.optString(j),24);
                    if(!g.isEmpty()&&!genres.contains(g))genres.add(g);
                }
                if(!valid.isEmpty())titles.computeIfAbsent(Film.norm(title),k->new ArrayList<>())
                    .add(new IndexedFilm(title,year,valid,indexedPoster(endpoint,film.optString("poster")),
                        indexedText(film.optString("region"),48),genres));
            }
        }
        siteIndex=index;
    }
    static boolean indexedSite(String endpoint){return siteIndex.containsKey(endpoint);}
    static int indexedCount(String endpoint){
        Map<String,List<IndexedFilm>> titles=siteIndex.get(endpoint);
        if(titles==null)return 0;
        int total=0;for(List<IndexedFilm> rows:titles.values())total+=rows.size();return total;
    }
    static boolean indexedExact(String endpoint,String title,int year){
        Map<String,List<IndexedFilm>> titles=siteIndex.get(endpoint);
        if(titles==null)return false;
        for(IndexedFilm f:titles.getOrDefault(Film.norm(title),Collections.emptyList()))
            if(f.year==year)return true;
        return false;
    }
    static Map<String,IndexedFilm> indexedIds(String endpoint,String title,int year,Set<String> seen){
        Map<String,IndexedFilm> result=new LinkedHashMap<>();
        Map<String,List<IndexedFilm>> titles=siteIndex.get(endpoint);
        if(titles==null)return result;
        String key=Film.norm(title);
        if(key.isEmpty())return result;
        List<List<IndexedFilm>> groups=new ArrayList<>();
        groups.add(titles.getOrDefault(key,Collections.emptyList()));
        if(key.codePointCount(0,key.length())>=2)
            for(Map.Entry<String,List<IndexedFilm>> row:titles.entrySet())
                if(!row.getKey().equals(key)&&row.getKey().contains(key))groups.add(row.getValue());
        for(List<IndexedFilm> group:groups)for(IndexedFilm f:group){
            if(year>0&&f.year!=year)continue;
            for(String id:f.ids)if(!seen.contains(id)&&result.size()<12)result.putIfAbsent(id,f);
        }
        return result;
    }
    static boolean indexedMatch(Film film,IndexedFilm expected,MovieQuery terms){
        return film!=null&&expected!=null&&film.year==expected.year
            &&film.titleKey.equals(Film.norm(expected.title))&&terms.matches(film);
    }
    private static final class Suggestion{
        final String key;IndexedFilm film;String endpoint;final int rank;
        Suggestion(String k,IndexedFilm f,String e,int r){key=k;film=f;endpoint=e;rank=r;}
    }
    /** Build only the bounded visible matches, without contacting any source. */
    static List<Film> indexSuggestions(JSONArray rules,String query,int maximum)throws JSONException{
        if(maximum<=0||!MovieQuery.safe(query))return Collections.emptyList();
        MovieQuery q=new MovieQuery(query);
        if(q.norm.isEmpty())return Collections.emptyList();
        int limit=Math.min(maximum,30);
        List<Suggestion> best=new ArrayList<>();
        for(int i=0;i<rules.length();i++){
            JSONObject rule=rules.optJSONObject(i);if(rule==null)continue;
            String endpoint=rule.optString("url");
            Map<String,List<IndexedFilm>> titles=siteIndex.get(endpoint);if(titles==null)continue;
            for(Map.Entry<String,List<IndexedFilm>> row:titles.entrySet()){
                String key=row.getKey();
                int rank=key.equals(q.norm)?0:key.startsWith(q.norm)?1:key.contains(q.norm)?2:3;
                if(rank==3)continue;
                for(IndexedFilm film:row.getValue()){
                    if(q.year>0&&film.year!=q.year)continue;
                    String identity=key+":"+film.year;
                    Suggestion existing=null;
                    for(Suggestion s:best)if(s.key.equals(identity)){existing=s;break;}
                    if(existing!=null){
                        if(existing.film.poster.isEmpty()&&!film.poster.isEmpty()){
                            existing.film=film;existing.endpoint=endpoint;
                        }
                        continue;
                    }
                    if(best.size()==limit){
                        int worst=0;
                        for(int j=1;j<best.size();j++)if(best.get(j).rank>=best.get(worst).rank)worst=j;
                        if(best.get(worst).rank<=rank)continue;
                        best.remove(worst);
                    }
                    best.add(new Suggestion(identity,film,endpoint,rank));
                }
            }
        }
        best.sort(Comparator.comparingInt(s->s.rank));
        List<Film> result=new ArrayList<>();
        for(Suggestion s:best)result.add(indexedFilm(s.endpoint,s.film));
        return result;
    }
    private final Quality quality;
    Find(JSONObject rule,String query){this(rule,query,Quality.AUTO);}
    Find(JSONObject rule,String query,Quality wanted){this(rule,query,wanted,null);}
    Find(JSONObject rule,String query,Quality wanted,Request request){
        quality=wanted;
        this.request=request;
        name=rule.optString("name");endpoint=rule.optString("url");
        indexedOnly=!rule.optString("indexCategory").isEmpty()||indexedSite(endpoint);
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
            .put("poster",poster).put("posterProvider",endpoint).put("sources",variants).put("credit",name+"  ·  社区片源，授权状态未逐片核实。请仅观看有权使用的内容。");
        return new Film(data);
    }

    private JSONObject fetch(String params)throws Exception{
        if(request!=null)return request.read(params);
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
    private List<Film> indexedMovies()throws JSONException{
        List<Film> result=new ArrayList<>();
        Map<String,List<IndexedFilm>> titles=siteIndex.get(endpoint);
        if(titles==null)return result;
        for(List<IndexedFilm> group:titles.values())for(IndexedFilm f:group)result.add(indexedFilm(endpoint,f));
        return result;
    }
    private static Film indexedFilm(String endpoint,IndexedFilm f)throws JSONException{
        JSONObject row=new JSONObject().put("id","web:"+Film.norm(f.title)+":"+f.year)
            .put("title",f.title).put("year",f.year).put("pending",true)
            .put("poster",f.poster).put("posterProvider",endpoint).put("region",f.region)
            .put("genres",new JSONArray(f.genres)).put("sources",new JSONArray());
        return new Film(row);
    }
    static List<Film> indexedDirectory(JSONArray rules)throws JSONException{
        Map<String,Film> all=new LinkedHashMap<>();
        for(int i=0;i<rules.length();i++){
            JSONObject rule=rules.optJSONObject(i);if(rule==null)continue;
            for(Film film:new Find(rule,"").indexedMovies())all.merge(film.key(),film,Find::mergeDirectory);
        }
        return new ArrayList<>(all.values());
    }
    private static Film mergeDirectory(Film left,Film right){
        try{
            JSONObject data=new JSONObject(left.merge(right).data.toString());
            Set<String> regions=new LinkedHashSet<>(),genres=new LinkedHashSet<>();
            for(Film f:new Film[]{left,right}){
                for(String r:f.region.split("[,，/、 ]+"))if(!r.isEmpty())regions.add(r);
                JSONArray list=f.data.optJSONArray("genres");
                if(list!=null)for(int i=0;i<list.length();i++){
                    String g=indexedText(list.optString(i),24);if(!g.isEmpty())genres.add(g);
                }
            }
            data.put("region",String.join(" / ",regions));data.put("genres",new JSONArray(genres));
            return new Film(data);
        }catch(JSONException e){return left;}
    }
    Listing indexedPage(int page)throws JSONException{
        if(page<1)return new Listing(0);
        List<Film> all=indexedMovies();
        int pageCount=(all.size()+29)/30;
        Listing result=new Listing(pageCount);
        if(page>pageCount)return result;
        result.films.addAll(all.subList((page-1)*30,Math.min(page*30,all.size())));
        return result;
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
    List<Film> lookup() throws Exception {
        if(!MovieQuery.safe(query)||Thread.currentThread().isInterrupted())return Collections.emptyList();
        if(indexedOnly){
            Map<String,IndexedFilm> hints=indexedIds(endpoint,query,terms.year,Collections.emptySet());
            if(hints.isEmpty())return Collections.emptyList();
            JSONArray matches=rows("ids="+String.join(",",hints.keySet()));
            List<Film> found=new ArrayList<>();
            for(int i=0;i<Math.min(12,matches.length());i++){
                JSONObject row=matches.optJSONObject(i);
                IndexedFilm expected=hints.get(field(row,"vod_id"));
                if(expected==null)continue;
                Film f=parse(row);if(indexedMatch(f,expected,terms))found.add(f);
            }
            found.sort(Comparator.comparingInt((Film f)->f.exact(norm)?0:1).thenComparingInt(f->-f.year));
            return found;
        }
        JSONArray rows;
        Exception searchError=null;
        try{rows=rows("pg=1&wd="+URLEncoder.encode(query,"UTF-8"));}
        catch(Exception e){
            if(Thread.currentThread().isInterrupted())throw e;
            searchError=e;rows=new JSONArray();
        }
        List<Film> films=new ArrayList<>();
        Set<String> missing=new LinkedHashSet<>();
        Set<String> seen=new HashSet<>();
        for(int i=0;i<Math.min(24,rows.length());i++){
            JSONObject row=rows.optJSONObject(i);
            if(!eligible(row))continue;
            if(field(row,"vod_play_url").isEmpty()){missing.add(field(row,"vod_id"));continue;}
            Film f=parse(row);if(f!=null&&terms.matches(f)){films.add(f);seen.add(field(row,"vod_id"));}
        }
        if(!missing.isEmpty()){
            try{
                JSONArray extra=rows("ids="+String.join(",",missing));
                for(int i=0;i<Math.min(24,extra.length());i++){
                    JSONObject row=extra.optJSONObject(i);
                    if(!missing.contains(field(row,"vod_id")))continue;
                    Film f=parse(row);if(f!=null&&terms.matches(f)){films.add(f);seen.add(field(row,"vod_id"));}
                }
            }catch(Exception e){if(Thread.currentThread().isInterrupted())throw e;}
        }
        if(films.isEmpty()&&searchError!=null)throw searchError;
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
