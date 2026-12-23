package app.togata;

import android.app.*;
import android.view.*;
import android.view.inputmethod.*;
import android.widget.*;
import android.content.res.Configuration;
import android.content.pm.ActivityInfo;
import android.graphics.*;
import android.graphics.drawable.GradientDrawable;
import android.text.InputFilter;
import android.os.*;
import java.util.*;
import java.util.concurrent.*;
import java.util.stream.Collectors;
import org.json.*;

public final class MainActivity extends Style {
    final List<Film> catalog=new ArrayList<>(),spotlights=new ArrayList<>();
    final List<Film> nasaCatalog=new ArrayList<>();
    ForeignCatalog foreign;
    BtVerified btVerified;
    final Map<String,List<Film>> stations=new LinkedHashMap<>();
    final Set<String> bundledSites=new HashSet<>(),selectedBuiltins=new HashSet<>();
    final Map<String,Film> results=new LinkedHashMap<>();
    final ExecutorService searches=Executors.newFixedThreadPool(5);
    final Updates updates=new Updates(this);
    final List<Future<?>> jobs=new ArrayList<>();
    JSONArray providers,availableProviders;
    int selectedCount;
    Library library;
    Playback engine;
    Discovery discovery;
    PlayerPage page;
    FrameLayout root,content,hero;
    ScrollView body;
    LinearLayout items,nav;
    EditText field;
    TextView status;
    int tab,from,focus,request,done,failed,online;
    boolean foreground;
    boolean drafting,searchPaused;
    String query="";
    private final Runnable preload=()->{
        if(foreground&&tab==0&&page==null&&discovery.curtain==null){
            if(spotlights.isEmpty())return;
            Film f=spotlights.get(focus);
            if(f.pending())engine.release();else engine.warm(f);
        }
    };
    private final Runnable refresh=()->{if(tab==3&&status!=null)drawResults();};
    private final Runnable suggest=()->{
        if(tab!=3||page!=null)return;
        query=field.getText().toString().trim();drafting=true;online=done=failed=0;results.clear();
        MovieQuery terms=new MovieQuery(query);
        if(!terms.norm.isEmpty()){
            List<Film> pool=new ArrayList<>(catalog);
            if(discovery.enabled())for(Film f:discovery.featured)if(discovery.supported(f))pool.add(f);
            pool.addAll(localIndexHits(query,9));
            pool.removeIf(f->!terms.matches(f)||!discovery.browse(f));
            pool.sort(Comparator.comparingInt(terms::rank));
            for(Film f:pool){if(results.size()>=9)break;results.putIfAbsent(f.key(),f);}
        }
        drawResults();body.scrollTo(0,0);
    };
    List<Film> localIndexHits(String query,int limit){
        try{return Find.indexSuggestions(providers,query,limit);}
        catch(JSONException ignored){return Collections.emptyList();}
    }
    @Override protected void onCreate(Bundle state){
        super.onCreate(state);
        try{
            for(String json:new String[]{"films.json","classics.json","commons.json","modern.json"}){
                String content=asset(json);
                if((json.equals("commons.json")||json.equals("modern.json"))&&content.isEmpty())continue;
                JSONArray arr=new JSONArray(content);
                for(int i=0;i<arr.length();i++)catalog.add(new Film(arr.getJSONObject(i),json.equals("modern.json")));
            }
            availableProviders=new JSONArray(asset("sources.json"));
            for(int i=0;i<availableProviders.length();i++)bundledSites.add(sourceKey(availableProviders.getJSONObject(i)));
            providers=new JSONArray();
            Find.installIndex(optionalArray("site-index.json"));
            List<Film> recent=new ArrayList<>();
            loadStation("recent-archive","recent:ia-",recent);
            loadStation("recent-world","recent:world-",recent);
            loadStation("recent-docs","recent:docs-",recent);
            recent.sort(Comparator.comparingInt((Film f)->f.recent().ordinal()).thenComparingInt(f->-f.year));
            registerStation("recent",Film.Recent.MOVIES.title,"https://archive.org/details/opensource_movies",recent);
            station("nasa","modern:svs-","NASA 影像馆","https://science.nasa.gov/svs/",nasaCatalog);
            station("documentaries","doc:","NASA 科学纪录片","https://images.nasa.gov/",new ArrayList<>());
            station("world","world:","互联网档案馆 · 字幕电影","https://archive.org/details/feature_films",new ArrayList<>());
        }catch(JSONException e){throw new IllegalStateException(e);}
        btVerified=new BtVerified(new JSONArray(),System.currentTimeMillis(),Collections.emptyList());
        library=new Library(getSharedPreferences("cinema",MODE_PRIVATE),catalog);
        JSONArray custom=optionalPreferenceArray(library.prefs.getString("sourcesCustom","[]"));
        for(int i=0;i<custom.length();i++){
            JSONObject r=custom.optJSONObject(i);
            if(r==null)continue;
            try{addAvailable(rule(r.optString("name"),r.optString("url")));}catch(Exception ignored){}
        }
        refreshProviders();
        engine=new Playback(this,library);
        String savedDesign=library.prefs.getString("appearance",Design.EDITORIAL.id);
        appearance(Design.read(savedDesign));
        if(!design.id.equals(savedDesign))library.prefs.edit().putString("appearance",design.id).apply();
        discovery=new Discovery(this);
        root=frame();root.setBackgroundColor(BG);
        if(Build.VERSION.SDK_INT>=30){
            getWindow().setDecorFitsSystemWindows(false);
            root.setOnApplyWindowInsetsListener((v,in)->{
                android.graphics.Insets bounds=in.getInsets(WindowInsets.Type.systemBars()|WindowInsets.Type.displayCutout()|WindowInsets.Type.ime());
                if(page!=null&&page.full)v.setPadding(0,0,0,0);
                else v.setPadding(bounds.left,bounds.top,bounds.right,bounds.bottom);
                return in;
            });
        }
        setContentView(root);
        root.post(()->{if(!isDestroyed()&&page==null)appearance(design);});
        content=put(root,frame(),F,F,MID);
        if(state!=null)focus=state.getInt("focus",0);
        else{
            android.net.ConnectivityManager cm=getSystemService(android.net.ConnectivityManager.class);
            if(cm==null||cm.getActiveNetwork()==null)focus=3;
        }
        show(0);
        if(!library.prefs.getBoolean("sourcesChosen",false))
            root.post(()->{if(!isDestroyed()&&page==null&&!library.prefs.getBoolean("sourcesChosen",false))chooseSources();});
    }
    private void station(String type,String prefix,String name,String key,List<Film> films)throws JSONException{
        loadStation(type,prefix,films);
        registerStation(type,name,key,films);
    }
    private void loadStation(String type,String prefix,List<Film> films){
        JSONArray entries=optionalArray("stations/"+type+".json");
        for(int i=0;i<entries.length();i++){
            JSONObject o=entries.optJSONObject(i);
            if(o==null||!o.optString("id").startsWith(prefix))continue;
            Film film=new Film(o,!type.equals("world"));
            if(film.recent()==null||ForeignCatalog.validRecent(film))films.add(film);
        }
    }
    private void registerStation(String type,String name,String key,List<Film> films)throws JSONException{
        stations.put(type,films);
        if(films.stream().anyMatch(Film::longEnough))
            availableProviders.put(new JSONObject().put("name",name).put("url",key).put("type",type));
    }
    JSONArray optionalArray(String name){
        String raw=asset(name);
        try{return raw.isEmpty()?new JSONArray():new JSONArray(raw);}
        catch(JSONException ignored){return new JSONArray();}
    }
    private static JSONArray optionalPreferenceArray(String raw){
        try{return new JSONArray(raw);}catch(JSONException ignored){return new JSONArray();}
    }
    static JSONObject rule(String name,String address)throws Exception{
        String url=Net.resolve(null,address.trim());
        okhttp3.HttpUrl parsed=okhttp3.HttpUrl.parse(url);
        if(parsed==null||parsed.query()!=null||parsed.fragment()!=null)throw new java.io.IOException("地址不应包含查询参数");
        name=name.trim();
        if(name.isEmpty())name=parsed.host();
        if(name.length()>80||name.chars().anyMatch(Character::isISOControl))throw new java.io.IOException("名称无效");
        return new JSONObject().put("name",name).put("url",url);
    }
    private boolean addAvailable(JSONObject rule){
        String key=sourceKey(rule);
        for(int i=0;i<availableProviders.length();i++){
            JSONObject existing=availableProviders.optJSONObject(i);
            if(existing!=null&&sourceKey(existing).equals(key))return false;
        }
        if(availableProviders.length()>=40)return false;
        availableProviders.put(rule);return true;
    }
    static String sourceKey(JSONObject rule){
        try{
            byte[] bytes=java.security.MessageDigest.getInstance("SHA-256")
                .digest(rule.optString("url").getBytes(java.nio.charset.StandardCharsets.UTF_8));
            StringBuilder out=new StringBuilder();
            for(byte b:bytes)out.append(String.format(java.util.Locale.ROOT,"%02x",b&255));
            return out.toString();
        }catch(java.security.NoSuchAlgorithmException e){throw new IllegalStateException(e);}
    }
    void refreshProviders(){
        JSONArray active=new JSONArray();
        selectedCount=0;
        selectedBuiltins.clear();
        catalog.removeIf(Film::station);
        if(library.prefs.getBoolean("sourcesChosen",false)&&library.prefs.getBoolean("online",true)){
            Set<String> chosen=library.prefs.getStringSet("sourcesSelected",Collections.emptySet());
            for(int i=0;i<availableProviders.length();i++){
                JSONObject rule=availableProviders.optJSONObject(i);
                if(rule!=null&&chosen.contains(sourceKey(rule))){
                    selectedCount++;
                    List<Film> station=stations.get(rule.optString("type"));
                    if(station!=null){
                        if(!station.isEmpty()&&!catalog.contains(station.get(0)))catalog.addAll(station);
                    }else{
                        active.put(rule);
                        if(bundledSites.contains(sourceKey(rule)))selectedBuiltins.add(rule.optString("name"));
                    }
                }
            }
        }
        providers=active;
        library.reindex();
        foreign=new ForeignCatalog(catalog);
        if(discovery!=null)discovery.resetMeasurements();
    }
    void chooseSources(){chooseSources(null);}
    private Set<String> recommendedSources(){
        Set<String> picked=new HashSet<>();
        for(int i=0;i<availableProviders.length();i++){
            JSONObject r=availableProviders.optJSONObject(i);
            if(r!=null&&r.optBoolean("recommended")&&(r.optString("indexCategory").isEmpty()
                ||Find.indexedCount(r.optString("url"))>0))picked.add(sourceKey(r));
        }
        if(!picked.isEmpty())return picked;
        for(int i=0;i<Math.min(3,availableProviders.length());i++){
            JSONObject r=availableProviders.optJSONObject(i);
            if(r!=null&&r.optString("indexCategory").isEmpty())picked.add(sourceKey(r));
        }
        return picked;
    }
    private void chooseSources(Set<String> draft){
        boolean chosen=library.prefs.getBoolean("sourcesChosen",false);
        Set<String> current=draft==null?new HashSet<>(library.prefs.getStringSet("sourcesSelected",Collections.emptySet())):new HashSet<>(draft);
        if(!chosen&&draft==null){
            boolean previous=!library.prefs.getAll().isEmpty();
            boolean onlineBefore=library.prefs.getBoolean("online",true);
            if(onlineBefore&&!previous)current.addAll(recommendedSources());
            else if(onlineBefore)for(int i=0;i<Math.min(7,availableProviders.length());i++){
                JSONObject rule=availableProviders.optJSONObject(i);if(rule!=null)current.add(sourceKey(rule));
            }
        }
        Set<String> available=new HashSet<>();
        for(int i=0;i<availableProviders.length();i++){
            JSONObject r=availableProviders.optJSONObject(i);if(r!=null)available.add(sourceKey(r));
        }
        current.retainAll(available);
        Sheet sheet=new Sheet(this,"选择片源");
        sheet.body("搜索时，实时站点会收到片名，编目站点只接收影片编号。确认后，非计费网络下会抽查所选站点的视频头，逐步更新画质数量。抽查不发送搜索词，关闭预加载可停用。");
        LinearLayout footer=pad(row(),20,10,20,12);
        TextView count=add(footer,text("",14,DIM,false),0,48,1);
        count.setGravity(LEFT|VC);
        Runnable recount=()->{
            String value="已选 "+current.size()+" / "+availableProviders.length();
            count.setText(value);count.setContentDescription(value);
        };
        Map<String,CheckBox> boxes=new LinkedHashMap<>();
        LinearLayout actions=add(sheet.content,pad(row(),14,0,14,5),F,44);
        Runnable recommended=()->{
            Set<String> pick=recommendedSources();
            for(Map.Entry<String,CheckBox> e:boxes.entrySet())e.getValue().setChecked(pick.contains(e.getKey()));
        };
        Set<String> foreignKeys=new HashSet<>();
        for(String title:new String[]{"推荐","加上外网","全选","清空"}){
            Runnable action=title.equals("推荐")?recommended:()->{
                if(title.equals("加上外网")){
                    for(String key:foreignKeys)boxes.get(key).setChecked(true);
                    return;
                }
                boolean yes=title.equals("全选");for(CheckBox box:boxes.values())box.setChecked(yes);
            };
            TextView item=add(actions,tap(single(title,14,RED,true),action),0,44,title.equals("加上外网")?1.6f:1f);
            Transport.fit(item,10,14);
            item.setGravity(MID);item.setContentDescription(title+"片源");
        }
        for(boolean external:new boolean[]{false,true}){
            sheet.body(external?"外网":"国内");
            for(int i=0;i<availableProviders.length();i++){
                JSONObject rule=availableProviders.optJSONObject(i);
                if(rule==null)continue;
                List<Film> station=stations.get(rule.optString("type"));
                if(external!=(station!=null))continue;
                String key=sourceKey(rule),name=rule.optString("name");
                if(external)foreignKeys.add(key);
                int indexed=Find.indexedCount(rule.optString("url"));
                LinearLayout row=add(sheet.content,pad(row(),20,4,18,4),F,W);
                row.setMinimumHeight(dp(56));
                String hint=station!=null?stationHint(station):
                    indexed>0?" · "+indexed+" 部":!rule.optString("indexCategory").isEmpty()?" · 目录不可用":
                    rule.optBoolean("featureOnly")?" · 60 分钟以上":"";
                TextView label=add(row,text(name+hint,16,PAPER,false),0,W,1);
                CheckBox check=add(row,new CheckBox(this),48,48);
                check.setButtonTintList(android.content.res.ColorStateList.valueOf(RED));
                check.setChecked(current.contains(key));check.setContentDescription(name);
                boxes.put(key,check);
                check.setOnCheckedChangeListener((button,on)->{if(on)current.add(key);else current.remove(key);recount.run();});
                label.setOnClickListener(v->check.setChecked(!check.isChecked()));
            }
        }
        sheet.body("以下官方频道在站外播放，不计入画质片单。");
        sheet.row("国家地理 · 免费专区","站外播放",()->external("https://www.nationalgeographic.com/tv/browse/watch-free"));
        sheet.row("莫斯科电影制片厂 · 英语频道","站外播放",()->external("https://www.youtube.com/@Mosfilm_eng"));
        sheet.row("添加或导入片源","HTTPS / JSON",()->addSources(current));
        recount.run();
        TextView done=add(footer,button("","完成选择",WHITE,RED,()->{
            sheet.dismiss();
            String requested=tab==3&&field!=null?field.getText().toString().trim():"";
            boolean redo=!requested.isEmpty()&&MovieQuery.safe(requested);
            if(redo)query=requested;
            cancelSearch();discovery.cancelSamples();discovery.cancel();discovery.leaveList();
            Net.client.dispatcher().cancelAll();
            discovery.clearSources();Find.clearCatalogCache();engine.release();
            library.prefs.edit().putStringSet("sourcesSelected",new HashSet<>(current))
                .putBoolean("sourcesChosen",true).putBoolean("online",!current.isEmpty()).apply();
            refreshProviders();
            discovery.rebuildShelves();
            results.clear();show(tab);
            if(redo)search();
            discovery.sampleSelected();
            notice(selectedCount==0?"已关闭在线片源":"已启用 "+selectedCount+" 个片源");
        }),W,48);
        done.setContentDescription("完成选择");
        sheet.showFixed(footer);
    }
    static String stationHint(List<Film> films){
        long count=films.stream().filter(Film::longEnough).count();
        long captions=films.stream().filter(Film::longEnough).filter(f->!f.subtitles.isEmpty()).count();
        return " · "+count+" 部"+(captions>0?" · "+captions+" 部含 CC":"");
    }
    void external(String url){
        try{startActivity(new android.content.Intent(android.content.Intent.ACTION_VIEW,android.net.Uri.parse(url)));}
        catch(android.content.ActivityNotFoundException e){notice("未找到可用的浏览器");}
    }
    private void addSources(Set<String> draft){
        Sheet sheet=new Sheet(this,"添加或导入片源");
        sheet.body("粘贴 MacCMS HTTPS 接口，或粘贴包含 name、url 的 JSON 规则数组。只读取站点地址，不运行脚本。");
        EditText input=add(sheet.content,pad(new EditText(this),20,8,20,8),F,W);
        input.setTextColor(PAPER);input.setHintTextColor(DIM);input.setHint("https://example.org/api.php/provide/vod");
        input.setMinLines(2);input.setMaxLines(6);
        sheet.row("添加","",()->{
            String raw=input.getText().toString().trim();
            try{
                if(raw.length()>65536)throw new java.io.IOException("规则过长");
                JSONArray incoming=raw.startsWith("[")?new JSONArray(raw):
                    raw.startsWith("{")?new JSONArray().put(new JSONObject(raw)):
                    new JSONArray().put(new JSONObject().put("url",raw));
                JSONArray saved=optionalPreferenceArray(library.prefs.getString("sourcesCustom","[]"));
                List<JSONObject> valid=new ArrayList<>();
                for(int i=0;i<incoming.length()&&i<40;i++){
                    JSONObject item=incoming.optJSONObject(i);
                    if(item==null)throw new java.io.IOException("规则格式无效");
                    valid.add(rule(item.optString("name"),item.optString("url")));
                }
                int added=0;
                for(JSONObject source:valid){
                    if(addAvailable(source)){saved.put(source);draft.add(sourceKey(source));added++;}
                }
                if(added==0)throw new java.io.IOException("没有可添加的新地址");
                library.prefs.edit().putString("sourcesCustom",saved.toString()).apply();
                notice("已添加 "+added+" 个片源");chooseSources(draft);
            }catch(Exception e){notice("片源地址无效或已存在");chooseSources(draft);}
        });
        sheet.row("返回","",()->chooseSources(draft));
        sheet.show();
    }
    @Override protected void onSaveInstanceState(Bundle out){super.onSaveInstanceState(out);out.putInt("focus",focus);}
    void keyboard(boolean show){
        InputMethodManager ime=getSystemService(InputMethodManager.class);
        if(ime==null)return;
        if(show&&field!=null){field.requestFocus();ime.showSoftInput(field,InputMethodManager.SHOW_IMPLICIT);}
        else if(root.getWindowToken()!=null)ime.hideSoftInputFromWindow(root.getWindowToken(),0);
    }
    void cancelSearch(){
        ++request;for(Future<?> f:jobs)f.cancel(true);jobs.clear();ui.removeCallbacks(refresh);ui.removeCallbacks(suggest);
    }
    private boolean btLibrary;
    private int ordinaryLibraryScroll,btLibraryScroll;
    private LinearLayout btLibraryView;
    private EditText btLibrarySearch;
    void registerBtSearch(EditText box){btLibrarySearch=box;}
    void show(int where){
        discovery.cancel();discovery.leaveList();
        if(tab!=3&&where==3)from=tab;
        if(where!=3){cancelSearch();keyboard(false);}
        if(where!=0&&!engine.active)engine.release();
        tab=where;content.removeAllViews();ui.removeCallbacks(preload);
        LinearLayout layout=put(content,col(),F,F,MID);
        if(where==3)searchBar(layout);else header(layout);
        if(where==4){
            LinearLayout switcher=add(layout,pad(row(),margin(),0,margin(),0),F,48);
            for(boolean bt:new boolean[]{false,true}){
                TextView choice=add(switcher,tap(single(bt?"BT 片库":"普通片库",15,bt==btLibrary?RED:DIM,true),()->{
                    if(bt==btLibrary)return;
                    if(btLibrary)btLibraryScroll=body.getScrollY();else ordinaryLibraryScroll=body.getScrollY();
                    btLibrary=bt;show(4);
                    int target=bt?btLibraryScroll:ordinaryLibraryScroll;
                    body.post(()->body.scrollTo(0,target));
                }),0,F,1);
                choice.setGravity(MID);choice.setContentDescription((bt?"BT 片库":"普通片库")+(bt==btLibrary?"，已选":""));
            }
        }
        body=add(layout,new ScrollView(this),F,0,1);
        body.setVerticalScrollBarEnabled(false);
        items=col();body.addView(items,new ScrollView.LayoutParams(F,W));
        if(tab==0)home();
        else if(tab==4){
            if(btLibrary){
                if(btLibraryView==null)btLibraryView=BtPage.library(this);
                if(btLibraryView.getParent() instanceof ViewGroup)((ViewGroup)btLibraryView.getParent()).removeView(btLibraryView);
                add(items,btLibraryView,F,W);
            }else discovery.view();
        }
        else if(tab==3)drawResults();
        else collection();
        if(tab!=3)navigation(layout);
    }
    void setDesign(Design d){
        if(design==d)return;
        int y=body.getScrollY();
        library.prefs.edit().putString("appearance",d.id).apply();
        appearance(d);btLibraryView=null;btLibrarySearch=null;root.setBackgroundColor(BG);show(tab);
        ScrollView target=body;target.post(()->target.scrollTo(0,y));
    }
    private void navigation(LinearLayout layout){
        nav=add(layout,row(),F,64);
        nav.setBackgroundColor(BG);
        String[] labels={"放映","片库","想看","历史"},icons={"home","grid","saved","clock"};
        int[] destinations={0,4,1,2};
        for(int i=0;i<destinations.length;i++){
            int index=destinations[i];boolean current=index==tab;
            int color=current?RED:DIM;
            LinearLayout button=add(nav,tap(col(),()->{
                if(index==tab)body.smoothScrollTo(0,0);else show(index);
            }),0,F,1);
            button.setGravity(MID);button.setSelected(current);
            button.setContentDescription(labels[i]+(current?"，当前页":""));
            int w=39;
            ImageView icon=add(button,icon(icons[i],color,22,""),w,28);
            gap(button,2);
            TextView label=add(button,single(labels[i],12,color,current),F,W);label.setGravity(MID);
        }
    }
    void enterSearch(){
        if(tab==4&&btLibrary&&btLibrarySearch!=null){
            btLibrarySearch.setVisibility(View.VISIBLE);btLibrarySearch.requestFocus();
            InputMethodManager ime=getSystemService(InputMethodManager.class);
            if(ime!=null)ime.showSoftInput(btLibrarySearch,InputMethodManager.SHOW_IMPLICIT);
            return;
        }
        query="";results.clear();drafting=searchPaused=false;done=failed=online=0;
        show(3);ui.post(()->{if(tab==3)keyboard(true);});
    }
    private void header(LinearLayout layout){
        LinearLayout top=add(layout,pad(row(),margin(),0,Math.max(3,margin()-13),0),F,62);
        if(tab==0){
            ImageView face=add(top,new ImageView(this),29,29);face.setImageResource(R.drawable.avatar);
            face.setBackground(shape(WHITE,15));face.setClipToOutline(true);
            gap(top,9);
            TextView name=add(top,single("togata",26,PAPER,true),0,F,1);
            serif(name,true);
            name.setLetterSpacing(-.05f);
            name.setAutoSizeTextTypeUniformWithConfiguration(14,26,1,android.util.TypedValue.COMPLEX_UNIT_SP);
        }else{
            TextView name=add(top,heading(tab==4?"片库":tab==1?"想看":"历史",24),0,F,1);
            name.setSingleLine();
        }
        add(top,tap(icon("search",PAPER,22,"搜索电影"),this::enterSearch),48,48);
        View theme;
        if(width()>=350&&getResources().getConfiguration().fontScale<=1.24f){
            theme=add(top,iconText("appearance","外观",PAPER,13,false,()->Looks.show(this)),68,48);
            pad(theme,7,0,3,0);
        }else theme=add(top,tap(icon("appearance",PAPER,21,"外观"),()->Looks.show(this)),48,48);
        theme.setContentDescription("切换外观，"+design.label);
        theme.setTooltipText("外观");
        add(top,tap(icon("options",PAPER,21,"放映设置"),this::options),48,48);
    }
    String qualityLabel(){
        Quality q=library.quality();
        return q.label+(q!=Quality.AUTO&&!library.fixedQuality()?" 优先":"");
    }
    private void pickQuality(){
        Sheet s=new Sheet(this,"播放画质");
        s.row("按画质找片",library.fixedQuality()?"切换画质":"仅本次",discovery::qualityMenu);
        rule(s.content,20);
        s.body("默认优先 1080p。选择固定画质后，只显示有该画质的影片。");
        for(Quality q:Quality.values()){
            boolean current=library.quality()==q&&(q==Quality.AUTO||library.fixedQuality());
            String label=q==Quality.AUTO?"自动 · 最高可用":q==Quality.QHD?"2K · 1440p":q.label;
            s.row(label,current?"已选":"",()->{
                library.quality(q);qualityChanged();
            });
        }
        rule(s.content,20);
        s.row("1080p 优先",!library.fixedQuality()&&library.quality()==Quality.HD?"默认 · 已选":"默认",()->{
            clearQuality();
        });
        s.show();
    }
    private void qualityChanged(){
        engine.release();
        cancelSearch();
        discovery.resetQualityFilters();
        if(tab==3){
            if(field!=null&&!field.getText().toString().trim().isEmpty())search();
            else drawResults();
        }else show(tab);
    }
    void fixedQuality(Quality grade){
        library.quality(grade);
        qualityChanged();
    }
    void clearQuality(){library.prefs.edit().remove("quality").remove("limit").apply();qualityChanged();}
    void choosePlaybackQuality(){pickQuality();}
    private void options(){
        boolean warm=library.prefs.getBoolean("warm",true),web=selectedCount>0;
        Sheet sheet=new Sheet(this,"放映设置");
        sheet.row("外观",design.label,()->Looks.show(this));
        sheet.row("播放画质",qualityLabel(),this::pickQuality);
        sheet.row("字幕翻译 API","管理配置",()->TranslationSettings.show(this));
        updates.bind(sheet);
        sheet.row("非计费网络预加载和画质抽查",warm?"开":"关",()->{
            library.prefs.edit().putBoolean("warm",!warm).apply();
            if(warm)discovery.cancelSamples();else discovery.sampleSelected();
            scheduleWarm();options();
        });
        sheet.row("选择在线片源",web?selectedCount+" 个已启用":"已关闭",this::chooseSources);
        rule(sheet.content,20);
        sheet.row("来源与授权说明","",()->{
            StringJoiner names=new StringJoiner("、");
            for(int k=0;k<providers.length();k++)names.add(providers.optJSONObject(k).optString("name"));
            for(int i=0;i<availableProviders.length();i++){
                JSONObject rule=availableProviders.optJSONObject(i);
                List<Film> station=stations.get(rule.optString("type"));
                if(station!=null&&!station.isEmpty()&&catalog.contains(station.get(0)))names.add(rule.optString("name"));
            }
            Sheet about=new Sheet(this,"来源与授权");
            about.body("开放短片和经典电影的署名见各片播放页。\n\n当前搜索来源为"+(names.length()==0?"无":names.toString())+"。实时站点会收到片名，已编目站点按本地目录请求影片编号。\n\n已过滤付费、登录、加密及无效播放地址。社区片源的授权状态未逐片核实，请仅观看有权使用的内容。历史与想看只保存在本机。");
            about.row("完整署名","",this::credits);about.show();
        });
        sheet.row("清空播放历史","",()->{
            Sheet confirm=new Sheet(this,"清空播放历史");
            confirm.body("这会同时清除所有续播进度，想看片单会保留。");
            confirm.row("确认清空","",()->{library.clearHistory();engine.release();show(tab);});
            confirm.row("取消","",()->{});confirm.show();
        });sheet.show();
    }
    private void credits(){
        Sheet sheet=new Sheet(this,"影片与开源组件");
        LinearLayout credit=add(sheet.content,pad(col(),20,16,20,20),F,W);
        String attribution=asset("CATALOG-CREDITS.md");
        if(!attribution.isEmpty()){
            ImageView logo=add(credit,new ImageView(this),184,38);
            logo.setScaleType(ImageView.ScaleType.FIT_CENTER);
            logo.setContentDescription("TMDB");
            photo(logo,"images/discover/tmdb.png",600);
            gap(credit,10);
        }
        for(String block:new String[]{attribution,asset("NOTICES.txt"),asset("CREDITS.md"),asset("LICENSE.txt"),"得意黑 Smiley Sans\n\n"+asset("fonts/OFL.txt")}){
            if(block.isEmpty())continue;
            String plain=block.replaceAll("(?m)^#+\\s+","").replaceAll("!\\[[^\\]]*\\]\\([^)]*\\)","");
            TextView paragraph=add(credit,text(plain,14,PAPER,false),F,W);
            paragraph.setLineSpacing(dp(4),1);paragraph.setTextIsSelectable(true);gap(credit,20);
        }
        sheet.show();
    }
    private void scheduleWarm(){ui.removeCallbacks(preload);ui.postDelayed(preload,650);}
    private void selectHighlights(){
        spotlights.clear();
        for(String title:new String[]{"福尔摩斯二世","小城之春","太阳上的 133 天","将军号","马路天使","铁扇公主"})
            for(Film f:catalog)if(f.title.equals(title)&&library.browse(f)){spotlights.add(f);break;}
        for(Film f:catalog){
            if(spotlights.size()>=6)break;
            if(!f.id.equals("recent:world-dominion")&&library.browse(f)&&!spotlights.contains(f))spotlights.add(f);
        }
        if(discovery.enabled()&&!library.fixedQuality()){
            int slot=0;
            for(Film f:discovery.featured){
                if(!discovery.supported(f))continue;
                if(f.backdrop.isEmpty()||f.backdrop.equals(f.poster))continue;
                int at=new int[]{1,2,4,5}[slot];
                if(at<spotlights.size())spotlights.set(at,f);else spotlights.add(f);
                if(++slot==4)break;
            }
        }
        focus=spotlights.isEmpty()?0:Math.floorMod(focus,spotlights.size());
    }
    Map<Film.Recent,List<Film>> recentGroups(){
        Map<Film.Recent,List<Film>> groups=new EnumMap<>(Film.Recent.class);
        for(Film f:catalog){
            Film.Recent group=f.recent();
            if(group!=null&&library.browse(f))groups.computeIfAbsent(group,k->new ArrayList<>()).add(f);
        }
        return groups;
    }
    void filmOptions(String title,List<Film> movies){
        String[] labels=movies.stream().map(f->Film.join(f.title,""+f.year,f.subtitles.isEmpty()?"":"随片字幕")).toArray(String[]::new);
        Sheet.options(this,title,labels,-1,i->open(movies.get(i)));
    }
    private void home(){
        selectHighlights();
        int inset=0;
        FrameLayout outer=add(items,frame(),F,LayoutSpec.hero(width(),height()));
        hero=put(outer,frame(),F,F,MID,inset,0,inset,0);
        hero.setBackground(shape(BLACK,0));hero.setClipToOutline(true);
        if(spotlights.isEmpty()){
            TextView empty=put(hero,pad(text("当前画质暂无影片，点此切换画质",16,WHITE,true),16,0,16,0),F,F,MID);
            empty.setGravity(MID);tap(empty,this::pickQuality);
        }else spotlight();
        List<Film> more=library.list(false).stream().map(library::present).filter(library::visible).filter(f->library.position(f)>0).limit(9).collect(Collectors.toList());
        if(!more.isEmpty())shelf("接着看",more,true);
        recentGroups().forEach((group,films)->shelf(group.title,films,true));
        add(items,pad(iconText("next","BT 大片 · 搜索 4K / 2K 片源",RED,14,true,()->BtPage.show(this,"")),margin(),0,margin(),0),F,48);
        if(discovery.enabled()&&!discovery.featured.isEmpty()){
            List<Film> available=discovery.featured.stream().filter(discovery::supported).filter(discovery::browse).limit(16).collect(Collectors.toList());
            if(!available.isEmpty())shelf("长片选集",available,false);
        }else discovery.homeFeed();
        List<ForeignCatalog.Entry> hd=foreign.select(ForeignCatalog.ALL,false,foreignGrade());
        List<Film> preview=ForeignCatalog.preview(hd.stream().filter(e->e.film.recent()==null).collect(Collectors.toList()));
        if(preview.isEmpty()&&!hd.isEmpty())
            add(items,iconText("next","外网高清 · 筛选 "+hd.size()+" 部",DIM,14,true,this::foreignMenu),F,48);
        else shelf("外网高清",preview,false,iconText("next","筛选 · "+hd.size()+" 部",DIM,13,true,this::foreignMenu));
        List<Film> docs=new ArrayList<>(),chinese=new ArrayList<>(),world=new ArrayList<>();
        for(Film f:catalog)if(library.browse(f)){
            if(f.recent()!=null||preview.contains(f))continue;
            if(f.id.startsWith("world:")){world.add(f);continue;}
            if(f.station()||f.genres.contains("纪录")||f.id.equals("modern:133-days-on-the-sun"))docs.add(f);
            else if(f.title.matches("小城之春|马路天使|铁扇公主|夜半歌声|十字街头|我这一辈子|白毛女|大路|恋爱与义务|红侠|渔光曲"))chinese.add(f);
            else world.add(f);
        }
        docs.sort(Comparator.comparing(f->!f.station()));
        shelf("纪录片",docs,false);
        shelf("华语经典",chinese,true);shelf("世界电影",world,true);
        if(docs.isEmpty()||docs.size()>16)
            add(items,iconText("shuffle","按时长挑片",DIM,14,false,()->new Pick(this).show()),F,48);
        gap(items,24);
    }
    private void step(int direction){
        focus=(focus+direction+spotlights.size())%spotlights.size();spotlight();
        for(int i=0;i<hero.getChildCount();i++){
            View child=hero.getChildAt(i);child.setTranslationX(direction*dp(32));
            child.animate().translationX(0).setDuration(180).start();
        }
    }
    private void spotlight(){
        hero.removeAllViews();Film f=spotlights.get(focus);
        Still bg=put(hero,new Still(this,f.id),F,F,MID);
        bg.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        hero.setFocusable(true);hero.setContentDescription("播放"+f.title+"，左右滑动换片");
        hero.setOnClickListener(v->open(f));
        View shadow=put(hero,new View(this),F,F,MID);
        shadow.setBackground(new GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,new int[]{
            0x00000000,0x04000000,0x25000000,0x9e0c0c0c,
            BLACK}));
        final float[] origin={0,0};
        final boolean[] dragging={false};
        hero.setOnTouchListener((v,e)->{
            int action=e.getActionMasked();
            if(action==MotionEvent.ACTION_DOWN){
                origin[0]=e.getX();origin[1]=e.getY();dragging[0]=false;
                for(int i=0;i<hero.getChildCount();i++){
                    View child=hero.getChildAt(i);
                    child.animate().cancel();child.setTranslationX(0);
                }
                bg.setAlpha(1f);
            }else if(action==MotionEvent.ACTION_MOVE){
                float dx=e.getX()-origin[0],dy=e.getY()-origin[1];
                if(!dragging[0]&&NavigationMotion.swipe(dx,dy,ViewConfiguration.get(this).getScaledTouchSlop())!=0){
                    dragging[0]=true;
                    ViewParent parent=v.getParent();
                    if(parent!=null)parent.requestDisallowInterceptTouchEvent(true);
                }
                if(dragging[0]){
                    float offset=Math.max(-dp(64),Math.min(dp(64),dx*.5f));
                    for(int i=0;i<hero.getChildCount();i++)hero.getChildAt(i).setTranslationX(offset);
                }
            }else if(action==MotionEvent.ACTION_UP||action==MotionEvent.ACTION_CANCEL){
                float dx=e.getX()-origin[0],dy=e.getY()-origin[1];
                int direction=action==MotionEvent.ACTION_UP?NavigationMotion.swipe(dx,dy,dp(34)):0;
                ViewParent parent=v.getParent();
                if(parent!=null)parent.requestDisallowInterceptTouchEvent(false);
                if(direction!=0)step(direction);
                else {
                    for(int i=0;i<hero.getChildCount();i++)hero.getChildAt(i).animate().translationX(0).setDuration(160).start();
                    if(action==MotionEvent.ACTION_UP&&!dragging[0]&&Math.abs(dy)<dp(34))v.performClick();
                }
            }
            return true;
        });
        int inset=margin();
        LinearLayout info=put(hero,col(),F,W,BOTTOM,inset,0,inset,9);
        if(posterAllowed(f,f.backdrop))photo(bg,f.backdrop,1280);
        bg.setAlpha(.46f);bg.animate().alpha(1).setDuration(200).start();
        qualityBadges(hero,f);
        if(!f.alt.isEmpty()&&!f.alt.equals(f.title)&&height()>=610){
            TextView alt=add(info,single(f.alt,15,0xffede9e2,false),F,W);
            original(alt,13);gap(info,3);
        }
        TextView title=add(info,heading(f.title,35),F,48);
        title.setTextColor(WHITE);title.setSingleLine();
        title.setAutoSizeTextTypeUniformWithConfiguration(18,34,1,android.util.TypedValue.COMPLEX_UNIT_SP);
        title.setEllipsize(android.text.TextUtils.TruncateAt.END);
        title.setShadowLayer(dp(6),0,dp(1),0x86070a0b);
        String metadata=Film.join(""+f.year,f.seconds<=0?"":Math.round(f.seconds/60f)+" 分钟",f.badge().equals("离线")?"离线":"",f.genres);
        LinearLayout summary=add(info,row(),F,48);
        add(summary,single(metadata,13,0xffeeeae5,false),0,F,1);
        gap(summary,6);
        TextView quality=add(summary,iconText("down",library.fixedQuality()?"只看 "+library.quality().label:"画质 "+library.quality().label,WHITE,13,true,this::pickQuality),102,48);
        quality.setContentDescription("播放画质，"+qualityLabel());
        quality.setTooltipText("选择播放画质");Transport.fit(quality,10,13);
        gap(info,4);
        LinearLayout actions=add(info,row(),F,48);
        TextView play=add(actions,button("play",library.position(f)>0?"继续":"播放",
                BLACK,WHITE,()->open(f)),W,48);
        play.setMinWidth(dp(95));play.setMaxWidth(dp(width()<350?104:126));
        gap(actions,6);add(actions,favorite(f,true),48,48);
        add(actions,new Space(this),0,1,1);
        TextView count=add(actions,figure(single(String.format(Locale.ROOT,"%02d / %02d",focus+1,spotlights.size()),12,WHITE,false)),W,F);
        if(width()<320||width()<410&&getResources().getConfiguration().fontScale>1.23f)count.setVisibility(View.GONE);
        add(actions,tap(icon("next",WHITE,20,"下一部"),()->step(1)),48,48);
        scheduleWarm();
    }
    ImageView favorite(Film f,boolean overlay){
        ImageView v=icon("saved",PAPER,22,"想看");
        setFavorite(v,f,overlay);
        return tap(v,()->{
            library.toggle(f);setFavorite(v,f,overlay);
            if(tab==1&&page==null)show(1);
        });
    }
    private void setFavorite(ImageView t,Film f,boolean overlay){
        boolean saved=library.saved(f);
        int selected=overlay&&design.light()?WHITE:RED;
        t.setImageDrawable(new Glyph(saved?"kept":"saved",saved?selected:overlay?WHITE:PAPER,dp(22)));
        t.setSelected(saved);t.setContentDescription((saved?"移出想看，":"加入想看，")+f.title);
        t.setTooltipText(saved?"移出想看":"加入想看");
    }
    void mark(Film f){
        library.toggle(f);notice(library.saved(f)?"已加入想看":"已移出想看");if(tab==1)show(1);
    }
    void posterTile(LinearLayout row,Film f,int w,int h,boolean wide){
        LinearLayout card=add(row,tap(col(),()->open(f)),w,W);
        FrameLayout pic=add(card,frame(),F,h);
        if(!wide||!posterAllowed(f,f.backdrop))put(pic,poster(f),F,F,MID);
        else {put(pic,picture(f.backdrop,530,design.radius),F,F,MID);qualityBadges(pic,f);}
        card.setOnLongClickListener(v->{mark(f);return true;});
        long pos=library.position(f);
        if(pos>0&&f.seconds>0){
            View mark=put(pic,new View(this),Math.max(1,(int)Math.min(w,pos*w/(f.seconds*1000L))),2,LEFT|BOTTOM);
            mark.setBackgroundColor(RED);
        }
        gap(card,9);add(card,display(single(f.title,15,PAPER,true)),F,W);
        String badge=f.badge();
        String label=pos>0?time(pos):badge.equals("离线")?"离线":"";
        String meta=Film.join(""+f.year,label,f.soundHint());
        gap(card,4);add(card,figure(single(meta,12,DIM,false)),F,W);
        card.setContentDescription(Film.join(f.title,meta,"播放"));
    }
    private Quality foreignGrade(){return library.fixedQuality()?library.quality():Quality.AUTO;}
    void foreignMenu(){
        Sheet sheet=new Sheet(this,"外网高清");
        Quality fixed=foreignGrade();
        List<String> sites=new ArrayList<>();sites.add(ForeignCatalog.ALL);
        for(ForeignCatalog.Entry e:foreign.entries)
            if((fixed==Quality.AUTO||fixed.grade==e.grade)&&!sites.contains(e.site))sites.add(e.site);
        List<ForeignCatalog.Entry> films=new ArrayList<>();
        LinearLayout bar=add(sheet.content,pad(row(),16,0,12,0),F,48);
        TextView site=add(bar,iconText("down",ForeignCatalog.ALL,RED,15,true,()->{}),0,48,1);
        CheckBox cc=add(bar,new CheckBox(this),W,48);
        cc.setText("只看带字幕");cc.setTextColor(PAPER);cc.setTextSize(14);
        cc.setButtonTintList(android.content.res.ColorStateList.valueOf(RED));
        TextView status=add(sheet.content,pad(text("",13,DIM,false),20,6,20,8),F,W);
        ListView list=add(sheet.content,new ListView(this),F,Math.max(96,Math.min(540,height()-240)));
        BaseAdapter adapter=new BaseAdapter(){
            public int getCount(){return films.size();}
            public Film getItem(int i){return films.get(i).film;}
            public long getItemId(int i){return i;}
            public View getView(int i,View old,ViewGroup parent){
                TextView row=old instanceof TextView?(TextView)old:pad(text("",15,PAPER,false),20,12,20,12);
                row.setText(films.get(i).label());row.setLineSpacing(dp(4),1);
                return row;
            }
        };
        list.setAdapter(adapter);
        list.setOnItemClickListener((v,item,i,id)->{
            if(i<0||i>=films.size())return;
            sheet.dismiss();open(films.get(i).film);
        });
        Runnable update=()->{
            films.clear();films.addAll(foreign.select(site.getText().toString(),cc.isChecked(),fixed));
            status.setText(Film.join(films.size()+" 部",fixed==Quality.AUTO?"720p 及以上":fixed.label,
                films.isEmpty()?"请调整筛选":"按视频站点分类"));
            adapter.notifyDataSetChanged();list.setSelection(0);
        };
        site.setOnClickListener(v->choices("视频站点",sites.toArray(new String[0]),sites.indexOf(site.getText().toString()),
            i->{site.setText(sites.get(i));update.run();}));
        cc.setOnCheckedChangeListener((b,on)->update.run());
        update.run();sheet.present(sheet.content);
    }
    private void shelf(String name,List<Film> movies,boolean wide){
        shelf(name,movies,wide,null);
    }
    private void shelf(String name,List<Film> movies,boolean wide,TextView filter){
        if(movies.isEmpty())return;
        int edge=margin();
        gap(items,22);
        LinearLayout title=add(items,pad(row(),edge,0,edge,0),F,W);
        title.setMinimumHeight(dp(48));
        boolean hot=!wide&&movies.get(0).pending();
        add(title,heading(name,19),W,W);
        add(title,new Space(this),0,1,1);
        if(filter!=null)add(title,filter,W,48);
        else if(hot){
            add(title,iconText("next","全部",DIM,13,true,()->{
                discovery.genre="精选";discovery.number=1;discovery.region=discovery.decade="";show(4);
            }),W,48);
        }else if(movies.size()>16){
            add(title,iconText("next","全部 · "+movies.size()+" 部",DIM,13,true,()->filmOptions(name,movies)),W,48);
        }else if(!wide)add(title,iconText("shuffle","按时长挑片",DIM,13,false,()->new Pick(this).show()),W,48);
        gap(items,5);
        HorizontalScrollView scroll=add(items,new HorizontalScrollView(this),F,W);
        scroll.setHorizontalScrollBarEnabled(false);
        LinearLayout strip=pad(row(),edge,0,6,4);scroll.addView(strip,new HorizontalScrollView.LayoutParams(W,W));
        int w=LayoutSpec.shelfWidth(width(),wide),h=wide?w*10/16:Math.round(w*1.45f);
        for(Film f:movies.subList(0,Math.min(16,movies.size()))){posterTile(strip,f,w,h,wide);gap(strip,LayoutSpec.gutter(width()));}
    }
    boolean posterAllowed(Film f,String path){
        if(path==null||path.isEmpty())return false;
        if(path.startsWith("images/"))return true;
        if(f.station()){
            Film local=library.present(f);
            return !local.sources.isEmpty()&&(path.equals(local.poster)||path.equals(local.backdrop));
        }
        if(!discovery.enabled())return false;
        String provider=f.data.optString("posterProvider");
        if(!provider.isEmpty()&&!provider.equals("catalog")){
            for(int i=0;i<providers.length();i++){
                JSONObject rule=providers.optJSONObject(i);
                if(rule!=null&&provider.equals(rule.optString("url")))return true;
            }
            return false;
        }
        if(f.online()||provider.equals("catalog")){
            Film known=discovery.curated.map.get(f.key());
            return known!=null&&(path.equals(known.poster)||path.equals(known.backdrop));
        }
        return true;
    }
    FrameLayout poster(Film f){
        FrameLayout box=frame();box.setBackground(shape(SURFACE,design.radius));box.setClipToOutline(true);
        TextView fallback=put(box,pad(display(text(f.title,15,DIM,true)),8,0,8,0),F,W,MID);
        fallback.setMaxLines(3);fallback.setGravity(MID);
        if(posterAllowed(f,f.poster)){
            ImageView im=put(box,new ImageView(this),F,F,MID);
            im.setScaleType(ImageView.ScaleType.CENTER_CROP);photo(im,f.poster,480);
        }
        qualityBadges(box,f);
        return box;
    }
    void qualityBadges(FrameLayout box,Film film){
        List<Integer> grades=discovery.measurements.available(library.present(film),System.currentTimeMillis());
        Set<Integer> bt=new HashSet<>();
        for(BtVerified.Record r:btVerified.forFilm(film,null)){
            int value=Quality.grade(r.width,r.height);bt.add(value);
            if(!grades.contains(value))grades.add(value);
        }
        grades.sort(Collections.reverseOrder());
        if(grades.isEmpty())return;
        GradeBadges badges=put(box,new GradeBadges(),W,W,TOP|LEFT,6,6,6,0);
        badges.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_YES);
        List<String> labels=new ArrayList<>();
        for(int value:grades){
            String label=Quality.gradeLabel(value)+(bt.contains(value)?" · BT":"");labels.add(label);
            boolean active=library.fixedQuality()&&library.quality().grade==value;
            TextView badge=pad(single(label,10,WHITE,true),4,1,4,1);
            badge.setBackground(shape(active?RED:0xc9000000,5));badges.addView(badge);
        }
        badges.setContentDescription("可用画质 "+String.join("、",labels)+"，BT 支持边下边播");
    }
    private final class GradeBadges extends ViewGroup {
        GradeBadges(){super(MainActivity.this);}
        @Override protected void onMeasure(int widthSpec,int heightSpec){
            int available=MeasureSpec.getSize(widthSpec),x=0,y=0,line=0,used=0,gap=dp(2);
            for(int i=0;i<getChildCount();i++){
                View child=getChildAt(i);
                child.measure(MeasureSpec.makeMeasureSpec(available,MeasureSpec.AT_MOST),MeasureSpec.makeMeasureSpec(0,MeasureSpec.UNSPECIFIED));
                int w=child.getMeasuredWidth(),h=child.getMeasuredHeight();
                if(x>0&&x+w>available){y+=line+gap;x=0;line=0;}
                used=Math.max(used,x+w);x+=w+gap;line=Math.max(line,h);
            }
            setMeasuredDimension(resolveSize(used,widthSpec),resolveSize(y+line,heightSpec));
        }
        @Override protected void onLayout(boolean changed,int left,int top,int right,int bottom){
            int x=0,y=0,line=0,gap=dp(2),available=right-left;
            for(int i=0;i<getChildCount();i++){
                View child=getChildAt(i);int w=child.getMeasuredWidth(),h=child.getMeasuredHeight();
                if(x>0&&x+w>available){y+=line+gap;x=0;line=0;}
                child.layout(x,y,x+w,y+h);x+=w+gap;line=Math.max(line,h);
            }
        }
    }
    private void collection(){
        List<Film> list=library.list(tab==1).stream().map(library::present).filter(library::visible).collect(Collectors.toList());
        int inset=margin();
        if(list.isEmpty()){
            gap(items,Math.min(98,height()/9));
            TextView title=add(items,pad(heading(library.fixedQuality()?"当前画质没有影片":tab==1?"还没有想看的电影":"还没有播放记录",22),inset,0,inset,0),F,W);
            add(items,pad(text(tab==1?"长按海报，把电影留到下次。":"看过的电影和进度会留在这里。",15,DIM,false),inset,12,inset,16),F,W);
            LinearLayout actions=add(items,pad(row(),inset,0,inset,0),F,W);
            add(actions,iconText("next","去找电影",RED,15,true,this::enterSearch),W,48);
            if(library.fixedQuality())add(actions,iconText("down","切换画质",RED,15,true,this::pickQuality),W,48);
            return;
        }
        add(items,pad(figure(single(list.size()+" 部电影",14,DIM,false)),inset,4,inset,16),F,W);
        for(Film f:list)resultRow(f);
    }
    private void resultRow(Film f){
        int inset=margin();
        LinearLayout outer=add(items,pad(row(),inset,9,inset,9),F,W);
        LinearLayout cell=add(outer,tap(row(),()->open(f)),F,W);
        int image=width()<350?64:75;
        FrameLayout cover=add(cell,poster(f),image,Math.round(image*1.4f));
        long pos=library.position(f);
        if(pos>0&&f.seconds>0)put(cover,new View(this),Math.max(1,(int)Math.min(image,pos*image/(1000L*f.seconds))),2,LEFT|BOTTOM).setBackgroundColor(RED);
        gap(cell,14);
        LinearLayout meta=add(cell,col(),0,W,1);
        add(meta,display(single(f.title,18,PAPER,true)),F,W);gap(meta,6);
        add(meta,single(f.meta(),13,DIM,false),F,W);
        if(!f.director.isEmpty()){gap(meta,4);add(meta,single(f.director,12,DIM,false),F,W);}
        gap(meta,6);
        String detail=pos>0?"续播至 "+time(pos):f.pending()?"点开检查片源":
            Film.join(f.soundHint(),f.sources.size()+" 路",f.subtitles.isEmpty()?"":f.subtitles.stream().anyMatch(s->Captions.rank(s.label+" "+s.data.optString("language"))<2)?"中文字幕":"CC");
        add(meta,figure(single(detail,12,pos>0?RED:DIM,false)),F,W);
        add(cell,favorite(f,false),48,48);
        cell.setOnLongClickListener(v->{mark(f);if(tab!=1){if(tab==3)drawResults();else show(tab);}return true;});
    }
    private void searchBar(LinearLayout layout){
        LinearLayout bar=add(layout,pad(row(),2,8,4,8),F,W);
        add(bar,tap(icon("back",PAPER,22,"返回"),()->show(from)),48,48);
        LinearLayout pill=add(bar,pad(row(),4,0,2,0),0,touch(17),1);
        field=add(pill,new EditText(this),0,F,1);field.setSingleLine();field.setTextColor(PAPER);field.setTextSize(17);
        field.setHint("片名、导演或年份");field.setHintTextColor(DIM);field.setBackground(null);field.setPadding(0,0,0,0);
        field.setContentDescription("搜索电影");
        field.setFilters(new InputFilter[]{new InputFilter.LengthFilter(100)});
        field.setImeOptions(EditorInfo.IME_ACTION_SEARCH);field.setText(query);field.setSelection(field.length());
        field.addTextChangedListener(new android.text.TextWatcher(){
            public void beforeTextChanged(CharSequence s,int start,int count,int after){}
            public void onTextChanged(CharSequence s,int start,int before,int count){}
            public void afterTextChanged(android.text.Editable typed){
                if(tab==3){cancelSearch();ui.postDelayed(suggest,140);}
            }
        });
        field.setOnEditorActionListener((v,id,e)->{if(e==null||e.getAction()==KeyEvent.ACTION_DOWN&&e.getRepeatCount()==0)search();return true;});
        add(pill,tap(icon("exit",DIM,17,"清空"),()->{field.setText("");query="";cancelSearch();drawResults();keyboard(true);}),48,F);
        TextView submit=add(bar,tap(single("搜索",16,RED,true),this::search),61,48);submit.setGravity(MID);
        rule(layout,margin());
    }
    void search(){
        String q=field.getText().toString().trim();
        if(Film.norm(q).isEmpty()){notice("输入电影名称");return;}
        if(!MovieQuery.safe(q)){cancelSearch();suggest.run();notice("请只输入片名、导演或年份");return;}
        keyboard(false);cancelSearch();query=q;drafting=searchPaused=false;MovieQuery terms=new MovieQuery(q);
        done=failed=0;online=library.prefs.getBoolean("online",true)?providers.length():0;
        results.clear();body.scrollTo(0,0);
        for(Film f:catalog)if(terms.matches(f)&&library.browse(f))results.put(f.key(),f);
        if(online>0)for(Film f:discovery.featured)
            if(discovery.supported(f)&&terms.matches(f)&&f.exact(terms.norm)&&discovery.browse(f))results.putIfAbsent(f.key(),f);
        if(online>0)for(Film f:localIndexHits(q,24))if(discovery.browse(f))results.putIfAbsent(f.key(),f);
        final String lookup=discovery.queryTitle(terms,q);
        final Quality wanted=library.quality();
        drawResults();
        int token=request;
        for(int i=0;i<online;i++){
            JSONObject endpoint=providers.optJSONObject(i);
            jobs.add(searches.submit(()->{
                if(token!=request||Thread.currentThread().isInterrupted())return;
                try{
                    new Find(endpoint,lookup,wanted).search(f->ui.post(()->{
                        if(token!=request)return;
                        discovery.measured(f);results.merge(f.key(),f,Film::merge);engine.addVerified(f);queueRefresh();
                    }));
                }catch(Exception error){ui.post(()->{if(token==request)failed++;});}
                finally{ui.post(()->{if(token==request){done++;queueRefresh();}});}
            }));
        }
    }
    void queueRefresh(){ui.removeCallbacks(refresh);ui.postDelayed(refresh,110);}
    void drawResults(){
        items.removeAllViews();
        status=add(items,pad(text("",13,DIM,false),17,11,17,12),F,W);
        add(items,pad(iconText("next","选择在线片源",PAPER,14,false,this::chooseSources),margin(),0,margin(),0),F,48);
        add(items,pad(iconText("next","BT 大片 · 搜索 4K / 2K 片源",RED,14,true,()->BtPage.show(this,query)),margin(),0,margin(),0),F,48);
        if(query.isEmpty()){
            status.setText("从这些电影开始");
            List<Film> picks=new ArrayList<>();
            if(discovery.enabled())picks.addAll(discovery.featured.stream().filter(discovery::supported).filter(discovery::browse).limit(3).collect(Collectors.toList()));
            for(String name:new String[]{"小城之春","福尔摩斯二世","太阳上的 133 天","马路天使","将军号","铁扇公主"})
                for(Film f:catalog)if(f.title.equals(name)&&library.browse(f))picks.add(f);
            int cols=Math.min(5,LayoutSpec.columns(width())),limit=Math.min(picks.size(),cols*2);
            int gap=LayoutSpec.gutter(width()),w=Math.min(160,(width()-2*margin()-(cols-1)*gap-2)/cols);
            LinearLayout strip=null;
            for(int i=0;i<limit;i++){
                if(i%cols==0)strip=add(items,pad(row(),margin(),0,margin(),17),F,W);else gap(strip,gap);
                Film f=picks.get(i);
                LinearLayout choice=add(strip,tap(col(),()->{field.setText(f.title);field.setSelection(field.length());search();}),w,W);
                add(choice,poster(f),F,Math.round(w*1.4f));gap(choice,7);add(choice,display(single(f.title,15,PAPER,false)),F,W);
                choice.setContentDescription("搜索"+f.title);
            }
            add(items,pad(text(discovery.enabled()?"搜索会查询已选站点。":"目前搜索已启用的本地影片目录。",13,DIM,false),margin(),6,margin(),22),F,W);
            return;
        }
        MovieQuery terms=new MovieQuery(query);
        String note=searchPaused?"搜索已暂停，点搜索重试":online==0?"随附片库":done<online?"正在检查线路  "+done+" / "+online:failed>0?failed+" 个站点未响应":"已查 "+done+" 个站点";
        long visibleCount=results.values().stream().filter(discovery::browse).count();
        status.setText(drafting?(discovery.enabled()?"本地匹配  ·  点搜索查更多电影":"本地匹配"):Film.join(visibleCount+" 部",note));
        if(done<online){
            ProgressBar progress=add(items,new ProgressBar(this,null,android.R.attr.progressBarStyleHorizontal),F,3);
            progress.setIndeterminate(true);progress.setIndeterminateTintList(android.content.res.ColorStateList.valueOf(RED));
        }
        List<Film> films=results.values().stream().filter(discovery::browse).collect(Collectors.toList());
        films.sort(Comparator.comparingInt(terms::rank).thenComparingInt(f->-f.sources.size()).thenComparingInt(f->-f.year));
        for(Film f:films)resultRow(f);
        if(done==online&&films.isEmpty()&&!drafting&&!searchPaused){
            add(items,pad(text(library.fixedQuality()?"没有找到当前画质的电影。试试其他画质或完整片名。":"没有找到可以播放的电影。试试完整片名，或稍后再搜。",15,PAPER,false),17,16,17,15),F,W);
            if(library.fixedQuality())add(items,pad(iconText("down","切换画质",RED,15,true,this::pickQuality),17,0,17,0),W,48);
        }
    }
    void openBt(BtCatalog.Entry entry,String magnet){
        if(!foreground||isDestroyed())return;
        try{
            // Only the in-memory player gets the magnet. History reopens the catalogue.
            JSONObject row=new JSONObject().put("id","btplay:"+entry.imdb+":"+entry.year)
                .put("title",entry.title).put("originalTitle",entry.original).put("year",entry.year)
                .put("pending",true).put("durationSeconds",entry.minutes*60)
                .put("sources",new JSONArray().put(new JSONObject().put("url","bt:///video")
                    .put("label","BT · "+entry.provider)));
            if(page!=null){page.unmount();page=null;}
            discovery.cancelSamples();discovery.cancel();keyboard(false);ui.removeCallbacks(preload);
            content.setVisibility(View.INVISIBLE);appearance(design);root.setBackgroundColor(BG);
            page=new PlayerPage(this,new Film(row));page.mount(Quality.AUTO,magnet);
        }catch(org.json.JSONException error){notice("BT 影片信息无效");}
    }
    void open(Film f){open(f,null);}
    void open(Film f,Quality once){
        if(page!=null||!foreground||f==null)return;
        Quality strict=once!=null?once:library.fixedQuality()?library.quality():null;
        if(f.id.startsWith("btplay:")){BtPage.forFilm(this,f);return;}
        List<BtVerified.Record> bt=btVerified.forFilm(f,strict);
        if(!bt.isEmpty()){
            boolean ordinary=strict==null?!f.id.startsWith("btverified:"):
                discovery.measurements.size(f,strict)!=null || f.sources.stream().anyMatch(s->strict.listed(f,s));
            if(!ordinary && bt.size()==1){BtPage.resolveVerified(this,bt.get(0));return;}
            Sheet sheet=new Sheet(this,f.title);
            sheet.body("BT 版本已验证尺寸和片长。解析时重新核对资源，可在应用内边下边播。");
            if(ordinary)sheet.row("播放已有线路","",()->openOriginal(f,once));
            for(BtVerified.Record record:bt)
                sheet.row("BT "+BtCatalog.pretty(record.grade),record.width+"×"+record.height+" · "+record.source.provider,
                    ()->BtPage.resolveVerified(this,record));
            sheet.show();return;
        }
        openOriginal(f,once);
    }
    private void openOriginal(Film f,Quality once){
        if(page!=null||!foreground||f==null)return;
        discovery.cancelSamples();
        Quality strict=once!=null?once:library.fixedQuality()?library.quality():null;
        if(strict!=null&&discovery.measurements.size(f,strict)!=null){
            keyboard(false);ui.removeCallbacks(preload);
            discovery.resolve(f,strict);return;
        }
        if(once!=null&&(!catalog.contains(f)&&f!=discovery.best||f.sources.stream().noneMatch(s->once.listed(f,s)))){
            notice("这部影片暂时没有 "+once.label+" 的同版线路");return;
        }
        keyboard(false);ui.removeCallbacks(preload);
        Routes routes=Routes.choose(catalog,f,discovery.enabled(),System.currentTimeMillis());
        if(routes.playable==null){
            if(routes.lookup!=null)discovery.resolve(routes.lookup);
            else notice(discovery.enabled()?"缺少可信片名或年份，请重新搜索":"请在放映设置中开启社区搜索");
            return;
        }
        if(routes.playable.sources.isEmpty()){notice("未找到可用线路");return;}
        content.setVisibility(View.INVISIBLE);appearance(design);root.setBackgroundColor(BG);
        page=new PlayerPage(this,routes.playable);page.mount(once);
        if(routes.lookup!=null)discovery.supplement(routes.lookup);
    }
    void closePlayer(){
        if(page==null)return;
        discovery.cancel();page.unmount();page=null;appearance(design);root.setBackgroundColor(BG);
        content.setVisibility(View.VISIBLE);root.requestApplyInsets();
        if(tab==3){drawResults();return;}
        int y=body.getScrollY();show(tab);ScrollView target=body;target.post(()->target.scrollTo(0,y));
    }
    @Override public void onBackPressed(){
        if(discovery.curtain!=null)discovery.cancel();
        else if(page!=null){if(page.full)page.toggleFullscreen();else closePlayer();}
        else if(tab==4&&btLibrary&&btLibrarySearch!=null&&btLibrarySearch.getVisibility()==View.VISIBLE){
            btLibrarySearch.setText("");btLibrarySearch.clearFocus();
            InputMethodManager ime=getSystemService(InputMethodManager.class);
            if(ime!=null)ime.hideSoftInputFromWindow(btLibrarySearch.getWindowToken(),0);
            btLibrarySearch.setVisibility(View.GONE);
        }
        else if(tab==3)show(from);else if(tab!=0)show(0);else super.onBackPressed();
    }
    @Override public void onConfigurationChanged(Configuration c){
        super.onConfigurationChanged(c);
        if(discovery.curtain!=null)return;
        if(page!=null)page.resize(c.orientation==Configuration.ORIENTATION_LANDSCAPE);
        else {String typed=tab==3?field.getText().toString():null;show(tab);if(typed!=null&&!typed.equals(query))field.setText(typed);}
    }
    @Override protected void onActivityResult(int code,int status,android.content.Intent data){
        super.onActivityResult(code,status,data);
        if(page!=null&&code==FrameShot.SAVE){page.shot.result(status==RESULT_OK&&data!=null?data.getData():null);return;}
        if(status==RESULT_OK&&data!=null&&page!=null&&code==SubtitleMenu.FILE_TRACK)
            page.subtitleMenu.imported(data.getData());
    }
    @Override protected void onResume(){
        Net.resume();super.onResume();foreground=true;
        if(page!=null){engine.paused=false;ui.removeCallbacks(page.tick);ui.post(page.tick);}
        else if(tab==4&&discovery.needsReload())show(4);
        else if(tab==3){
            if(field!=null&&!field.getText().toString().trim().equals(query))suggest.run();
            else drawResults();
        }else if(tab==0)scheduleWarm();
    }
    @Override protected void onPause(){
        foreground=false;updates.stop();ui.removeCallbacks(preload);discovery.cancelSamples();
        if(tab==3&&!drafting&&done<online){searchPaused=true;done=online;}
        cancelSearch();discovery.cancel();discovery.leaveList();
        if(page!=null){ui.removeCallbacks(page.tick);page.endGesture();page.subtitleMenu.cancelImport();engine.suspend();}else engine.release();
        Net.pause();
        super.onPause();
    }
    @Override protected void onDestroy(){updates.close();if(page!=null)page.shot.dispose();cancelSearch();discovery.cancelSamples();discovery.cancel();discovery.lists.shutdownNow();searches.shutdownNow();engine.release();engine.fetch.shutdownNow();super.onDestroy();}
}
