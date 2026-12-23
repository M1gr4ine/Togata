package app.togata;

import android.content.*;
import android.net.Uri;
import android.text.*;
import android.view.*;
import android.widget.*;
import java.util.*;
import static app.togata.Style.*;

/** Optional P2P index. Links are resolved only after the user selects an item. */
final class BtPage {
    static void show(MainActivity a,String initial){show(a,initial,null);}
    static void forFilm(MainActivity a,Film film){show(a,"",film);}
    private static void show(MainActivity a,String initial,Film film){
        Sheet sheet=new Sheet(a,"BT 大片");
        build(a,sheet.content,initial,film,sheet);
        sheet.present(sheet.content);
    }
    static LinearLayout library(MainActivity a){
        LinearLayout content=a.col();build(a,content,"",null,null);return content;
    }
    private static void build(MainActivity a,LinearLayout content,String initial,Film film,Sheet parent){
        boolean embedded=parent==null;
        List<BtCatalog.Entry> all=new ArrayList<>(),chronological=new ArrayList<>(),suggested=new ArrayList<>();
        Map<BtCatalog.Entry,Film> artwork=new IdentityHashMap<>();
        Map<BtCatalog.Entry,BtCatalog.Tags> tags=new IdentityHashMap<>();
        List<Film> tagFilms=new ArrayList<>(a.catalog);tagFilms.addAll(a.discovery.featured);
        List<Film> posterFilms=new ArrayList<>();
        for(Film f:a.catalog)if(a.posterAllowed(f,f.poster))posterFilms.add(f);
        for(Film f:a.discovery.featured)if(a.posterAllowed(f,f.poster))posterFilms.add(f);
        EditText field=a.add(content,a.pad(new EditText(a),20,2,20,2),F,48);
        field.setSingleLine();field.setTextColor(a.PAPER);field.setHintTextColor(a.DIM);field.setTextSize(16);
        field.setHint("搜片名、年份、IMDb 或「升级」");
        if(embedded){field.setVisibility(View.GONE);a.registerBtSearch(field);}
        HorizontalScrollView filterScroll=new HorizontalScrollView(a);
        filterScroll.setHorizontalScrollBarEnabled(false);
        LinearLayout filters=a.pad(a.row(),12,0,12,0);
        filterScroll.addView(filters);if(!embedded)a.add(content,filterScroll,F,48);
        String[] selected={""},region={""},decade={""},genre={""};
        boolean[] recent={false},newest={false},loaded={false},sameFilm={film!=null},russian={false},upgrade={false};
        Runnable[] typeAction={()->{}},filterAction={()->{}};
        LinearLayout common=embedded?a.libraryFilterBar(content,"全部类型",false,()->typeAction[0].run(),()->filterAction[0].run()):null;
        TextView commonType=common==null?null:(TextView)common.getChildAt(0);
        TextView commonFilter=common==null?null:(TextView)common.getChildAt(2);
        if(film!=null){
            TextView scope=a.add(content,a.pad(a.text("同片候选  ·  切换到完整搜索",14,a.RED,true),20,0,20,0),F,40);
            a.tap(scope,()->{sameFilm[0]=!sameFilm[0];scope.setText(sameFilm[0]?"同片候选  ·  切换到完整搜索":"完整搜索  ·  返回同片候选");
                field.setText(field.getText().toString());});
        }
        LinearLayout toolbar=a.add(content,a.pad(a.row(),20,0,16,0),F,44);
        TextView status=a.add(toolbar,a.text("",13,a.DIM,false),0,W,1);
        TextView layout=a.add(toolbar,a.pad(a.text("列表",14,a.RED,true),8,0,8,0),W,44);
        int resultHeight=Math.max(120,Math.min(500,a.height()-300));
        FrameLayout results=a.add(content,a.frame(),F,resultHeight);
        ListView list=a.put(results,new ListView(a),F,F,MID);
        GridView grid=a.put(results,new GridView(a),F,F,MID);
        int usableWidth=embedded?a.width():Math.min(554,a.width());
        int columns=Math.max(2,Math.min(4,(usableWidth-24)/115));
        grid.setNumColumns(columns);grid.setStretchMode(GridView.STRETCH_COLUMN_WIDTH);
        grid.setVerticalSpacing(a.dp(4));grid.setClipToPadding(false);
        list.setVisibility(View.GONE);
        View.OnTouchListener nestedScroll=(view,event)->{
            if(embedded && view.getParent()!=null){
                int action=event.getActionMasked();
                if(action==MotionEvent.ACTION_DOWN)view.getParent().requestDisallowInterceptTouchEvent(true);
                else if(action==MotionEvent.ACTION_UP||action==MotionEvent.ACTION_CANCEL)
                    view.getParent().requestDisallowInterceptTouchEvent(false);
            }
            return false;
        };
        list.setOnTouchListener(nestedScroll);grid.setOnTouchListener(nestedScroll);
        List<BtCatalog.Entry> visible=new ArrayList<>();
        BaseAdapter adapter=new BaseAdapter(){
            public int getCount(){return visible.size();}
            public BtCatalog.Entry getItem(int i){return visible.get(i);}
            public long getItemId(int i){return i;}
            public View getView(int i,View old,ViewGroup parent){
                LinearLayout row;
                if(old instanceof LinearLayout)row=(LinearLayout)old;
                else{
                    row=a.pad(a.col(),20,10,20,10);
                    a.add(row,a.text("",15,a.PAPER,true),F,W);
                    a.add(row,a.text("",13,a.DIM,false),F,W);
                }
                BtCatalog.Entry e=getItem(i);
                ((TextView)row.getChildAt(0)).setText(e.title+"  ·  "+e.year);
                List<String> available=new ArrayList<>();
                for(String q:BtCatalog.TIERS)if(e.has(q))available.add(BtCatalog.pretty(q));
                TextView detail=(TextView)row.getChildAt(1);
                detail.setText((e.title.equals(e.original)?"":e.original+"  ·  ")+String.join(" / ",available)+
                    "  ·  "+e.provider+(e.minutes>0?"  ·  "+e.minutes+" 分":"")+(e.prior>0?"  ·  原 "+e.prior+"p":""));
                detail.setPadding(0,a.dp(5),0,0);return row;
            }
        };
        list.setAdapter(adapter);
        BaseAdapter posters=new BaseAdapter(){
            public int getCount(){return visible.size();}
            public BtCatalog.Entry getItem(int i){return visible.get(i);}
            public long getItemId(int i){return i;}
            public View getView(int i,View old,ViewGroup parent){
                BtCatalog.Entry e=getItem(i);
                LinearLayout cell=a.pad(a.col(),6,6,6,8);
                int coverWidth=Math.max(80,(usableWidth-12)/columns-12);
                FrameLayout cover=a.add(cell,a.frame(),F,Math.round(coverWidth*1.4f));
                cover.setBackground(a.shape(a.SURFACE,a.design.radius));cover.setClipToOutline(true);
                TextView fallback=a.put(cover,a.pad(a.text(e.title,14,a.DIM,true),8,0,8,0),F,W,MID);
                fallback.setGravity(MID);fallback.setMaxLines(3);
                Film art=artwork.get(e);
                if(art!=null&&!a.posterAllowed(art,art.poster))art=null;
                if(art!=null){
                    ImageView image=a.put(cover,new ImageView(a),F,F,MID);
                    image.setScaleType(ImageView.ScaleType.CENTER_CROP);a.photo(image,art.poster,480);
                }
                String coverUrl=BtCatalog.posterUrl(e.imdb);
                if(art==null && a.discovery.enabled() && !coverUrl.isEmpty()){
                    ImageView image=a.put(cover,new ImageView(a),F,F,MID);
                    image.setScaleType(ImageView.ScaleType.CENTER_CROP);a.photo(image,coverUrl,480);
                }
                List<String> tiers=new ArrayList<>();
                for(String q:BtCatalog.TIERS)if(e.has(q))tiers.add(BtCatalog.pretty(q));
                TextView badge=a.put(cover,a.pad(a.text(String.join(" / ",tiers),10,WHITE,true),5,2,5,2),W,W,TOP|LEFT,6,6,0,0);
                badge.setBackground(a.shape(0xc9000000,5));
                a.add(cell,a.single(e.title,14,a.PAPER,true),F,32);
                a.add(cell,a.single(e.year+"  ·  "+e.provider,12,a.DIM,false),F,20);
                cell.setContentDescription(e.title+"，"+e.year+"，"+e.provider+"，站点标称 "+String.join("、",tiers));
                return cell;
            }
        };
        grid.setAdapter(posters);
        grid.addOnAttachStateChangeListener(new View.OnAttachStateChangeListener(){
            public void onViewAttachedToWindow(View v){grid.post(posters::notifyDataSetChanged);}
            public void onViewDetachedFromWindow(View v){}
        });
        a.tap(layout,()->{
            boolean showGrid=grid.getVisibility()!=View.VISIBLE;
            int position=showGrid?list.getFirstVisiblePosition():grid.getFirstVisiblePosition();
            grid.setVisibility(showGrid?View.VISIBLE:View.GONE);
            list.setVisibility(showGrid?View.GONE:View.VISIBLE);
            layout.setText(showGrid?"列表":"海报");
            if(showGrid)grid.setSelection(position);else list.setSelection(position);
        });
        Runnable reset=()->{list.setSelection(0);grid.setSelection(0);};
        Runnable filter=()->{
            visible.clear();String q=field.getText().toString();
            List<BtCatalog.Entry> source=sameFilm[0]?suggested:newest[0]?chronological:all;
            for(BtCatalog.Entry e:source)if(BtCatalog.matches(e,q)&&
                BtCatalog.filtered(e,tags.get(e),selected[0],region[0],decade[0],genre[0],russian[0],upgrade[0])&&(!recent[0]||e.year>=2021)&&
                (!q.trim().equals("升级")||BtCatalog.filtered(e,tags.get(e),selected[0],"","","",false,true)))visible.add(e);
            status.setText(!loaded[0]?Film.join(selected[0].isEmpty()?"":BtCatalog.pretty(selected[0])+" · 站点标称","正在读取长片目录…"):all.isEmpty()?"未能载入片单":
                sameFilm[0]&&visible.isEmpty()?"暂无可确认的同片候选，可切换完整搜索":
                Film.join(region[0],decade[0],genre[0],selected[0].isEmpty()?"":BtCatalog.pretty(selected[0]),
                    visible.size()+" 条来源","画质为站点标称"));
            if(commonType!=null){
                String label=genre[0].isEmpty()?"全部类型":genre[0];commonType.setText(label);
                commonType.setContentDescription("类型，"+label);
                commonFilter.setTextColor(region[0].isEmpty()&&decade[0].isEmpty()&&genre[0].isEmpty()&&
                    selected[0].isEmpty()&&!russian[0]&&!upgrade[0]&&!newest[0]?a.DIM:a.RED);
            }
            adapter.notifyDataSetChanged();posters.notifyDataSetChanged();
        };
        class BrowseControls {
            void changed(){filter.run();reset.run();}
            void choose(String kind){
                TreeSet<String> values=new TreeSet<>();
                for(BtCatalog.Entry e:all){
                    BtCatalog.Tags t=tags.get(e);
                    if(kind.equals("地区")&&t!=null)values.addAll(t.regions);
                    if(kind.equals("类型")&&t!=null)values.addAll(t.genres);
                    if(kind.equals("年代"))values.add((e.year/10*10)+" 年代");
                }
                List<String> options=new ArrayList<>(values);
                if(kind.equals("年代"))Collections.reverse(options);
                String[] state=kind.equals("地区")?region:kind.equals("年代")?decade:genre;
                if(!state[0].isEmpty()&&!options.contains(state[0]))options.add(state[0]);
                options.add(0,"全部"+kind);
                a.choices("按"+kind+"筛选",options.toArray(new String[0]),Math.max(0,options.indexOf(state[0])),n->{
                    state[0]=n==0?"":options.get(n);changed();
                });
            }
            void details(){
                Sheet sheet=new Sheet(a,"地区、年代和类型");
                sheet.row("地区",region[0].isEmpty()?"全部":region[0],()->choose("地区"));
                sheet.row("年代",decade[0].isEmpty()?"全部":decade[0],()->choose("年代"));
                sheet.row("类型",genre[0].isEmpty()?"全部":genre[0],()->choose("类型"));
                if(!region[0].isEmpty()||!decade[0].isEmpty()||!genre[0].isEmpty())
                    sheet.row("清除筛选","",()->{region[0]=decade[0]=genre[0]="";changed();});
                sheet.show();
            }
            void extras(){
                Sheet sheet=new Sheet(a,"BT 筛选");
                sheet.row("只看俄站",russian[0]?"开":"关",()->{russian[0]=!russian[0];changed();});
                sheet.row("原片升级",upgrade[0]?"开":"关",()->{upgrade[0]=!upgrade[0];changed();});
                sheet.row("年份从新到旧",newest[0]?"开":"关",()->{newest[0]=!newest[0];changed();});
                sheet.show();
            }
            void open(){
                Sheet sheet=new Sheet(a,"筛选电影");
                for(String q:BtCatalog.TIERS){
                    String label=q.equals("1440p")?"2K · 1440p":BtCatalog.pretty(q);
                    sheet.row(label,selected[0].equals(q)?"已选 · 点按取消 · 站点标称":"站点标称",
                        ()->{selected[0]=selected[0].equals(q)?"":q;changed();});
                }
                a.rule(sheet.content,20);
                sheet.row("地区、年代和类型","",this::details);
                sheet.row("BT 筛选","",this::extras);
                sheet.row("清除筛选","",()->{
                    selected[0]=region[0]=decade[0]=genre[0]="";
                    russian[0]=upgrade[0]=newest[0]=recent[0]=false;changed();
                });
                sheet.show();
            }
        }
        BrowseControls controls=new BrowseControls();
        typeAction[0]=()->controls.choose("类型");filterAction[0]=controls::open;
        String[] grades={"","2160p","1440p","1080p","720p"};
        String[] names={"全部","4K","2K","1080p","720p"};
        List<TextView> buttons=new ArrayList<>();
        for(int i=0;i<grades.length;i++){
            final int n=i;
            TextView b=a.add(filters,a.pad(a.text(names[i],14,i==0?a.RED:a.DIM,true),9,0,9,0),W,48);
            buttons.add(b);
            a.tap(b,()->{
                selected[0]=grades[n];
                if(BtCatalog.isGradeQuery(field.getText().toString()))field.setText("");
                for(int j=0;j<buttons.size();j++){
                    boolean active=j==n;buttons.get(j).setTextColor(active?a.RED:a.DIM);
                    buttons.get(j).setContentDescription(names[j]+(active?"，已选":""));
                }
                filter.run();reset.run();
            });
        }
        buttons.get(0).setContentDescription("全部，已选");
        TextView year=a.add(filters,a.pad(a.text("2021 起",14,a.DIM,true),9,0,9,0),W,48);
        a.tap(year,()->{recent[0]=!recent[0];year.setTextColor(recent[0]?a.RED:a.DIM);
            year.setContentDescription("2021 起"+(recent[0]?"，已选":""));filter.run();reset.run();});
        TextView order=a.add(filters,a.pad(a.text("默认排序",14,a.DIM,true),9,0,9,0),W,48);
        a.tap(order,()->{newest[0]=!newest[0];order.setText(newest[0]?"年份从新到旧":"默认排序");
            filter.run();reset.run();});
        Runnable search=()->{filter.run();list.setEnabled(true);grid.setEnabled(true);reset.run();};
        field.setImeOptions(android.view.inputmethod.EditorInfo.IME_ACTION_SEARCH);
        field.setOnEditorActionListener((view,action,event)->{
            if(action!=android.view.inputmethod.EditorInfo.IME_ACTION_SEARCH &&
                (event==null||event.getKeyCode()!=KeyEvent.KEYCODE_ENTER||event.getAction()!=KeyEvent.ACTION_DOWN))return false;
            a.ui.removeCallbacks(search);search.run();field.clearFocus();
            android.view.inputmethod.InputMethodManager ime=a.getSystemService(android.view.inputmethod.InputMethodManager.class);
            if(ime!=null)ime.hideSoftInputFromWindow(field.getWindowToken(),0);
            return true;
        });
        field.addTextChangedListener(new TextWatcher(){
            public void beforeTextChanged(CharSequence s,int st,int count,int after){}
            public void onTextChanged(CharSequence s,int st,int before,int count){list.setEnabled(false);grid.setEnabled(false);a.ui.removeCallbacks(search);a.ui.postDelayed(search,150);}
            public void afterTextChanged(Editable e){}
        });
        AdapterView.OnItemClickListener choose=(v,row,i,id)->{
            if(i<0||i>=visible.size())return;
            BtCatalog.Entry e=visible.get(i);
            String typed=field.getText().toString().trim().toLowerCase(Locale.ROOT);
            if(typed.equals("4k"))typed="2160p";
            if(typed.equals("2k"))typed="1440p";
            String grade=selected[0].isEmpty()?typed:selected[0];
            List<String> available=BtCatalog.allowedGrades(e,upgrade[0]||typed.equals("升级"));
            if(!available.isEmpty()&&parent!=null)parent.dismiss();
            if(available.contains(grade)){resolve(a,e,grade);return;}
            if(available.size()==1){resolve(a,e,available.get(0));return;}
            if(available.isEmpty()){a.notice("暂无符合条件的升级版本");return;}
            Sheet versions=new Sheet(a,e.title);
            for(String q:available)versions.row(BtCatalog.pretty(q),"站点标称",()->resolve(a,e,q));
            versions.show();
        };
        list.setOnItemClickListener(choose);grid.setOnItemClickListener(choose);
        field.setText(initial==null?"":initial);filter.run();
        a.searches.submit(()->{
            List<BtCatalog.Entry> data=BtCatalog.expanded(a.optionalArray("stations/bt-features.json"),
                BtCatalog.read(a.optionalArray("stations/bt-russia.json"),a.optionalArray("stations/bt-international.json"),
                    a.optionalArray("stations/bt-qhd.json"),a.optionalArray("stations/bt-upgrades.json")));
            List<BtCatalog.Entry> ordered=new ArrayList<>(data);
            ordered.sort((x,y)->Integer.compare(y.year,x.year));
            List<BtCatalog.Entry> matching=film==null?Collections.emptyList():BtCatalog.forFilm(film,data);
            Map<BtCatalog.Entry,Film> covers=BtCatalog.posterMatches(data,posterFilms);
            Map<BtCatalog.Entry,BtCatalog.Tags> metadata=BtCatalog.tags(data,BtCatalog.matchedFilms(data,tagFilms,false),
                a.optionalArray("stations/bt-tags.json"));
            a.ui.post(()->{
                if(a.isDestroyed())return;
                all.addAll(data);chronological.addAll(ordered);suggested.addAll(matching);artwork.putAll(covers);tags.putAll(metadata);loaded[0]=true;filter.run();
                if(all.isEmpty())status.setText("未能载入片单");
            });
        });
    }
    private static void resolve(MainActivity a,BtCatalog.Entry e,String grade){
        resolve(a,e,grade,null);
    }
    static void resolveVerified(MainActivity a,BtVerified.Record record){
        if(!record.valid(System.currentTimeMillis())){a.notice("验证记录已过期，请重新核验");return;}
        resolve(a,record.source,record.grade,record);
    }
    private static void resolve(MainActivity a,BtCatalog.Entry e,String grade,BtVerified.Record record){
        PlayerPage origin=a.page;
        a.notice("正在读取 "+e.provider+" 的公开资源信息");
        a.searches.submit(()->{
            try{
                BtCatalog.Entry route=e;
                if(record!=null && e.provider.equals("NNM-Club")){
                    for(BtCatalog.Entry candidate:BtCatalog.read(a.optionalArray("stations/bt-qhd.json")))
                        if(candidate.url.equals(e.url) && candidate.provider.equals(e.provider) &&
                            candidate.year==e.year && candidate.has(grade) &&
                            (candidate.imdb.isEmpty()||candidate.imdb.equals(e.imdb))){route=candidate;break;}
                }
                Net.Reply reply=Net.get(route.request(),1024*1024,false);
                String data=route.provider.equals("NNM-Club")?new String(reply.data,java.nio.charset.Charset.forName("windows-1251")):reply.text();
                String link=BtCatalog.parse(route,data,grade,record);
                if(record!=null){
                    if(!record.valid(System.currentTimeMillis()))throw new java.io.IOException("验证记录已过期");
                    record.verify(link);
                }
                a.ui.post(()->{if(!a.isDestroyed()&&a.foreground&&origin==a.page)confirm(a,e,link);});
            }catch(Exception error){a.ui.post(()->{if(!a.isDestroyed()&&a.foreground)a.notice("解析失败，请稍后重试或换来源");});}
        });
    }
    private static void confirm(MainActivity a,BtCatalog.Entry film,String link){
        Sheet confirm=new Sheet(a,film.title);
        confirm.body((a.engine.metered()?"当前网络可能按流量计费。":"")+
            "BT 会向其他节点公开 IP，可能上传分片并消耗大量流量。仅使用有权分享的资源。内置播放会临时缓存视频，离开播放器或切到后台时停止并清理。");
        confirm.row("在 Togata 播放","边下边播",()->a.openBt(film,link));
        confirm.row("交给 BT 客户端","",()->{
            try{a.startActivity(new Intent(Intent.ACTION_VIEW,Uri.parse(link)));}
            catch(ActivityNotFoundException e){a.notice("未找到 BT 客户端，可复制磁力链接");confirm(a,film,link);}
        });
        confirm.row("复制磁力链接","",()->{
            android.content.ClipboardManager clipboard=(android.content.ClipboardManager)a.getSystemService(Context.CLIPBOARD_SERVICE);
            if(clipboard!=null){clipboard.setPrimaryClip(ClipData.newPlainText("BT 磁力链接",link));a.notice("已复制磁力链接");}
        });
        confirm.show();
    }
}
