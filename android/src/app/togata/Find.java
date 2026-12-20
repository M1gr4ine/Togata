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
    private static final Pattern EARLY_COPY=Pattern.compile(
        "抢先版|搶先版|枪版|槍版|枪先版|抢鲜版|TC版|CAM版|TS版|(?<![a-z])(?:HD)?(?:TC|CAM)(?![a-z])",Pattern.CASE_INSENSITIVE);
    private static final Pattern CLOCK=Pattern.compile("([01]?\\d|2[0-3]):([0-5]\\d):([0-5]\\d)");
    private final String name,endpoint;
    private final boolean indexedOnly;
    private final int minimumSeconds;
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
    private static final Pattern POSTER_PATH=Pattern.compile("/upload/vod/[0-9]{8}-[0-9]+/[0-9a-f]{32}\\.jpg");
    private static final Pattern INDEX_TEXT=Pattern.compile("[\\p{L}\\p{N} .·/、-]*");
    private static final Pattern INDEX_ID=Pattern.compile("[1-9][0-9]{0,17}");
    static String indexedPoster(String endpoint,String raw){
        String host=endpoint.equals("https://suoniapi.com/api.php/provide/vod")?"snzypic.vip":
            endpoint.equals("https://caiji.shandianzy.vip/api.php/provide/vod")?"shandianpic.vip":
            endpoint.equals("https://cj.yayazy.net/api.php/provide/vod")?"pic.yayazy.info":"";
        String origin="https://"+host;
        if(host.isEmpty()||raw==null||!raw.startsWith(origin)||
            !POSTER_PATH.matcher(raw).region(origin.length(),raw.length()).matches())return "";
        return raw;
    }
    private static String indexedText(String raw,int limit){
        String s=raw==null?"":raw.trim();
        return s.length()<=limit&&INDEX_TEXT.matcher(s).matches()?s:"";
    }
    static void installIndex(JSONArray entries){
        int maxYear=Calendar.getInstance().get(Calendar.YEAR)+1;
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
                if(year<1880||year>maxYear||ids==null||!MovieQuery.safe(title))continue;
                List<String> valid=new ArrayList<>();
                for(int j=0;j<Math.min(ids.length(),40);j++){
                    String id=ids.optString(j);
                    if(INDEX_ID.matcher(id).matches()&&!valid.contains(id))valid.add(id);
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
        return indexedIds(endpoint,title,year,seen,false);
    }
    private static Map<String,IndexedFilm> indexedIds(String endpoint,String title,int year,Set<String> seen,boolean exact){
        Map<String,IndexedFilm> result=new LinkedHashMap<>();
        Map<String,List<IndexedFilm>> titles=siteIndex.get(endpoint);
        if(titles==null)return result;
        String key=Film.norm(title);
        if(key.isEmpty())return result;
        List<List<IndexedFilm>> groups=new ArrayList<>();
        groups.add(titles.getOrDefault(key,Collections.emptyList()));
        if(!exact&&key.codePointCount(0,key.length())>=2)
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
        minimumSeconds=rule.optBoolean("featureOnly")?3600:1200;
        indexedOnly=!rule.optString("indexCategory").isEmpty()||indexedSite(endpoint);
        terms=new MovieQuery(query);this.query=terms.title;norm=terms.norm;
    }
    private static String field(JSONObject o,String k){return o==null||o.isNull(k)?"":o.optString(k).trim();}
    private static boolean excluded(String text){return BLOCK.matcher(text).find()||EARLY_COPY.matcher(text).find();}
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
            if(excluded(value))return false;
        }
        return !excluded(field(item.optJSONObject("type"),"type_name"));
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
    private static int durationSeconds(JSONObject item){
        String duration=clean(item,24,"vod_duration").replaceFirst("(?i)\\s*(分钟|分|min).*$","");
        Matcher clock=CLOCK.matcher(duration);
        return clock.matches()?Integer.parseInt(clock.group(1))*3600+Integer.parseInt(clock.group(2))*60+
            Integer.parseInt(clock.group(3)):duration.matches("[1-9]\\d{0,2}")?Integer.parseInt(duration)*60:0;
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
            if(i<names.length&&excluded(names[i]))continue;
            String[] versions=lines[i].split("#",17);
            if(versions.length>16)continue;
            for(String v:versions){
                int sep=v.startsWith("https://")?-1:v.indexOf('$');
                String label=sep>0?v.substring(0,sep).trim():"";
                if(label.length()>48||excluded(label)||versions.length>1&&label.matches("[0-9]*"))continue;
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
        int seconds=durationSeconds(item);
        if(seconds>0&&seconds<minimumSeconds)return null;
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
        return response(Net.get(endpoint+"?ac="+params,3<<20,false).text());
    }
    private static JSONObject response(String s)throws Exception{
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
    List<Film> lookup() throws Exception {return lookup(terms,false);}
    private List<Film> lookup(MovieQuery terms,boolean exact) throws Exception {
        String query=terms.title,norm=terms.norm;
        if(!MovieQuery.safe(query)||Thread.currentThread().isInterrupted())return Collections.emptyList();
        if(indexedOnly){
            Map<String,IndexedFilm> hints=indexedIds(endpoint,query,terms.year,Collections.emptySet(),exact);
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
            if(field(row,"vod_play_url").isEmpty()){
                int seconds=durationSeconds(row);
                if(seconds==0||seconds>=minimumSeconds)missing.add(field(row,"vod_id"));
                continue;
            }
            Film f=parse(row);if(f!=null&&terms.matches(f)){films.add(f);seen.add(field(row,"vod_id"));}
        }
        if(!missing.isEmpty()&&!Thread.currentThread().isInterrupted()){
            try{
                JSONArray extra=rows("ids="+String.join(",",missing));
                for(int i=0;i<Math.min(24,extra.length());i++){
                    JSONObject row=extra.optJSONObject(i);
                    if(!missing.contains(field(row,"vod_id")))continue;
                    Film f=parse(row);if(f!=null&&terms.matches(f)){films.add(f);seen.add(field(row,"vod_id"));}
                }
            }catch(Exception e){if(Thread.currentThread().isInterrupted()||exact&&films.isEmpty())throw e;}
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
    // A normal miss can use the bundled original title once. Never forward a provider's
    // free-form vod_sub or the text of a search to another site for this fallback.
    Film resolveCandidate(Film preview,long end)throws Exception{
        for(Film film:lookup(terms,true))if(film.key().equals(preview.key()))return film;
        if(Thread.currentThread().isInterrupted()||end-System.nanoTime()<10_000_000_000L||
            !preview.id.startsWith("feature:")||preview.alt.length()>120||preview.altKey.length()<2||
            preview.altKey.equals(norm)||!MovieQuery.safe(preview.alt)||
            !preview.alt.matches("[\\p{L}\\p{Nd} '’!?,·-]+"))return null;
        MovieQuery original=new MovieQuery(preview.alt.trim()+" "+preview.year);
        for(Film film:lookup(original,true)){
            if(film.year!=preview.year||!film.titleKey.equals(preview.altKey)||
                preview.seconds>0&&film.seconds>0&&!Source.sameCut(preview.seconds,film.seconds))continue;
            // Keep the selected card identity for merge, playback history and late results.
            return new Film(new JSONObject(film.data.toString()).put("title",preview.title)
                .put("originalTitle",preview.alt).put("id","web:"+preview.key()));
        }
        return null;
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
        Film candidate=resolveCandidate(preview,end);
        if(candidate!=null)probe(candidate,matched,end);
    }
    void emitHls(Film film,Source source,Stream stream,long start,Consumer<Film> found){
        emit(film,source,stream.w,stream.h,stream.seconds,stream.codec,stream,stream.bitrate,start,found);
    }
    private void emit(Film film,Source original,int width,int height,int seconds,String codec,Stream stream,int bitrate,
                      long start,Consumer<Film> found){
        if(film.seconds>0&&film.seconds<minimumSeconds ||
            seconds>0&&(seconds<minimumSeconds||film.seconds>0&&!Source.sameCut(film.seconds,seconds)))return;
        try{
            JSONObject row=new JSONObject(film.data.toString());
            JSONObject source=new JSONObject(original.data.toString())
                .put("width",width).put("height",height).put("codec",codec).put("variant",stream==null?"":stream.variant).put("bitrate",bitrate)
                .put("latency",(System.nanoTime()-start)/1_000_000L)
                .put("community",true).put("verifiedAt",System.currentTimeMillis());
            if(stream!=null){
                source.put("discontinuities",stream.discontinuities);
                if(stream.openingKbps>0)source.put("openingKbps",stream.openingKbps);
            }
            if(seconds>0){row.put("durationSeconds",seconds);source.put("durationSeconds",seconds);}
            else source.remove("durationSeconds");
            found.accept(new Film(row.put("pending",false).put("sources",new JSONArray().put(source))));
        }catch(JSONException ignored){}
    }
    private void probe(Film film,Consumer<Film> found,long end){
        probe(film,found,end,Net::get,false);
    }
    private void probe(Film film,Consumer<Film> found,long end,Stream.Loader loader,boolean sampling){
        for(Source s:film.sources.subList(0,Math.min(sampling?1:8,film.sources.size()))){
            long start=System.nanoTime();
            if(start>=end||Thread.currentThread().isInterrupted())return;
            try{
                if(s.hls()){
                    Stream.scan(s.url,quality,"",end,loader,!sampling,stream->{
                        emitHls(film,s,stream,start,found);
                        return true;
                    });
                }else{
                    Net.Reply header=loader.get(s.url,VideoHeader.LIMIT,true);
                    if(header.data.length<4096)continue;
                    VideoHeader v=VideoHeader.inspect(header.data);
                    if(!sampling&&v.width==0&&v.index>=VideoHeader.LIMIT&&v.index<header.length&&System.nanoTime()<end){
                        try{v.complete(Net.videoIndex(s.url,v.index));}catch(IOException ignored){}
                    }
                    if(Thread.currentThread().isInterrupted())return;
                    int rate=v.seconds>0&&header.length>0&&header.length<=(512L<<30)?
                        (int)Math.min(Integer.MAX_VALUE,header.length*8/v.seconds):0;
                    emit(film,s,v.width,v.height,v.seconds,v.codec,null,rate,start,found);
                }
            }catch(IOException|IllegalArgumentException ignored){}
        }
    }

    /** Fixed category or bundled IDs only. Never receives a title, search input or watch history. */
    private List<Film> candidates()throws Exception{
        if(!indexedOnly){
            Map<String,String> types=categories();
            for(String genre:new String[]{"剧情","科幻","动作","喜剧","纪录"})
                if(types.containsKey(genre))return browse(genre,1).films;
            return Collections.emptyList();
        }
        Map<String,IndexedFilm> hints=new LinkedHashMap<>();
        for(List<IndexedFilm> group:siteIndex.getOrDefault(endpoint,Collections.emptyMap()).values()){
            IndexedFilm f=group.get(0);
            hints.putIfAbsent(f.ids.get(0),f);
            if(hints.size()==2)break;
        }
        if(hints.isEmpty())return Collections.emptyList();
        JSONArray results=rows("ids="+String.join(",",hints.keySet()));
        List<Film> films=new ArrayList<>();
        for(int i=0;i<Math.min(8,results.length());i++){
            JSONObject row=results.optJSONObject(i);
            IndexedFilm hint=hints.get(field(row,"vod_id"));
            if(hint==null)continue;
            Film film=parse(row);
            if(indexedMatch(film,hint,new MovieQuery(hint.title)))films.add(film);
        }
        return films;
    }
    static final class Samples implements Stream.Loader {
        private final Stream.Loader delegate;
        private final java.util.function.BooleanSupplier permitted;
        private final long end=System.nanoTime()+60_000_000_000L;
        private int calls=48,bytes=12<<20,films=12;
        Samples(Stream.Loader loader,java.util.function.BooleanSupplier permitted){
            this.delegate=loader;this.permitted=permitted;
        }
        private boolean active(){
            return calls>0&&bytes>0&&System.nanoTime()<end&&!Thread.currentThread().isInterrupted()&&permitted.getAsBoolean();
        }
        public Net.Reply get(String url,int cap,boolean prefix)throws IOException{
            if(!active())throw new InterruptedIOException();
            int limit=Math.min(bytes,Math.min(512<<10,cap));
            calls--;bytes-=limit;
            Net.Reply result=delegate.get(url,limit,prefix);
            bytes+=limit-result.data.length;
            return result;
        }
        void scan(JSONArray selected,Consumer<Film> accept){
            Set<String> seen=new HashSet<>();
            List<Runnable> seconds=new ArrayList<>();
            for(int i=0;i<selected.length()&&films>0&&active();i++){
                JSONObject rule=selected.optJSONObject(i);
                if(rule==null)continue;
                String endpoint=rule.optString("url");
                try{
                    Find site=new Find(rule,"",Quality.AUTO,params->response(get(endpoint+"?ac="+params,512<<10,false).text()));
                    int count=0;
                    for(Film f:site.candidates()){
                        if(count>=2||films<=0||!active())break;
                        if(f.sources.isEmpty()||!MovieQuery.safe(f.title)||!MovieQuery.validYear(f.year)||!seen.add(f.sources.get(0).url))continue;
                        Runnable check=()->{films--;site.probe(f,accept,end,this,true);};
                        if(count++==0)check.run();else seconds.add(check);
                    }
                }catch(Exception ignored){}
            }
            for(Runnable check:seconds){
                if(films<=0||!active())break;
                check.run();
            }
        }
    }
}
