package app.togata;

import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.view.*;
import android.widget.*;
import java.util.*;
import java.util.concurrent.*;
import org.json.*;
import static app.togata.Style.*;

/** Browsing uses metadata, with bounded source sampling after explicit selection. */
final class Discovery {
    final MainActivity a;
    final List<Film> featured=new ArrayList<>();
    final Map<Quality,List<Film>> byQuality;
    final Measurements measurements=new Measurements();
    private JSONArray snapshots=new JSONArray();
    private Map<Quality,TextView> counts;
    private Future<?> sampler;
    private volatile Net.Transfer transfer;
    private final Runnable timeout=this::cancelSamples;
    private Quality requested;
    final String[] genres={"科幻","动作","喜剧","剧情","悬疑","爱情","动画","犯罪","恐怖","战争","纪录","惊悚","家庭","历史","灾难"};
    final Map<String,Page> pages=new LinkedHashMap<>();
    final ExecutorService lists=Executors.newFixedThreadPool(4);
    final List<Future<?>> resolving=new ArrayList<>();
    final List<Future<?>> browsing=new ArrayList<>();
    volatile int section;
    String genre=genres[0],region="",decade="",tag="";
    int number=1;
    volatile int resolveId;
    FrameLayout curtain;
    TextView loading;
    Film best;
    LinearLayout grid;
    int completed,remaining;
    boolean homeRequest,comparing;
    boolean loadingTitles=true;
    final Page curated=new Page();
    Page locked;
    Comments.Shelves shelves;
    JSONArray feedData=new JSONArray();
    static class Page {
        Map<String,Film> map=new LinkedHashMap<>();
        int total,done,failed,max,limit=30;
        boolean settled(){return total==done;}
    }
    Discovery(MainActivity a){
        this.a=a;byQuality=Quality.shelves(a.catalog);
        lists.submit(()->{
            LinkedHashMap<String,Film> selected=new LinkedHashMap<>();
            try{
                JSONArray array=new JSONArray(a.asset("discover.json"));
                for(int i=0;i<array.length();i++){
                    JSONObject o=array.optJSONObject(i);
                    if(o==null||o.optString("title").trim().isEmpty()||o.optInt("year")<1880)continue;
                    Film f=new Film(o.put("pending",true).put("sources",new JSONArray()));
                    if(f.longEnough())selected.putIfAbsent(f.key(),f);
                }
            }catch(JSONException ignored){}
            JSONArray feeds;
            try{feeds=new JSONArray(a.asset("comments.json"));}catch(JSONException invalid){feeds=new JSONArray();}
            JSONArray loadedFeeds=feeds;
            JSONArray records=a.optionalArray("stations/quality.json");
            JSONArray verified=a.optionalArray("stations/bt-verified.json");
            List<BtCatalog.Entry> btListings=verified.length()==0?Collections.emptyList():
                BtCatalog.expanded(a.optionalArray("stations/bt-features.json"),
                    BtCatalog.read(a.optionalArray("stations/bt-russia.json"),a.optionalArray("stations/bt-international.json"),
                        a.optionalArray("stations/bt-qhd.json"),a.optionalArray("stations/bt-upgrades.json")));
            BtVerified btData=new BtVerified(verified,System.currentTimeMillis(),btListings);
            a.ui.post(()->{
                if(a.isDestroyed())return;
                a.btVerified=btData;
                List<Film> known=new ArrayList<>(a.catalog);known.addAll(selected.values());
                a.catalog.addAll(a.btVerified.addCards(known));
                feedData=loadedFeeds;loadingTitles=false;curated.map=selected;featured.addAll(selected.values());
                snapshots=records;measurements.load(records,a.selectedBuiltins,curated.map);updateGrades();
                rebuildShelves();
                if(a.tab==0&&a.page==null&&curtain==null&&a.body.getScrollY()==0&&enabled())a.show(0);
            });
        });
    }
    boolean enabled(){return a.library.prefs.getBoolean("sourcesChosen",false)&&a.providers.length()>0;}
    boolean browse(Film f){
        return f.longEnough()&&(a.library.visible(f)||measurements.size(f,a.library.quality())!=null||
            a.library.fixedQuality()&&!a.btVerified.forFilm(f,a.library.quality()).isEmpty());
    }
    void resetMeasurements(){
        cancelSamples();
        measurements.clear();measurements.load(snapshots,a.selectedBuiltins,curated.map);
        locked=null;updateGrades();
    }
    void measured(Film f){
        if(measurements.record(f,System.currentTimeMillis()))updateGrades();
    }
    private void updateGrades(){
        List<Film> candidates=new ArrayList<>(a.catalog);candidates.addAll(featured);
        byQuality.clear();byQuality.putAll(a.btVerified.shelves(measurements.shelves(a.catalog),candidates));
        if(counts!=null)for(Quality q:Quality.FILTERS)counts.get(q).setText(byQuality.get(q).size()+" 部");
        if(a.tab==4&&locked!=null&&a.library.fixedQuality()&&grid!=null){
            fillLocked();
            if(a.page==null&&curtain==null)draw(locked);
        }
    }
    private void fillLocked(){
        locked.map.clear();
        for(Film f:byQuality.get(a.library.quality()))locked.map.putIfAbsent(f.id,f);
    }
    void cancelSamples(){
        a.ui.removeCallbacks(timeout);
        Net.Transfer current=transfer;transfer=null;
        if(current!=null)current.cancel();
        if(sampler!=null)sampler.cancel(true);
        sampler=null;
    }
    void sampleSelected(){
        cancelSamples();
        if(!a.foreground||a.page!=null||!enabled()||!a.library.prefs.getBoolean("warm",true))return;
        android.net.ConnectivityManager cm=a.getSystemService(android.net.ConnectivityManager.class);
        if(cm==null||cm.getActiveNetwork()==null||cm.isActiveNetworkMetered())return;
        JSONArray selected=a.providers;
        Net.Transfer run=new Net.Transfer();transfer=run;
        Find.Samples job=new Find.Samples(run::get,()->transfer==run&&cm.getActiveNetwork()!=null&&!cm.isActiveNetworkMetered());
        a.ui.postDelayed(timeout,60000);
        sampler=lists.submit(()->{
            try{
                job.scan(selected,f->a.ui.post(()->{
                    if(transfer==run&&a.foreground&&a.page==null&&enabled()&&!a.isDestroyed())measured(f);
                }));
            }finally{
                a.ui.post(()->{if(transfer==run){a.ui.removeCallbacks(timeout);transfer=null;sampler=null;}});
            }
        });
    }
    private boolean indexedRule(JSONObject rule){
        return rule!=null&&(!rule.optString("indexCategory").isEmpty()||Find.indexedSite(rule.optString("url")));
    }
    boolean hasIndexed(){
        for(int i=0;i<a.providers.length();i++)if(indexedRule(a.providers.optJSONObject(i)))return true;
        return false;
    }
    boolean onlyIndexed(){
        if(a.providers.length()==0)return false;
        for(int i=0;i<a.providers.length();i++)if(!indexedRule(a.providers.optJSONObject(i)))return false;
        return true;
    }
    boolean supported(Film film){
        if(!film.longEnough())return false;
        if(!onlyIndexed())return true;
        for(int i=0;i<a.providers.length();i++){
            JSONObject r=a.providers.optJSONObject(i);
            if(r!=null&&Find.indexedExact(r.optString("url"),film.title,film.year))return true;
        }
        return false;
    }
    void rebuildShelves(){
        List<Film> usable=new ArrayList<>();
        for(Film f:curated.map.values())if(supported(f))usable.add(f);
        List<Film> local=new ArrayList<>();
        for(Film f:a.catalog)if(f.longEnough())local.add(f);
        shelves=new Comments.Shelves(local,usable,feedData);
    }
    String queryTitle(MovieQuery terms,String original){
        return enabled()?terms.lookup(original,a.catalog,featured):original;
    }
    String key(){return genre.equals("片源目录")?genre:genre+"/"+number;}
    void homeFeed(){
        if(loadingTitles||!enabled()||!featured.isEmpty()||homeRequest)return;
        homeRequest=true;
        final int generation=section;
        lists.submit(()->{
            for(int i=0;i<Math.min(3,a.providers.length())&&enabled()&&generation==section;i++){
                try{
                    Find.Listing incoming=new Find(a.providers.optJSONObject(i),"").browse("科幻",1);
                    if(incoming.films.isEmpty())continue;
                    a.ui.post(()->{
                        if(a.isDestroyed()||!enabled()||generation!=section)return;
                        featured.addAll(incoming.films);
                        for(Film f:featured)curated.map.put(f.key(),f);
                        if(a.tab==0&&a.page==null&&curtain==null&&a.body.getScrollY()==0)a.show(0);
                    });
                    return;
                }catch(Exception ignored){}
            }
            a.ui.post(()->{if(generation==section)homeRequest=false;});
        });
    }
    void view(){
        a.recentGroups().forEach((group,films)->{
            TextView row=a.add(a.items,a.iconText("next",group.title+" · "+films.size()+" 部",a.PAPER,16,true,
                ()->a.filmOptions(group.title,films)),F,48);
            row.setGravity(LEFT|VC);a.pad(row,a.margin(),0,a.margin(),0);
        });
        if(a.library.fixedQuality()){
            locked=new Page();
            fillLocked();
            grid=a.add(a.items,a.col(),F,W);draw(locked);return;
        }
        locked=null;
        if(!enabled()){
            LinearLayout local=a.add(a.items,a.pad(a.col(),a.margin(),6,a.margin(),14),F,W);
            TextView quality=a.add(local,a.iconText("next","按画质找片",a.PAPER,16,true,this::qualityMenu),F,54);
            quality.setGravity(LEFT|VC);a.rule(local,0);
            for(Shelf shelf:Shelf.values()){
                TextView entry=a.add(local,a.iconText("next",shelf.title,a.PAPER,16,true,()->shelf(shelf)),F,54);
                entry.setGravity(LEFT|VC);a.rule(local,0);
            }
            a.add(a.items,a.pad(a.text("已关闭社区搜索。开启后可浏览在线长片。",16,a.PAPER,false),18,12,18,20),F,W);
            LinearLayout row=a.add(a.items,a.pad(a.row(),18,0,18,0),F,W);
            a.add(row,a.button("","选择在线片源",a.design.light()?WHITE:BLACK,a.RED,a::chooseSources),W,48);
            return;
        }

        if(onlyIndexed()&&!genre.equals("精选")&&!genre.equals("片源目录")){genre="片源目录";number=1;}
        if(!hasIndexed()&&genre.equals("片源目录")){genre=genres[0];number=1;}
        grid=a.add(a.items,a.col(),F,W);
        if(genre.equals("精选")){
            draw(curated);return;
        }
        Page page=pages.get(key());
        if(page==null)load();else draw(page);
    }
    private void load(){
        int generation=++section;
        String target=genre;int pageNumber=number;String slot=key();
        Page page=new Page();page.total=a.providers.length();
        if(pages.size()>=8)pages.remove(pages.keySet().iterator().next());
        pages.put(slot,page);draw(page);
        if(target.equals("片源目录")){
            page.total=1;
            JSONArray selected=a.providers;
            Map<String,Film> art=new HashMap<>(curated.map);
            browsing.add(lists.submit(()->{
                Map<String,Film> directory=new LinkedHashMap<>();
                try{
                    for(Film film:Find.indexedDirectory(selected)){
                        if(generation!=section||Thread.currentThread().isInterrupted())return;
                        directory.put(film.key(),curatedArt(film,art));
                    }
                }catch(Exception ignored){directory=null;}
                Map<String,Film> incoming=directory;
                a.ui.post(()->{
                    if(a.isDestroyed()||generation!=section)return;
                    page.done=1;
                    if(incoming==null)page.failed=1;
                    else page.map=incoming;
                    if(a.tab==4&&pages.get(key())==page)draw(page);
                });
            }));
            return;
        }
        for(int i=0;i<page.total;i++){
            JSONObject rule=a.providers.optJSONObject(i);
            browsing.add(lists.submit(()->{
                if(a.isDestroyed()||!enabled()||generation!=section||Thread.currentThread().isInterrupted())return;
                Find.Listing result=null;
                try{
                    Find find=new Find(rule,"");
                    result=find.browse(target,pageNumber);
                }catch(Exception ignored){}
                Find.Listing incoming=result;
                a.ui.post(()->{
                    if(a.isDestroyed()||generation!=section)return;
                    page.done++;
                    if(incoming==null)page.failed++;
                    else{
                        page.max=Math.max(page.max,incoming.pages);
                        for(Film f:incoming.films)page.map.merge(f.key(),curatedArt(f,curated.map),Film::merge);
                    }
                    if(a.tab==4&&pages.get(key())==page&&(page.settled()||page.done==1||page.map.size()<24))draw(page);
                });
            }));
        }
    }
    private static Film curatedArt(Film f,Map<String,Film> catalog){
        Film art=catalog.get(f.key());
        if(art!=null&&f.pending()&&!art.poster.isEmpty())try{
            return new Film(new JSONObject(f.data.toString()).put("poster",art.poster)
                .put("backdrop",art.backdrop).put("posterProvider","catalog"));
        }catch(JSONException ignored){}
        return f;
    }
    void leaveList(){
        ++section;
        homeRequest=false;
        for(Future<?> task:browsing)task.cancel(true);
        browsing.clear();
        pages.values().removeIf(p->!p.settled());
    }
    void clearSources(){
        pages.clear();
        region=decade=tag="";number=1;
        featured.removeIf(f->!f.id.startsWith("feature:"));
        curated.map.values().removeIf(f->!f.id.startsWith("feature:"));
    }
    void resetQualityFilters(){number=1;region=decade=tag="";locked=null;}
    boolean needsReload(){return enabled()&&!genre.equals("精选")&&!pages.containsKey(key());}
    private static Set<String> regions(Film f){
        Set<String> found=new LinkedHashSet<>();
        for(String name:f.region.split("[,，/、 ]+")){
            if(name.matches("中国大陆|中国内地|内地|大陆"))name="大陆";
            else if(name.equals("中国香港"))name="香港";
            else if(name.equals("中国台湾"))name="台湾";
            if(!name.isEmpty())found.add(name);
        }
        return found;
    }
    private static Set<String> tags(Film f){
        Set<String> found=new LinkedHashSet<>();
        JSONArray list=f.data.optJSONArray("genres");
        if(list!=null)for(int i=0;i<list.length();i++){
            String s=list.optString(i).trim();if(!s.isEmpty())found.add(s);
        }
        return found;
    }
    static List<Film> directorySelection(Collection<Film> all,String area,String era,String type){
        List<Film> found=new ArrayList<>();
        for(Film f:all)if((area.isEmpty()||regions(f).contains(area))&&
            (era.isEmpty()||era.equals(decade(f)))&&(type.isEmpty()||tags(f).contains(type)))found.add(f);
        return found;
    }
    static List<Film> directoryPage(List<Film> films,int page){
        int last=Math.max(1,(films.size()+29)/30);
        int n=Math.min(Math.max(1,page),last);
        return films.subList(Math.min((n-1)*30,films.size()),Math.min(n*30,films.size()));
    }
    private static String decade(Film f){return (f.year/10*10)+" 年代";}
    private void choose(Page p,boolean byRegion){
        TreeSet<String> values=new TreeSet<>();
        for(Film f:p.map.values()){
            if(byRegion)values.addAll(regions(f));else values.add(decade(f));
        }
        List<String> names=new ArrayList<>(values);if(!byRegion)Collections.reverse(names);
        String selected=byRegion?region:decade;
        if(!selected.isEmpty()&&!names.contains(selected))names.add(selected);
        names.add(0,byRegion?"全部地区":"全部年代");
        a.choices(byRegion?"按地区筛选":"按年代筛选",names.toArray(new String[0]),Math.max(0,names.indexOf(selected)),n->{
            String chosen=n==0?"":names.get(n);if(byRegion)region=chosen;else decade=chosen;
            if(p==locked||genre.equals("精选")||genre.equals("片源目录"))number=1;
            p.limit=30;draw(p);a.body.scrollTo(0,0);
        });
    }
    private void chooseTag(Page p){
        TreeSet<String> values=new TreeSet<>();
        for(Film f:p.map.values())values.addAll(tags(f));
        List<String> names=new ArrayList<>(values);names.add(0,"全部类型");
        a.choices("按类型筛选",names.toArray(new String[0]),Math.max(0,names.indexOf(tag)),n->{
            tag=n==0?"":names.get(n);number=1;p.limit=30;draw(p);a.body.scrollTo(0,0);
        });
    }
    private void step(int n){number=n;a.show(4);}
    private enum Shelf {
        CC("随片字幕","标有“在线”的字幕在出画后读取。外语字幕可在播放器的字幕菜单中选择中文翻译。"),
        INDEX("弹幕索引","仅收录对应版本的索引。实际弹幕取决于来源，可能为空。"),
        SOUND("海外有声轨","仅收录海外片单中标有音频编码的版本。部分默片只有配乐。");
        final String title,note;
        Shelf(String title,String note){this.title=title;this.note=note;}
        List<Film> films(Comments.Shelves all){return this==CC?all.captions:this==SOUND?all.sound:all.indexed;}
    }
    private void shelf(Shelf shelf){
        if(shelves==null){a.notice("正在整理本地片单，请稍后再试");return;}
        List<Film> films=shelf.films(shelves).stream().filter(a.library::visible).collect(java.util.stream.Collectors.toList());
        if(films.isEmpty()){a.notice("这份片单暂无影片");return;}
        String[] titles=new String[films.size()];
        for(int i=0;i<titles.length;i++){
            Film f=films.get(i);
            String status=!enabled()&&f.pending()?"需社区搜索":"";
            if(shelf==Shelf.SOUND){
                status=f.sources.stream().filter(s->!s.community()).map(s->s.data.optString("audioCodec").trim())
                    .filter(v->!v.isEmpty()).findFirst().orElse("");
            }else if(shelf==Shelf.CC){
                Source sub=f.subtitles.get(Captions.preferred(f.subtitles));
                status=Film.join(sub.label,sub.url.startsWith("subtitles/")?"随包":"在线");
            }
            titles[i]=Film.join(f.title,""+f.year,status);
        }
        String heading=Film.join(shelf.title,films.size()+" 部");
        Sheet.options(a,heading,titles,-1,n->a.open(films.get(n)),shelf.note);
    }
    void qualityMenu(){
        Sheet sheet=new Sheet(a,"按画质找片");
        sheet.body(a.library.fixedQuality()?"选择其他档位会同步切换全局画质。":"点影片按所选画质播放一次，保留原来的播放偏好。");
        addQualityRows(sheet);
        sheet.show();
    }
    private void addQualityRows(Sheet sheet){
        Map<Quality,TextView> views=new EnumMap<>(Quality.class);
        counts=views;
        sheet.dialog.setOnDismissListener(dialog->{if(counts==views)counts=null;});
        for(Quality grade:Quality.FILTERS){
            String title=grade==Quality.QHD?"2K · 1440p":grade.label;
            views.put(grade,sheet.row(title,byQuality.get(grade).size()+" 部",()->{
                List<Film> films=byQuality.get(grade);
                if(films.isEmpty()){a.notice("暂无该画质的影片");return;}
                boolean fixed=a.library.fixedQuality();
                if(fixed&&a.library.quality()!=grade)a.fixedQuality(grade);
                String note=(fixed?"当前画质 "+grade.label+"。":"仅本次按 "+grade.label+" 播放。")+"在线影片按实测尺寸收录，点开时复查对应画质。";
                Sheet.options(a,Film.join(title,films.size()+" 部"),new GradeRows(a,grade,films),
                    -1,n->a.open(films.get(n),grade),note,false);
            }));
        }
    }
    static final class GradeRows extends BaseAdapter {
        private final Style a;
        private final Quality grade;
        private final List<Film> films;
        GradeRows(Style a,Quality grade,List<Film> films){this.a=a;this.grade=grade;this.films=films;}
        public int getCount(){return films.size();}
        public Film getItem(int i){return films.get(i);}
        public long getItemId(int i){return i;}
        public View getView(int i,View recycled,ViewGroup parent){
            LinearLayout row;
            if(recycled instanceof LinearLayout)row=(LinearLayout)recycled;
            else{
                row=a.pad(a.col(),20,11,20,11);
                row.setMinimumHeight(a.dp(56));
                TextView title=a.add(row,a.text("",16,a.PAPER,true),F,W);
                title.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
                TextView meta=a.add(row,a.pad(a.text("",13,a.DIM,false),0,5,0,0),F,W);
                meta.setLineSpacing(a.dp(3),1);
                meta.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
            }
            Film f=getItem(i);
            String title=Film.join(f.title,f.year>0?Integer.toString(f.year):"");
            String details=grade.details(f);
            if(f.pending()&&a instanceof MainActivity){
                String size=((MainActivity)a).discovery.measurements.size(f,grade);
                if(size!=null)details=Film.join(size,"实测 · 播放前复查");
            }
            if(a instanceof MainActivity){
                List<BtVerified.Record> bt=((MainActivity)a).btVerified.forFilm(f,grade);
                if(!bt.isEmpty())details=Film.join(details,bt.get(0).width+"×"+bt.get(0).height+" · BT 外部客户端");
            }
            ((TextView)row.getChildAt(0)).setText(title);
            ((TextView)row.getChildAt(1)).setText(details);
            row.setContentDescription(Film.join(title,details,
                a instanceof MainActivity && ((MainActivity)a).library.fixedQuality()?"播放 "+grade.label:"按 "+grade.label+" 播放一次"));
            return row;
        }
    }
    private void filters(Page page){
        Sheet sheet=new Sheet(a,"筛选电影");
        addQualityRows(sheet);a.rule(sheet.content,20);
        sheet.row("影片片单","",()->shelfFilters(page));
        sheet.row("地区、年代和类型","",()->detailFilters(page));
        sheet.show();
    }
    private void shelfFilters(Page page){
        Sheet sheet=new Sheet(a,"影片片单");
        for(Shelf shelf:Shelf.values())
            sheet.row(shelf.title,shelves==null?"":shelf.films(shelves).stream().filter(a.library::visible).count()+" 部",()->shelf(shelf));
        sheet.show();
    }
    private void detailFilters(Page page){
        Sheet sheet=new Sheet(a,"地区、年代和类型");
        sheet.row("地区",region.isEmpty()?"全部":region,()->choose(page,true));
        sheet.row("年代",decade.isEmpty()?"全部":decade,()->choose(page,false));
        if(page==locked||genre.equals("片源目录"))sheet.row("类型",tag.isEmpty()?"全部":tag,()->chooseTag(page));
        if(!region.isEmpty()||!decade.isEmpty()||!tag.isEmpty())sheet.row("清除筛选","",()->{
            region=decade=tag="";if(page==locked||genre.equals("精选")||genre.equals("片源目录"))number=1;
            page.limit=30;draw(page);a.body.scrollTo(0,0);
        });
        sheet.show();
    }
    private void genres(){
        List<String> titles=new ArrayList<>();
        if(hasIndexed())titles.add("片源目录");
        if(!onlyIndexed())titles.addAll(Arrays.asList(genres));
        if(!featured.isEmpty())titles.add(0,"精选");
        a.choices("电影类型",titles.toArray(new String[0]),titles.indexOf(genre),n->{
            if(!genre.equals(titles.get(n))){
                genre=titles.get(n);number=1;region=decade=tag="";a.show(4);
            }
        });
    }
    private void draw(Page p){
        grid.removeAllViews();
        boolean local=p==locked;
        if(local){
            LinearLayout grade=a.add(grid,a.pad(a.row(),a.margin(),0,a.margin(),0),F,48);
            a.add(grade,a.single("只看 "+a.library.quality().label,15,a.RED,true),0,F,1);
            a.add(grade,a.iconText("exit","取消",a.DIM,13,true,a::clearQuality),W,48);
            a.add(grade,a.iconText("next","搜索",a.RED,13,true,a::enterSearch),W,48);
        }
        List<Film> visible=new ArrayList<>();
        for(Film f:directorySelection(p.map.values(),region,decade,tag))
            if((local||!genre.equals("精选")||supported(f))&&browse(f))visible.add(f);
        if(local||genre.equals("精选")||genre.equals("片源目录")){
            if(p.settled()){
                p.max=Math.max(1,(visible.size()+29)/30);
                number=Math.min(number,p.max);
                visible=directoryPage(visible,number);
            }else visible.clear();
        }else visible.sort(Comparator.comparing((Film f)->f.poster.isEmpty()).thenComparingInt(f->-f.sources.size()));
        int edge=a.margin();
        LinearLayout bar=a.add(grid,a.pad(a.row(),a.material?edge:edge-4,0,a.material?edge:4,0),F,W);
        LinearLayout filters=a.add(bar,a.row(),F,W);
        if(a.material){filters.setBackground(a.panel(28));a.pad(filters,8,0,2,0);}
        TextView type=a.add(filters,a.iconText("down",local?(tag.isEmpty()?"全部类型":tag):genre,a.PAPER,17,true,local?()->chooseTag(p):this::genres),W,52);
        type.setContentDescription("类型，"+(local?(tag.isEmpty()?"全部类型":tag):genre));
        a.gap(filters,10);
        boolean filtered=!region.isEmpty()||!decade.isEmpty()||!tag.isEmpty();
        TextView refine=a.add(filters,a.iconText("filter","筛选",filtered?a.RED:a.DIM,14,false,()->filters(p)),0,52,1);
        refine.setGravity(LEFT|VC);refine.setContentDescription("筛选电影，画质、随片字幕、弹幕索引、海外有声轨、地区和年代");
        if(a.width()<350||a.getResources().getConfiguration().fontScale>1.12f)refine.setText("");
        ImageView prev=a.add(filters,a.tap(a.icon("prev",a.PAPER,17,"上一页"),()->step(number-1)),48,48);
        prev.setEnabled(number>1);prev.setAlpha(prev.isEnabled()?1:.3f);
        TextView page=a.add(filters,a.tap(a.figure(a.single(number+" / "+(p.max>0?p.max:"…"),12,a.DIM,false)),()->jump(p)),W,48);
        page.setMinWidth(a.dp(48));page.setMaxWidth(a.dp(74));page.setGravity(MID);
        page.setContentDescription("跳页，当前第 "+number+" 页");
        ImageView next=a.add(filters,a.tap(a.icon("next",a.PAPER,17,"下一页"),()->step(number+1)),48,48);
        next.setEnabled(number<p.max);next.setAlpha(next.isEnabled()?1:.3f);
        if(!p.settled()){
            ProgressBar progress=a.add(grid,new ProgressBar(a,null,android.R.attr.progressBarStyleHorizontal),F,2);
            progress.setIndeterminate(true);progress.setIndeterminateTintList(android.content.res.ColorStateList.valueOf(a.RED));
        }
        String state=p.settled()?"本页 "+visible.size()+" 部":"正在载入  "+p.done+" / "+p.total;
        a.add(grid,a.pad(a.text(Film.join(region,decade,tag,state),13,filtered?a.RED:a.DIM,false),edge,10,edge,17),F,W);
        int cols=LayoutSpec.columns(a.width()),gap=LayoutSpec.gutter(a.width());
        int w=LayoutSpec.poster(a.width()),h=Math.round(w*1.45f);
        LinearLayout row=null;
        for(int i=0;i<Math.min(visible.size(),p.limit);i++){
            if(i%cols==0)row=a.add(grid,a.pad(a.row(),edge,0,edge,22),F,W);
            else a.gap(row,gap);
            a.posterTile(row,visible.get(i),w,h,false);
        }
        if(visible.size()>p.limit){
            LinearLayout expand=a.add(grid,a.pad(a.row(),16,0,16,16),F,W);
            a.add(expand,a.button("","展开本页其余 "+(visible.size()-p.limit)+" 部",a.PAPER,a.SURFACE,()->{
                int scroll=a.body.getScrollY();p.limit+=30;draw(p);a.body.post(()->a.body.scrollTo(0,scroll));
            }),F,48);
        }
        if(p.settled()&&visible.isEmpty()){
            String reason=p.failed>0&&p.failed==p.total?"片库暂时无法连接":"这页没有符合条件的电影";
            a.add(grid,a.pad(a.text(reason,15,a.PAPER,false),17,14,17,12),F,W);
        }
        if(p.settled()&&(p.max>1||p.failed>0)){
            LinearLayout foot=a.add(grid,a.pad(a.row(),16,8,16,24),F,W);
            a.add(foot,a.button("",p.failed>0?"重试本页":"随机一页",a.PAPER,a.SURFACE,()->{
                if(p.failed>0){load();a.body.scrollTo(0,0);}
                else if(p.max>1)step(1+new Random().nextInt(p.max));
            }),0,48,1);
            if(p.max>number){a.gap(foot,10);a.add(foot,a.button("next","下一页",a.design.light()?WHITE:BLACK,a.RED,()->step(number+1)),0,48,1);}
        }
    }
    private void jump(Page p){
        if(p.max<=1)return;
        String[] options=new String[Math.min(20000,p.max)];
        for(int i=0;i<options.length;i++)options[i]="第 "+(i+1)+" 页";
        a.choices(genre+"电影",options,number-1,pos->step(pos+1));
    }
    void cancel(){
        resolveId++;remaining=0;
        for(Future<?> job:resolving)job.cancel(true);resolving.clear();
        if(curtain!=null){a.root.removeView(curtain);a.content.setVisibility(View.VISIBLE);}
        curtain=null;
    }
    void supplement(Film target){supplement(target,a.engine.quality);}
    void supplement(Film target,Quality wanted){
        if(!enabled()||!a.foreground)return;
        cancel();
        int id=resolveId;
        remaining=a.providers.length();
        for(int i=0;i<a.providers.length();i++){
            JSONObject rule=a.providers.optJSONObject(i);
            resolving.add(a.searches.submit(()->{
                if(!enabled()||id!=resolveId||Thread.currentThread().isInterrupted())return;
                try{
                    new Find(rule,target.title+" "+target.year,wanted).resolve(target,f->a.ui.post(()->{
                        if(id==resolveId&&a.foreground&&enabled()){measured(f);a.engine.addVerified(f);}
                    }));
                }catch(Exception ignored){}
                finally{a.ui.post(()->{if(id==resolveId)remaining--;});}
            }));
        }
    }
    void resolve(Film target){resolve(target,null);}
    void resolve(Film target,Quality once){
        if(!enabled()){a.notice("请在放映设置中开启社区搜索");return;}
        cancel();a.engine.release();
        int id=resolveId;
        best=null;completed=0;comparing=false;a.content.setVisibility(View.INVISIBLE);
        curtain=a.put(a.root,a.frame(),F,F,MID);curtain.setBackgroundColor(a.BG);curtain.setClickable(true);
        LinearLayout stack=a.put(curtain,a.col(),F,W,MID,18,0,18,0);stack.setGravity(MID);
        int posterH=Math.min(248,Math.round(a.height()*.34f));
        a.add(stack,a.poster(target),Math.round(posterH*.71f),posterH);
        a.gap(stack,18);a.add(stack,a.display(a.single(target.title,23,a.PAPER,true)),W,W);
        a.gap(stack,6);a.add(stack,a.single(target.meta(),13,a.DIM,false),W,W);
        a.gap(stack,21);
        ProgressBar progress=a.add(stack,new ProgressBar(a,null,android.R.attr.progressBarStyleHorizontal),152,6);
        progress.setIndeterminate(true);progress.setIndeterminateTintList(android.content.res.ColorStateList.valueOf(a.RED));
        requested=once;
        Quality wanted=once!=null?once:a.library.quality();
        String prompt=wanted==Quality.AUTO?"正在检查播放线路":"正在匹配 "+wanted.label;
        loading=a.add(stack,a.single(prompt,13,a.PAPER,false),W,45);
        a.add(stack,a.button("","取消",a.PAPER,a.SURFACE,this::cancel),W,48);
        Set<String> known=new HashSet<>();
        for(Source s:target.sources)known.add(s.data.optString("provider"));
        List<JSONObject> ordered=new ArrayList<>();
        for(int i=0;i<a.providers.length();i++)ordered.add(a.providers.optJSONObject(i));
        ordered.sort(Comparator.comparingInt(rule->known.contains(rule.optString("name"))?0:1));
        int count=remaining=ordered.size();
        String terms=target.title+" "+target.year;
        for(int i=0;i<count;i++){
            JSONObject rule=ordered.get(i);
            resolving.add(a.searches.submit(()->{
                if(!enabled()||id!=resolveId||Thread.currentThread().isInterrupted())return;
                try{
                    new Find(rule,terms,wanted).resolve(target,f->a.ui.post(()->{
                        if(id!=resolveId||a.isDestroyed())return;
                        measured(f);
                        if(once!=null&&!once.matches(f.sources.get(0)))return;
                        if(curtain==null){a.engine.addVerified(f);return;}
                        boolean first=best==null;
                        best=first?f.displayAs(target):best.merge(f);
                        int delay=wanted.startDelay(f.sources.get(0),first,a.library.fixedQuality(),count>1,comparing);
                        if(delay==0)start(id);
                        else if(delay>0){
                            if(delay==Quality.COMPARE_MS){
                                comparing=true;
                                loading.setText("正在比较同档线路");
                            }
                            a.ui.postDelayed(()->start(id),delay);
                        }
                    }));
                }catch(Exception ignored){}
                finally{a.ui.post(()->{
                    if(id!=resolveId||a.isDestroyed())return;
                    remaining--;
                    if(curtain==null)return;
                    loading.setText((comparing?"正在比较同档线路":prompt)+"  "+(++completed)+" / "+count);
                    if(completed>=count){
                        if(best!=null)start(id);
                        else none(target);
                    }
                });}
            }));
        }
        a.ui.postDelayed(()->{
            if(id==resolveId&&curtain!=null){
                if(best!=null){start(id);a.notice("部分线路响应较慢，可在画质菜单重新检查");}
                else none(target);
            }
        },20000);
    }
    private void start(int id){
        if(id!=resolveId||best==null||curtain==null)return;
        if(!a.foreground){cancel();return;}
        a.root.removeView(curtain);curtain=null;a.content.setVisibility(View.VISIBLE);a.open(best,requested);
    }
    private void none(Film f){
        cancel();
        Sheet sheet=new Sheet(a,f.title);
        sheet.body("暂时没有通过检查的播放线路。");
        Quality retry=requested;
        sheet.row("重试","",()->resolve(f,retry));
        sheet.row("按片名查找","",()->{a.query=f.title;a.show(3);a.search();});sheet.show();
    }
}
