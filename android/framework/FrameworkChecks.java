package app.togata;

import android.app.Application;
import android.content.*;
import android.content.pm.*;
import android.content.res.AssetFileDescriptor;
import android.os.*;
import android.graphics.Rect;
import android.view.SurfaceView;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.util.*;
import org.json.*;
import org.junit.*;
import static org.junit.Assert.*;
import org.junit.runner.RunWith;
import org.robolectric.*;
import org.robolectric.annotation.*;
import org.robolectric.android.controller.ActivityController;

@RunWith(RobolectricTestRunner.class)
@Config(sdk={27,35},qualifiers="w360dp-h780dp-xhdpi")
@LooperMode(LooperMode.Mode.PAUSED)
@GraphicsMode(GraphicsMode.Mode.LEGACY)
@SQLiteMode(SQLiteMode.Mode.LEGACY)
public class FrameworkChecks {
    private Application app;
    private SharedPreferences prefs;
    private void pass(String msg){System.out.println("PASS Android API "+Build.VERSION.SDK_INT+" : "+msg);}
    @Before public void prepare(){
        app=RuntimeEnvironment.getApplication();
        prefs=app.getSharedPreferences("cinema",Context.MODE_PRIVATE);
        assertTrue(prefs.edit().clear().putBoolean("online",false).putBoolean("warm",false).commit());
    }
    @Test public void packageAndAssets()throws Exception {
        assertEquals("app.togata",app.getPackageName());
        PackageManager pm=app.getPackageManager();
        PackageInfo pkg=pm.getPackageInfo("app.togata",PackageManager.GET_PERMISSIONS);
        assertEquals("1.11.1",pkg.versionName);assertEquals(23,pkg.versionCode);
        assertEquals(26,pkg.applicationInfo.minSdkVersion);assertEquals(35,pkg.applicationInfo.targetSdkVersion);
        assertEquals(new HashSet<>(Arrays.asList("android.permission.INTERNET","android.permission.ACCESS_NETWORK_STATE")),
                     new HashSet<>(Arrays.asList(pkg.requestedPermissions)));
        Intent launch=pm.getLaunchIntentForPackage("app.togata");assertNotNull(launch);
        assertEquals("app.togata.MainActivity",launch.getComponent().getClassName());
        assertEquals("Togata",pm.getApplicationLabel(pkg.applicationInfo).toString());
        assertEquals("avatar",app.getResources().getResourceEntryName(R.drawable.avatar));
        // ShadowApplicationPackageManager.getApplicationIcon only reads an injected map.
        // Check the actual manifest reference and decode the resource from the APK.
        assertEquals(R.mipmap.eri,pkg.applicationInfo.icon);
        assertNotNull("avatar",app.getDrawable(R.drawable.avatar));
        assertNotNull("launcher icon",app.getDrawable(pkg.applicationInfo.icon));
        try(AssetFileDescriptor fd=app.getAssets().openFd("videos/dailydweebs.mp4")){
            assertTrue(fd.getLength()>1000000);
        }
        try(java.io.InputStream font=app.getAssets().open("fonts/SmileySans-Oblique.ttf")){
            assertEquals(0,font.read());assertEquals(1,font.read());
        }
        try(java.io.InputStream license=app.getAssets().open("fonts/OFL.txt")){assertTrue(license.available()>1000);}
        pass("manifest, launcher, version, permissions, app icon, OFL face and offline video descriptor");
    }
    private static TextView qualityLabel(View v){
        if(v instanceof TextView&&((TextView)v).getText().toString().startsWith("画质 "))return (TextView)v;
        if(v instanceof ViewGroup){
            ViewGroup group=(ViewGroup)v;
            for(int i=0;i<group.getChildCount();i++){
                TextView t=qualityLabel(group.getChildAt(i));if(t!=null)return t;
            }
        }
        return null;
    }
    private static void collectChecks(View v,List<android.widget.CheckBox> found){
        if(v instanceof android.widget.CheckBox)found.add((android.widget.CheckBox)v);
        if(v instanceof ViewGroup){
            ViewGroup group=(ViewGroup)v;
            for(int i=0;i<group.getChildCount();i++)collectChecks(group.getChildAt(i),found);
        }
    }
    private static TextView named(View v,String label){
        if(v instanceof TextView&&label.equals(((TextView)v).getText().toString()))return (TextView)v;
        if(v instanceof ViewGroup){
            ViewGroup group=(ViewGroup)v;
            for(int i=0;i<group.getChildCount();i++){
                TextView result=named(group.getChildAt(i),label);if(result!=null)return result;
            }
        }
        return null;
    }
    private static <T extends View> T findView(View view,Class<T> type){
        if(type.isInstance(view))return type.cast(view);
        if(view instanceof ViewGroup){
            ViewGroup group=(ViewGroup)view;
            for(int i=0;i<group.getChildCount();i++){
                T found=findView(group.getChildAt(i),type);if(found!=null)return found;
            }
        }
        return null;
    }
    private static void heroTouch(View hero,View.OnTouchListener listener,int action,float x,float y){
        MotionEvent event=MotionEvent.obtain(0,10,action,x,y,0);
        try{assertTrue(listener.onTouch(hero,event));}finally{event.recycle();}
    }
    private void heroGestures(MainActivity a){
        ViewGroup hero=a.hero;
        assertTrue(a.spotlights.size()>1);
        int original=a.focus;
        View.OnTouchListener listener=org.robolectric.Shadows.shadowOf(hero).getOnTouchListener();
        View image=findView(hero,Still.class);assertNotNull(image);
        image.setAlpha(.5f);image.setTranslationX(a.dp(12));
        heroTouch(hero,listener,MotionEvent.ACTION_DOWN,a.dp(200),a.dp(100));
        assertEquals(1f,image.getAlpha(),0f);assertEquals(0f,image.getTranslationX(),0f);
        heroTouch(hero,listener,MotionEvent.ACTION_MOVE,a.dp(100),a.dp(100));
        assertTrue(image.getTranslationX()<0);
        heroTouch(hero,listener,MotionEvent.ACTION_UP,a.dp(100),a.dp(100));
        assertEquals((original+1)%a.spotlights.size(),a.focus);
        image=findView(hero,Still.class);assertNotNull(image);
        assertTrue(image.getTranslationX()>0);

        listener=org.robolectric.Shadows.shadowOf(hero).getOnTouchListener();
        image.setAlpha(.5f);
        heroTouch(hero,listener,MotionEvent.ACTION_DOWN,a.dp(100),a.dp(100));
        assertEquals(1f,image.getAlpha(),0f);assertEquals(0f,image.getTranslationX(),0f);
        heroTouch(hero,listener,MotionEvent.ACTION_MOVE,a.dp(200),a.dp(100));
        assertTrue(image.getTranslationX()>0);
        heroTouch(hero,listener,MotionEvent.ACTION_UP,a.dp(200),a.dp(100));
        assertEquals(original,a.focus);assertTrue(findView(hero,Still.class).getTranslationX()<0);

        listener=org.robolectric.Shadows.shadowOf(hero).getOnTouchListener();
        heroTouch(hero,listener,MotionEvent.ACTION_DOWN,a.dp(100),a.dp(100));
        heroTouch(hero,listener,MotionEvent.ACTION_MOVE,a.dp(105),a.dp(180));
        heroTouch(hero,listener,MotionEvent.ACTION_UP,a.dp(105),a.dp(180));
        assertEquals(original,a.focus);

        hero.setOnClickListener(v->((ViewGroup)v.getParent()).removeView(v));
        heroTouch(hero,listener,MotionEvent.ACTION_DOWN,a.dp(100),a.dp(100));
        heroTouch(hero,listener,MotionEvent.ACTION_UP,a.dp(100),a.dp(100));
        assertNull(hero.getParent());
        a.show(0);
    }
    private void updateRow(MainActivity a)throws Exception{
        Sheet sheet=new Sheet(a,"放映设置");
        a.updates.bind(sheet);sheet.show();
        TextView label=named(sheet.content,"检查更新");
        assertNotNull(label);assertNotNull(named(sheet.content,"1.11.1"));
        JSONObject asset=new JSONObject().put("name","Togata-Android.apk").put("state","uploaded");
        UpdateRelease release=UpdateRelease.parse(new JSONObject().put("tag_name","v1.12.0")
            .put("body","离线更新说明").put("assets",new JSONArray().put(asset)).toString());
        a.updates.receive(release,true);
        label=named(sheet.content,"更新");assertNotNull(label);
        assertNotNull(named(sheet.content,"v1.12.0"));assertNotNull(named(sheet.content,"离线更新说明"));
        a.updates.receive(null,false);
        assertNotNull(named(sheet.content,"检查更新"));assertNull(named(sheet.content,"更新"));
        a.updates.receive(release,false);
        assertNotNull(named(sheet.content,"检查更新"));assertNull(named(sheet.content,"更新"));
        a.updates.receive(release,true);
        label=named(sheet.content,"更新");
        assertTrue(((View)label.getParent()).performClick());
        Intent opened=org.robolectric.Shadows.shadowOf(a).getNextStartedActivity();
        assertNotNull(opened);assertEquals(Intent.ACTION_VIEW,opened.getAction());
        assertEquals("https://github.com/M1gr4ine/Togata/releases/download/v1.12.0/Togata-Android.apk",opened.getDataString());
        a.updates.receive(null,false);
    }
    private void btLibrarySwitch(MainActivity a){
        assertEquals(0,a.tab);
        assertNull("首页不应出现片库切换",named(a.root,"普通片库"));
        assertNull("首页不应出现片库切换",named(a.root,"BT 片库"));
        TextView library=named(a.nav,"片库");assertNotNull(library);
        assertTrue(((View)library.getParent()).performClick());
        assertEquals(4,a.tab);
        TextView bt=named(a.root,"BT 片库");assertNotNull(bt);
        assertNotNull(named(a.root,"普通片库"));
        assertTrue(bt.performClick());
        android.widget.GridView posters=findView(a.items,android.widget.GridView.class);
        android.widget.ListView rows=findView(a.items,android.widget.ListView.class);
        assertNotNull(posters);assertNotNull(rows);
        assertNotNull(named(a.items,"全部类型"));
        TextView refine=named(a.items,"筛选");assertNotNull(refine);assertTrue(refine.performClick());
        android.app.Dialog filters=org.robolectric.shadows.ShadowDialog.getLatestDialog();
        assertNotNull(named(filters.getWindow().getDecorView(),"4K"));
        assertNotNull(named(filters.getWindow().getDecorView(),"2K · 1440p"));
        assertNotNull(named(filters.getWindow().getDecorView(),"地区、年代和类型"));
        assertNotNull(named(filters.getWindow().getDecorView(),"BT 筛选"));
        assertNotNull(named(filters.getWindow().getDecorView(),"清除筛选"));
        TextView uhd=named(filters.getWindow().getDecorView(),"4K");
        assertTrue(((View)uhd.getParent()).performClick());
        assertTrue(refine.performClick());
        filters=org.robolectric.shadows.ShadowDialog.getLatestDialog();
        uhd=named(filters.getWindow().getDecorView(),"4K");
        assertNotNull(named((View)uhd.getParent(),"已选 · 点按取消 · 站点标称"));filters.dismiss();
        a.enterSearch();
        android.widget.EditText search=findView(a.items,android.widget.EditText.class);
        assertNotNull(search);assertEquals(View.VISIBLE,search.getVisibility());
        search.setText("沙丘");
        a.onBackPressed();
        assertEquals(4,a.tab);assertEquals(View.GONE,search.getVisibility());assertEquals("",search.getText().toString());
        assertTrue(refine.performClick());
        filters=org.robolectric.shadows.ShadowDialog.getLatestDialog();
        uhd=named(filters.getWindow().getDecorView(),"4K");
        assertNotNull(named((View)uhd.getParent(),"已选 · 点按取消 · 站点标称"));
        assertTrue(((View)uhd.getParent()).performClick());
        assertTrue(refine.performClick());
        filters=org.robolectric.shadows.ShadowDialog.getLatestDialog();
        uhd=named(filters.getWindow().getDecorView(),"4K");
        assertNotNull(named((View)uhd.getParent(),"站点标称"));filters.dismiss();
        a.onBackPressed();assertEquals(0,a.tab);
        a.show(4);
        assertEquals(View.VISIBLE,posters.getVisibility());
        assertEquals(View.GONE,rows.getVisibility());
        TextView list=named(a.items,"列表");assertNotNull(list);assertTrue(list.performClick());
        assertEquals(View.GONE,posters.getVisibility());
        assertEquals(View.VISIBLE,rows.getVisibility());
        TextView ordinary=named(a.root,"普通片库");assertNotNull(ordinary);assertTrue(ordinary.performClick());
        assertEquals(4,a.tab);assertNull(findView(a.items,android.widget.GridView.class));
        assertTrue(named(a.root,"BT 片库").performClick());
        assertSame(rows,findView(a.items,android.widget.ListView.class));
        assertEquals(View.VISIBLE,rows.getVisibility());
        TextView grid=named(a.items,"海报");assertNotNull(grid);assertTrue(grid.performClick());
        assertEquals(View.VISIBLE,posters.getVisibility());
        assertTrue(named(a.root,"普通片库").performClick());
        a.show(0);
        pass("library switch stays off home, opens BT poster grid, toggles list and restores the view");
    }
    @Test public void fixedQualityFiltersAndBadges()throws Exception{
        prefs.edit().putBoolean("sourcesChosen",true).putBoolean("online",false).commit();
        ActivityController<MainActivity> c=Robolectric.buildActivity(MainActivity.class);
        MainActivity a=c.create().start().resume().get();
        try{
            Film multi=a.catalog.stream().filter(Film::longEnough).filter(f->Quality.available(f,System.currentTimeMillis()).containsAll(Arrays.asList(2160,1080))).findFirst().orElseThrow(AssertionError::new);
            Film hd=a.catalog.stream().filter(Film::longEnough).filter(f->Quality.visible(f,Quality.HD,true,System.currentTimeMillis())&&!Quality.visible(f,Quality.UHD,true,System.currentTimeMillis())).findFirst().orElseThrow(AssertionError::new);
            a.library.toggle(multi);a.library.toggle(hd);
            assertEquals(2,a.library.list(true).size());
            TextView quick=qualityLabel(a.hero);assertNotNull(quick);assertTrue(quick.performClick());
            android.app.Dialog dialog=org.robolectric.shadows.ShadowDialog.getLatestDialog();
            TextView choice=named(dialog.getWindow().getDecorView(),"4K");assertNotNull(choice);
            assertTrue(((View)choice.getParent()).performClick());
            assertTrue(a.library.fixedQuality());assertEquals(Quality.UHD,a.library.quality());
            Film uncertain=new Film(new JSONObject(multi.bookmark().data.toString())
                .put("id","web:unknown").put("pending",true).put("durationSeconds",0));
            assertFalse(a.library.visible(uncertain));
            Film otherCut=new Film(new JSONObject(uncertain.data.toString()).put("durationSeconds",multi.seconds+1000));
            assertFalse(a.library.visible(otherCut));
            Film same=new Film(new JSONObject(uncertain.data.toString()).put("durationSeconds",multi.seconds));
            assertTrue(a.library.visible(same));
            Film nasa=a.nasaCatalog.get(0);a.catalog.add(nasa);a.library.reindex();
            a.library.toggle(nasa);a.library.watched(nasa);
            assertTrue(a.library.visible(a.library.favorites.get(nasa.key())));
            a.catalog.remove(nasa);a.library.reindex();
            assertTrue(a.library.saved(nasa));assertTrue(a.library.recent.containsKey(nasa.key()));
            assertFalse(a.library.visible(a.library.favorites.get(nasa.key())));
            assertFalse(a.library.visible(a.library.recent.get(nasa.key())));
            assertTrue(Quality.available(a.library.present(a.library.recent.get(nasa.key())),System.currentTimeMillis()).isEmpty());
            a.library.toggle(nasa);a.library.recent.remove(nasa.key());
            a.discovery.qualityMenu();
            android.app.Dialog gradeSheet=org.robolectric.shadows.ShadowDialog.getLatestDialog();
            TextView nextGrade=named(gradeSheet.getWindow().getDecorView(),"2K · 1440p");
            assertNotNull(nextGrade);assertNotNull(named(gradeSheet.getWindow().getDecorView(),a.discovery.byQuality.get(Quality.QHD).size()+" 部"));
            assertTrue(((View)nextGrade.getParent()).performClick());
            assertTrue(a.library.fixedQuality());assertEquals(Quality.QHD,a.library.quality());
            org.robolectric.shadows.ShadowDialog.getLatestDialog().dismiss();
            a.fixedQuality(Quality.UHD);
            a.show(4);
            assertNotNull(a.discovery.locked);
            assertEquals(a.discovery.byQuality.get(Quality.UHD).size(),a.discovery.locked.map.size());
            assertTrue(a.discovery.locked.map.values().stream().allMatch(a.library::visible));
            assertNotNull(named(a.items,"只看 4K"));
            assertNotNull(named(a.items,a.discovery.byQuality.get(Quality.UHD).get(0).title));
            assertNotNull(named(a.items,"取消"));assertNotNull(named(a.items,"搜索"));
            a.discovery.rebuildShelves();
            TextView filter=named(a.items,"筛选");assertNotNull(filter);assertTrue(filter.performClick());
            android.app.Dialog filterSheet=org.robolectric.shadows.ShadowDialog.getLatestDialog();
            View topLevel=filterSheet.getWindow().getDecorView();
            assertNotNull(named(topLevel,"地区、年代和类型"));
            assertNull(named(topLevel,"随片字幕"));
            TextView collections=named(topLevel,"影片片单");
            assertNotNull(collections);
            assertTrue(((View)collections.getParent()).performClick());
            filterSheet=org.robolectric.shadows.ShadowDialog.getLatestDialog();
            View cc=named(filterSheet.getWindow().getDecorView(),"随片字幕");
            assertNotNull(cc);
            long visibleCc=a.discovery.shelves.captions.stream().filter(a.library::visible).count();
            assertNotNull(named((View)cc.getParent(),visibleCc+" 部"));
            filterSheet.dismiss();
            assertTrue(named(a.items,"取消").performClick());assertFalse(a.library.fixedQuality());
            assertNull(a.discovery.locked);
            a.fixedQuality(Quality.UHD);
            JSONArray manySources=new JSONArray();
            for(int[] size:new int[][]{{7680,4320},{3840,2160},{2560,1440},{1920,1080},{1280,720},{854,480}})
                manySources.put(new JSONObject().put("url","https://example.org/"+size[1]+".mp4")
                    .put("width",size[0]).put("height",size[1]).put("durationSeconds",600));
            Film many=new Film(new JSONObject().put("id","fixture:many").put("title","全部画质").put("year",2020)
                .put("durationSeconds",600).put("sources",manySources));
            assertFalse(a.spotlights.isEmpty());assertTrue(a.spotlights.stream().allMatch(a.library::visible));
            assertEquals(2,a.library.list(true).size());
            a.show(1);assertNotNull(named(a.items,multi.title));assertNull(named(a.items,hd.title));
            a.enterSearch();a.field.setText(hd.title);a.search();
            assertTrue(a.results.values().stream().noneMatch(f->f.key().equals(hd.key())));
            a.field.setText(multi.title);a.search();
            assertTrue(a.results.values().stream().anyMatch(f->f.key().equals(multi.key())));
            android.widget.FrameLayout cover=a.poster(multi);
            assertNotNull(named(cover,"4K"));assertNotNull(named(cover,"1080p"));
            assertTrue(cover.getChildAt(cover.getChildCount()-1).getContentDescription().toString().contains("4K"));
            for(Design look:Design.values()){
                a.setDesign(look);a.show(0);
                assertFalse(a.spotlights.isEmpty());assertTrue(a.spotlights.stream().allMatch(a.library::visible));
                cover=a.poster(many);
                for(int width:new int[]{64,75,120}){
                    int w=a.dp(width),h=a.dp(Math.round(width*1.4f));
                    cover.measure(View.MeasureSpec.makeMeasureSpec(w,View.MeasureSpec.EXACTLY),View.MeasureSpec.makeMeasureSpec(h,View.MeasureSpec.EXACTLY));
                    cover.layout(0,0,w,h);
                    View labels=cover.getChildAt(cover.getChildCount()-1);
                    assertTrue(labels.getRight()<=cover.getWidth()&&labels.getBottom()<=cover.getHeight());
                    ViewGroup wrap=(ViewGroup)labels;
                    assertEquals(6,wrap.getChildCount());
                    for(int i=0;i<wrap.getChildCount();i++){
                        TextView tag=(TextView)wrap.getChildAt(i);
                        assertTrue(tag.getRight()<=wrap.getWidth()&&tag.getBottom()<=wrap.getHeight());
                        assertTrue(tag.getPaint().measureText(tag.getText().toString())+tag.getCompoundPaddingLeft()+tag.getCompoundPaddingRight()<=tag.getWidth()+1);
                        assertEquals(0,tag.getLayout().getEllipsisCount(0));
                    }
                }
            }
            a.library.prefs.edit().remove("quality").apply();a.show(1);
            assertNotNull(named(a.items,hd.title));
            pass("fixed quality filters home and saved cards, preserves favorites, and shows all verified grades");
        }finally{c.pause().stop().destroy();}
    }
    @Test public void lifecycleAndPreferences()throws Exception {
        // A new install must not contact any source until the user confirms.
        prefs.edit().clear().commit();
        ActivityController<MainActivity> selection=Robolectric.buildActivity(MainActivity.class);
        MainActivity first=selection.create().start().resume().get();
        assertEquals(0,first.providers.length());
        assertFalse(first.discovery.enabled());
        btLibrarySwitch(first);
        JSONObject firstRule=first.availableProviders.getJSONObject(0);
        JSONObject secondRule=first.availableProviders.getJSONObject(1);
        assertNotEquals(MainActivity.sourceKey(firstRule),MainActivity.sourceKey(secondRule));
        assertEquals("自定义站",MainActivity.rule("自定义站","https://cinema.example.org/api.php/provide/vod").getString("name"));
        for(String bad:new String[]{"http://cinema.example.org/api","https://127.0.0.1/api",
            "https://cinema.example.org/api?token=secret","https://alice@cinema.example.org/api"}){
            try{MainActivity.rule("站点",bad);fail("invalid source accepted");}catch(java.io.IOException expected){}
        }
        first.chooseSources();
        android.app.Dialog dialog=org.robolectric.shadows.ShadowDialog.getLatestDialog();
        assertNotNull(dialog);assertTrue(dialog.isShowing());
        List<android.widget.CheckBox> checks=new ArrayList<>();
        collectChecks(dialog.getWindow().getDecorView(),checks);
        assertEquals(first.availableProviders.length(),checks.size());
        assertTrue(checks.get(0).isChecked());assertTrue(checks.get(1).isChecked());
        int sony=-1;
        for(int i=0;i<first.availableProviders.length();i++)
            if(first.availableProviders.getJSONObject(i).optString("name").equals("索尼资源"))sony=i;
        if(sony>=0&&Find.indexedCount(first.availableProviders.getJSONObject(sony).optString("url"))>0){
            assertTrue(checks.get(sony).isChecked());assertFalse(checks.get(2).isChecked());
            assertNotNull(named(dialog.getWindow().getDecorView(),"索尼资源 · "+
                Find.indexedCount(first.availableProviders.getJSONObject(sony).optString("url"))+" 部"));
        }else assertTrue(checks.get(2).isChecked());
        if(!first.nasaCatalog.isEmpty())assertNotNull(named(dialog.getWindow().getDecorView(),
            "NASA 影像馆"+MainActivity.stationHint(first.nasaCatalog)));
        for(String label:new String[]{"国内","外网","国家地理 · 免费专区","莫斯科电影制片厂 · 英语频道"})
            assertNotNull(named(dialog.getWindow().getDecorView(),label));
        TextView clear=named(dialog.getWindow().getDecorView(),"清空");
        TextView all=named(dialog.getWindow().getDecorView(),"全选");
        TextView recommended=named(dialog.getWindow().getDecorView(),"推荐");
        assertNotNull(clear);assertNotNull(all);assertNotNull(recommended);
        assertTrue(clear.performClick());assertNotNull(named(dialog.getWindow().getDecorView(),"已选 0 / "+checks.size()));
        assertTrue(all.performClick());assertNotNull(named(dialog.getWindow().getDecorView(),"已选 "+checks.size()+" / "+checks.size()));
        assertTrue(recommended.performClick());assertNotNull(named(dialog.getWindow().getDecorView(),"已选 6 / "+checks.size()));
        for(int i=0;i<checks.size();i++)assertEquals(first.availableProviders.getJSONObject(i).optBoolean("recommended"),checks.get(i).isChecked());
        TextView includeForeign=named(dialog.getWindow().getDecorView(),"加上外网");
        assertNotNull(includeForeign);assertTrue(includeForeign.performClick());assertTrue(includeForeign.performClick());
        for(int i=0;i<checks.size();i++){
            JSONObject rule=first.availableProviders.getJSONObject(i);
            assertEquals(rule.optBoolean("recommended")||rule.has("type"),checks.get(i).isChecked());
            if(rule.has("type"))assertTrue(Arrays.asList("近年高清长片","NASA 影像馆","NASA 科学纪录片","互联网档案馆 · 字幕电影")
                .contains(rule.getString("name")));
        }
        assertTrue(checks.get(0).isChecked());
        for(int i=1;i<checks.size();i++)checks.get(i).setChecked(false);
        prefs.edit().putBoolean("warm",false).commit();
        TextView confirm=named(dialog.getWindow().getDecorView(),"完成选择");assertNotNull(confirm);
        View footer=(View)confirm.getParent();assertTrue(footer.getParent() instanceof LinearLayout);
        assertTrue(((LinearLayout)footer.getParent()).getChildAt(0) instanceof android.widget.ScrollView);
        assertTrue(confirm.performClick());
        assertEquals(1,first.providers.length());
        assertEquals(firstRule.getString("url"),first.providers.getJSONObject(0).getString("url"));
        assertTrue(first.discovery.enabled());
        for(int wait=0;wait<120&&first.discovery.loadingTitles;wait++){
            Thread.sleep(25);org.robolectric.Shadows.shadowOf(Looper.getMainLooper()).idle();
        }
        assertFalse(first.discovery.loadingTitles);
        assertNotNull(named(first.items,"外网高清"));
        int externalCount=first.foreign.select(ForeignCatalog.ALL,false,Quality.AUTO).size();
        assertTrue(externalCount>12);
        TextView filterHd=named(first.items,"筛选 · "+externalCount+" 部");
        assertNotNull(filterHd);assertTrue(filterHd.performClick());
        android.app.Dialog browseHd=org.robolectric.shadows.ShadowDialog.getLatestDialog();
        View hdView=browseHd.getWindow().getDecorView();
        assertNotNull(named(hdView,ForeignCatalog.ALL));
        TextView subtitles=named(hdView,"只看带字幕");assertNotNull(subtitles);
        ((android.widget.CheckBox)subtitles).setChecked(true);
        int withCc=first.foreign.select(ForeignCatalog.ALL,true,Quality.AUTO).size();
        assertTrue(withCc>0&&withCc<externalCount);
        assertNotNull(named(hdView,Film.join(withCc+" 部","720p 及以上","按视频站点分类")));
        browseHd.dismiss();
        assertEquals(1562,first.discovery.featured.size());assertEquals(1562,first.discovery.curated.map.size());
        int originalCount=first.discovery.byQuality.get(Quality.HD).size();
        first.discovery.qualityMenu();
        android.app.Dialog counts=org.robolectric.shadows.ShadowDialog.getLatestDialog();
        TextView hd=named(counts.getWindow().getDecorView(),"1080p");assertNotNull(hd);
        Film measured=new Film(new JSONObject().put("id","web:checked").put("title","实测样片").put("year",2021)
            .put("durationSeconds",3600).put("sources",new JSONArray().put(new JSONObject()
                .put("url","https://example.org/checked.mp4").put("durationSeconds",3600)
                .put("width",1920).put("height",804).put("community",true).put("verifiedAt",System.currentTimeMillis()))));
        first.discovery.measured(measured);first.discovery.measured(measured);
        assertEquals(originalCount+1,first.discovery.byQuality.get(Quality.HD).size());
        assertNotNull(named((View)hd.getParent(),(originalCount+1)+" 部"));
        Film measuredCard=first.discovery.byQuality.get(Quality.HD).get(originalCount);
        assertTrue(measuredCard.pending());assertTrue(measuredCard.sources.isEmpty());
        assertNotNull(named(first.poster(measuredCard),"1080p"));
        counts.dismiss();first.refreshProviders();
        assertEquals(originalCount,first.discovery.byQuality.get(Quality.HD).size());
        first.discovery.clearSources();
        assertEquals(1562,first.discovery.featured.size());assertEquals(1562,first.discovery.curated.map.size());
        Film official=null;
        for(Film candidate:first.nasaCatalog)if(candidate.poster.startsWith("https://")){official=candidate;break;}
        if(official!=null){
            JSONObject nasaSource=null;
            for(int i=0;i<first.availableProviders.length();i++){
                JSONObject r=first.availableProviders.getJSONObject(i);
                if("nasa".equals(r.optString("type")))nasaSource=r;
            }
            assertNotNull(nasaSource);
            assertFalse(first.posterAllowed(official,official.poster));
            prefs.edit().putStringSet("sourcesSelected",Collections.singleton(MainActivity.sourceKey(nasaSource))).commit();
            first.refreshProviders();assertEquals(0,first.providers.length());
            assertTrue(first.posterAllowed(official,official.poster));
            prefs.edit().putStringSet("sourcesSelected",Collections.singleton(MainActivity.sourceKey(firstRule))).commit();
            first.refreshProviders();assertFalse(first.posterAllowed(official,official.poster));
        }
        for(String type:new String[]{"world","documentaries","recent"}){
            List<Film> movies=first.stations.get(type);
            if(movies==null||movies.isEmpty())continue;
            JSONObject selectedRule=null;
            for(int i=0;i<first.availableProviders.length();i++){
                JSONObject r=first.availableProviders.getJSONObject(i);
                if(type.equals(r.optString("type")))selectedRule=r;
            }
            assertNotNull(selectedRule);Film movie=movies.get(0);
            prefs.edit().putStringSet("sourcesSelected",Collections.singleton(MainActivity.sourceKey(selectedRule))).commit();
            first.refreshProviders();assertEquals(0,first.providers.length());
            assertTrue(first.posterAllowed(movie,movie.poster));assertTrue(first.catalog.contains(movie));
            assertTrue(first.discovery.byQuality.values().stream().anyMatch(list->list.contains(movie)));
            if(type.equals("recent")){
                assertEquals("https://archive.org/details/opensource_movies",selectedRule.getString("url"));
                Map<Film.Recent,List<Film>> groups=first.recentGroups();
                assertEquals(movies.size(),groups.values().stream().mapToInt(List::size).sum());
                for(Film f:movies)assertTrue(groups.get(f.recent()).contains(f));
                first.show(0);
                for(Film.Recent group:groups.keySet())assertNotNull(named(first.items,group.title));
                first.show(4);
                for(Film.Recent group:groups.keySet())
                    assertNotNull(named(first.items,group.title+" · "+groups.get(group).size()+" 部"));
                first.show(0);
            }
            prefs.edit().putStringSet("sourcesSelected",Collections.singleton(MainActivity.sourceKey(firstRule))).commit();
            first.refreshProviders();assertFalse(first.posterAllowed(movie,movie.poster));assertFalse(first.catalog.contains(movie));
            assertTrue(first.recentGroups().isEmpty());
        }
        Film nasa=new Film(new JSONObject(first.discovery.byQuality.get(Quality.UHD).get(0).data.toString())
            .put("id","modern:svs-test").put("title","NASA 样片"),true);
        JSONObject nasaRule=new JSONObject().put("name","NASA 影像馆")
            .put("url","https://science.nasa.gov/svs/").put("type","nasa");
        first.nasaCatalog.add(nasa);first.availableProviders.put(nasaRule);
        assertFalse(first.catalog.contains(nasa));
        Set<String> selected=new HashSet<>(prefs.getStringSet("sourcesSelected",Collections.emptySet()));
        selected.add(MainActivity.sourceKey(nasaRule));
        prefs.edit().putStringSet("sourcesSelected",selected).commit();first.refreshProviders();
        assertTrue(first.catalog.contains(nasa));assertEquals(1,first.providers.length());
        assertTrue(Quality.shelves(first.catalog).values().stream().anyMatch(f->f.contains(nasa)));
        selected.remove(MainActivity.sourceKey(nasaRule));
        prefs.edit().putStringSet("sourcesSelected",selected).commit();first.refreshProviders();
        assertFalse(first.catalog.contains(nasa));
        Set<String> indexOnly=new HashSet<>();
        for(int i=0;i<first.availableProviders.length();i++){
            JSONObject rule=first.availableProviders.getJSONObject(i);
            if(!rule.optString("indexCategory").isEmpty())indexOnly.add(MainActivity.sourceKey(rule));
        }
        if(!indexOnly.isEmpty()){
            prefs.edit().putStringSet("sourcesSelected",indexOnly).commit();first.refreshProviders();
            assertTrue(first.discovery.onlyIndexed());
            List<Film> merged=Find.indexedDirectory(first.providers);
            assertEquals(10180,merged.size());
            Set<String> allKeys=new HashSet<>();for(Film f:merged)assertTrue(allKeys.add(f.key()));
            Set<String> pages=new HashSet<>();
            for(int p=1;p<=(merged.size()+29)/30;p++)
                for(Film f:Discovery.directoryPage(merged,p))assertTrue(pages.add(f.key()));
            assertEquals(allKeys,pages);
            List<Film> usa=Discovery.directorySelection(merged,"美国","","");
            List<Film> drama=Discovery.directorySelection(merged,"","","剧情");
            assertFalse(usa.isEmpty());assertFalse(drama.isEmpty());
            for(Film f:usa)
                assertTrue(Arrays.asList(f.region.split("[,，/、 ]+")).contains("美国"));
            for(Film f:drama)
                assertTrue(f.data.getJSONArray("genres").toString().contains("剧情"));
            for(int i=0;i<first.providers.length();i++)
                assertFalse(new Find(first.providers.getJSONObject(i),"").indexedPage(1).films.isEmpty());
            Film present=new Find(first.providers.getJSONObject(0),"").indexedPage(1).films.get(0);
            assertTrue(first.discovery.supported(present));
            Film absent=new Film(new JSONObject().put("title","绝不会命中的影片名称").put("year",2021));
            assertFalse(first.discovery.supported(absent));
            JSONObject removed=first.providers.getJSONObject(0);
            String art="https://images.example.org/poster.jpg";
            Film owned=new Film(new JSONObject().put("id","web:checked").put("title","站点海报")
                .put("year",2021).put("pending",true).put("poster",art)
                .put("posterProvider",removed.getString("url")).put("sources",new JSONArray()));
            assertTrue(first.posterAllowed(owned,art));
            Set<String> remaining=new HashSet<>(indexOnly);remaining.remove(MainActivity.sourceKey(removed));
            prefs.edit().putStringSet("sourcesSelected",remaining).commit();first.refreshProviders();
            assertFalse(first.posterAllowed(owned.bookmark(),art));
            Film legacy=new Film(new JSONObject(owned.data.toString()).put("posterProvider",""));
            assertFalse(first.posterAllowed(legacy,art));
            prefs.edit().putStringSet("sourcesSelected",indexOnly).commit();first.refreshProviders();
            first.show(4);assertEquals("片源目录",first.discovery.genre);
            JSONObject sonyRule=null;
            for(int i=0;i<first.availableProviders.length();i++){
                JSONObject r=first.availableProviders.getJSONObject(i);
                if(r.optString("name").equals("索尼资源"))sonyRule=r;
            }
            assertNotNull(sonyRule);
            prefs.edit().putStringSet("sourcesSelected",Collections.singleton(MainActivity.sourceKey(sonyRule))).commit();
            first.refreshProviders();Net.pause();
            try{
                first.show(3);first.field.setText("10号舱里的女人");
                org.robolectric.Shadows.shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofMillis(200));
                String key=Film.norm("10号舱里的女人")+":2025";
                assertTrue(first.results.containsKey(key));assertTrue(first.results.get(key).pending());
                first.search();assertTrue(first.results.containsKey(key));assertTrue(first.results.get(key).pending());
                first.cancelSearch();
                prefs.edit().putBoolean("online",false).commit();first.refreshProviders();
                first.field.setText("10号");
                org.robolectric.Shadows.shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofMillis(200));
                assertFalse(first.results.containsKey(key));
            }finally{Net.resume();}
            prefs.edit().putBoolean("online",true).putStringSet("sourcesSelected",indexOnly).commit();first.refreshProviders();
        }
        prefs.edit().putBoolean("online",false).commit();first.refreshProviders();
        assertEquals(0,first.providers.length());assertFalse(first.discovery.enabled());
        first.show(3);first.field.setText("充能");first.search();
        assertEquals("充能",first.query);assertTrue(first.results.isEmpty());
        first.field.setText("小城之春");first.search();
        assertEquals("小城之春",first.query);assertFalse(first.results.isEmpty());
        first.chooseSources();android.app.Dialog fromSearch=org.robolectric.shadows.ShadowDialog.getLatestDialog();
        assertTrue(named(fromSearch.getWindow().getDecorView(),"清空").performClick());
        assertTrue(named(fromSearch.getWindow().getDecorView(),"完成选择").performClick());
        assertEquals("小城之春",first.query);assertFalse(first.results.isEmpty());assertEquals(0,first.providers.length());
        selection.destroy();
        // Upgrading retains the former seven source choices without auto-enabling new ones.
        prefs.edit().clear().putBoolean("online",true).putBoolean("warm",false).commit();
        ActivityController<MainActivity> oldInstall=Robolectric.buildActivity(MainActivity.class);
        MainActivity oldApp=oldInstall.create().start().resume().get();
        assertEquals(0,oldApp.providers.length());
        oldApp.chooseSources();
        android.app.Dialog oldDialog=org.robolectric.shadows.ShadowDialog.getLatestDialog();
        List<android.widget.CheckBox> oldChecks=new ArrayList<>();
        collectChecks(oldDialog.getWindow().getDecorView(),oldChecks);
        for(int i=0;i<oldChecks.size();i++)assertEquals(i<7,oldChecks.get(i).isChecked());
        oldDialog.dismiss();oldInstall.destroy();
        prefs.edit().clear().putBoolean("online",false).putBoolean("warm",false).commit();
        for(String old:new String[]{"glass","paper","material","editorial","editorial-light"}){
            prefs.edit().putString("appearance",old).commit();
            ActivityController<MainActivity> controller=Robolectric.buildActivity(MainActivity.class);
            MainActivity a=controller.create().start().resume().get();
            try{
                assertTrue(a.foreground);
                TextView quick=qualityLabel(a.hero);
                assertNotNull(quick);assertTrue(quick.isClickable());assertTrue(quick.hasOnClickListeners());
                assertEquals("画质 1080p",quick.getText().toString());
                assertTrue(quick.getContentDescription().toString().contains("优先"));
                for(int width:new int[]{304,360,420}){
                    int pixels=a.dp(width);
                    int h=a.dp(LayoutSpec.hero(width,640));
                    a.hero.measure(View.MeasureSpec.makeMeasureSpec(pixels,View.MeasureSpec.EXACTLY),
                        View.MeasureSpec.makeMeasureSpec(h,View.MeasureSpec.EXACTLY));
                    a.hero.layout(0,0,pixels,h);
                    assertTrue(quick.getWidth()>=a.dp(48)&&quick.getHeight()>=a.dp(48));
                    assertTrue(quick.getLeft()>=0&&quick.getRight()<=((View)quick.getParent()).getWidth());
                }
                assertSame(a.displayFace(),a.displayFace());
                int expected=new JSONArray(a.asset("films.json")).length()+new JSONArray(a.asset("classics.json")).length();
                for(String name:new String[]{"commons.json","modern.json"}){
                    String extra=a.asset(name);
                    if(!extra.isEmpty())expected+=new JSONArray(extra).length();
                }
                assertEquals(expected,a.catalog.size());
                assertTrue(a.spotlights.stream().allMatch(Film::longEnough));
                for(Quality grade:Quality.FILTERS){
                    List<Film> films=a.discovery.byQuality.get(grade);
                    assertTrue(films.stream().allMatch(Film::longEnough));
                    Discovery.GradeRows rows=new Discovery.GradeRows(a,grade,films);
                    assertEquals(films.size(),rows.getCount());assertFalse(rows.isEmpty());
                    View recycled=null;
                    for(int i:new int[]{0,films.size()-1,films.size()/2}){
                        View row=rows.getView(i,recycled,null);
                        if(recycled!=null)assertSame(recycled,row);
                        recycled=row;
                        assertTrue(row.getContentDescription().toString().contains(films.get(i).title));
                        assertTrue(row.getContentDescription().toString().contains(grade.label+" 播放一次"));
                        row.measure(View.MeasureSpec.makeMeasureSpec(a.dp(280),View.MeasureSpec.EXACTLY),
                            View.MeasureSpec.makeMeasureSpec(0,View.MeasureSpec.UNSPECIFIED));
                        assertTrue(row.getMeasuredHeight()>=a.dp(48));
                        assertTrue(((TextView)((LinearLayout)row).getChildAt(1)).getText().toString().contains("×"));
                    }
                }
                assertTrue(new JSONArray(a.asset("discover.json")).length()>0);
                assertTrue(a.availableProviders.length()>0);assertEquals(0,a.providers.length());
                assertFalse(a.discovery.enabled());assertNull(a.engine.player);
                String resolved=old.equals("editorial-light")?"editorial-light":"editorial";
                assertEquals(resolved,a.design.id);assertEquals(resolved,prefs.getString("appearance",""));
                if(old.equals("editorial")||old.equals("editorial-light")){heroGestures(a);updateRow(a);}
                Bundle state=new Bundle();controller.pause().saveInstanceState(state);
                assertFalse(a.foreground);assertEquals(a.focus,state.getInt("focus",-1));
                controller.resume();assertTrue(a.foreground);
            }finally{
                controller.pause().stop().destroy();
            }
            assertTrue(a.isDestroyed());assertTrue(a.images.isShutdown());
            assertTrue(a.searches.isShutdown());assertTrue(a.discovery.lists.isShutdown());assertTrue(a.engine.fetch.isShutdown());
        }
        pass("MainActivity lifecycle x5, saved state, API-specific setup, catalogues and providers, persisted theme migration, shutdown");
    }
    @Test public void timedMedia()throws Exception{
        ActivityController<MainActivity> c=Robolectric.buildActivity(MainActivity.class);
        MainActivity a=c.create().start().resume().get();
        try{
            int n=0;
            for(Film f:a.catalog){
                int best=Captions.preferred(f.subtitles);
                for(Source s:f.subtitles)if(s.url.startsWith("subtitles/")){
                    try(java.io.InputStream in=a.getAssets().open(s.url)){
                        assertFalse(Captions.parse(Captions.decode(Net.read(in,Captions.MAX,false),s)).isEmpty());n++;
                    }
                    if(Captions.rank(s.label)==0)assertEquals(0,Captions.rank(f.subtitles.get(best).label));
                }else assertTrue(SubtitlePolicy.allowed(SubtitlePolicy.origin(a.catalog,f,s.url),okhttp3.HttpUrl.get(s.url),false));
            }
            assertTrue(n>0);assertEquals(a.catalog.stream().flatMap(f->f.subtitles.stream()).filter(s->s.url.startsWith("subtitles/")).count(),n);
            FilmShelves shelves=new FilmShelves(a.catalog);
            assertEquals(a.catalog.stream().filter(f->!f.subtitles.isEmpty()).map(Film::key).distinct().count(),shelves.captions.size());
            assertEquals(a.catalog.stream().filter(f->f.id.startsWith("commons:")||f.modern)
                .filter(Film::hasSound).map(Film::key).distinct().count(),shelves.sound.size());
            assertTrue(shelves.sound.stream().allMatch(f->f.soundHint().isEmpty()));
            pass("APK subtitles, "+n+" bundled tracks, Chinese preferred");
        }finally{c.pause().stop().destroy();}
    }
    @Test public void sanitizedHlsCaptions()throws Exception{
        String root="https://video.example.org/title/master.m3u8";
        String master="#EXTM3U\n#EXT-X-VERSION:7\n"+
            "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"sub\",NAME=\"中文字幕\",LANGUAGE=\"zh-Hans\",URI=\"chinese.m3u8\"\n"+
            "#EXT-X-MEDIA:TYPE=CLOSED-CAPTIONS,GROUP-ID=\"cc1\",NAME=\"中文\",INSTREAM-ID=\"CC1\",LANGUAGE=\"zh\"\n"+
            "#EXT-X-MEDIA:TYPE=CLOSED-CAPTIONS,GROUP-ID=\"cc1\",NAME=\"English\",INSTREAM-ID=\"SERVICE2\",LANGUAGE=\"en\"\n"+
            "#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080,SUBTITLES=\"sub\",CLOSED-CAPTIONS=\"cc1\"\n"+
            "video.m3u8";
        HlsText.Variant v=HlsText.variants(root,Stream.lines(master)).get(0);
        assertEquals(1,v.text.size());assertEquals(2,v.cc.size());
        String vod="#EXTM3U\n#EXT-X-TARGETDURATION:10\n"+
            String.join("",Collections.nCopies(120,"#EXTINF:10,\nvideo.ts\n"))+"#EXT-X-ENDLIST\n";
        Stream stream=new Stream(root,Stream.lines(vod));stream.attach(v);
        androidx.media3.datasource.ByteArrayDataSource ds=new androidx.media3.datasource.ByteArrayDataSource(
            uri->stream.playlist(root,uri.toString()));
        androidx.media3.exoplayer.hls.playlist.HlsPlaylistParser parser=new androidx.media3.exoplayer.hls.playlist.HlsPlaylistParser();
        android.net.Uri url=android.net.Uri.parse(root);
        androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist parsed;
        try(java.io.InputStream in=new androidx.media3.datasource.DataSourceInputStream(ds,new androidx.media3.datasource.DataSpec(url))){
            parsed=(androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist)parser.parse(url,in);
        }
        assertEquals(2,parsed.muxedCaptionFormats.size());
        assertEquals("application/cea-608",parsed.muxedCaptionFormats.get(0).sampleMimeType);
        assertEquals("application/cea-708",parsed.muxedCaptionFormats.get(1).sampleMimeType);
        assertEquals(2,parsed.muxedCaptionFormats.get(1).accessibilityChannel);
        assertTrue(parsed.subtitles.isEmpty());
        android.net.Uri video=parsed.variants.get(0).url;
        try(java.io.InputStream in=new androidx.media3.datasource.DataSourceInputStream(ds,new androidx.media3.datasource.DataSpec(video))){
            androidx.media3.exoplayer.hls.playlist.HlsMediaPlaylist media=
                (androidx.media3.exoplayer.hls.playlist.HlsMediaPlaylist)parser.parse(video,in);
            assertEquals(120,media.segments.size());assertTrue(media.hasEndTag);
            assertEquals("https://video.example.org/title/video.ts",media.segments.get(0).url);
        }
        pass("Media3 parses isolated HLS manifest and VOD child, 608 and 708 CC channels, separate WebVTT");
    }
    // Never mount the page, attach its stage to a window, start a player or dispatch input.
    // Only the data getters used for a single state refresh are allowed on the fake ExoPlayer.
    private static final class DetachedPlayer implements java.lang.reflect.InvocationHandler {
        final MainActivity a;
        final PlayerPage p;
        final Playback e;
        final Transport t;
        int state=androidx.media3.common.Player.STATE_READY;
        DetachedPlayer(MainActivity a,Design theme)throws Exception{
            this.a=a;this.e=a.engine;
            assertFalse(a.foreground);assertNull(a.page);
            a.appearance(theme);
            e.film=new Film(new JSONObject().put("title","星际穿越 · 长片名与画面控制布局测试").put("year",2014));
            e.current=new Source(new JSONObject().put("label","fixture-provider").put("width",2880).put("height",2160));
            e.ready=e.active=true;e.started=e.failed=e.suspended=false;e.note="正在缓冲";e.intent.pause();
            Class<?> type=androidx.media3.exoplayer.ExoPlayer.class;
            e.player=(androidx.media3.exoplayer.ExoPlayer)java.lang.reflect.Proxy.newProxyInstance(
                type.getClassLoader(),new Class<?>[]{type},this);
            p=new PlayerPage(a,e.film);
            p.stage=a.frame();
            p.surface=a.put(p.stage,new SurfaceView(a),Style.F,Style.F,Style.MID);
            p.verification=a.put(p.stage,new View(a),Style.F,Style.F,Style.MID);
            p.shield(true);assertEquals(View.VISIBLE,p.verification.getVisibility());
            p.shield(false);assertEquals(View.GONE,p.verification.getVisibility());
            p.subtitleMenu=new SubtitleMenu(p);
            p.shot=new FrameShot(p);t=p.hud=new Transport(p);
            assertEquals(Style.WHITE,t.ink);assertEquals(Design.EDITORIAL.accent,t.accent);
            p.caption=a.put(p.stage,a.text("",16,Style.WHITE,true),Style.F,Style.W,Style.BOTTOM);
            p.caption.setGravity(Style.MID);p.caption.setEllipsize(android.text.TextUtils.TruncateAt.END);
            p.saveAt=p.hideAt=Long.MAX_VALUE;
            p.source=new TextView(a);p.subtitle=new TextView(a);p.selectedAudio=new TextView(a);
            p.selectedRate=new TextView(a);p.info=new TextView(a);p.save=new TextView(a);
        }
        public Object invoke(Object proxy,java.lang.reflect.Method method,Object[] args){
            switch(method.getName()){
                case "getPlaybackState":return state;
                case "getMediaItemCount":return 1;
                case "getDuration":return 9600000L;
                case "getCurrentPosition":return 4800000L;
                case "getBufferedPosition":return 7200000L;
                case "getVideoSize":return androidx.media3.common.VideoSize.UNKNOWN;
                case "getTrackSelectionParameters":return androidx.media3.common.TrackSelectionParameters.DEFAULT;
                case "isPlaying":return false;
                default:throw new AssertionError("unexpected player call "+method.getName());
            }
        }
        void measure(int w,int h,boolean full){
            p.full=full;p.caption.setTextSize(full&&h>=320?20:16);
            int width=a.dp(w),height=a.dp(h);
            t.layout(width,height);
            p.stage.measure(View.MeasureSpec.makeMeasureSpec(width,View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(height,View.MeasureSpec.EXACTLY));
            p.stage.layout(0,0,width,height);
            assertNull(p.stage.getParent());assertFalse(p.stage.isAttachedToWindow());assertFalse(t.overlay.isAttachedToWindow());
        }
        Rect bounds(View v){
            Rect r=new Rect(0,0,v.getWidth(),v.getHeight());
            assertFalse("empty "+v.getContentDescription(),r.isEmpty());
            assertEquals(v.getMeasuredWidth(),r.width());assertEquals(v.getMeasuredHeight(),r.height());
            for(View child=v;child!=p.stage;){
                assertEquals(View.VISIBLE,child.getVisibility());
                r.offset(child.getLeft(),child.getTop());child=(View)child.getParent();
                assertNotNull(child);
                Rect parent=new Rect(child.getPaddingLeft(),child.getPaddingTop(),
                    child.getWidth()-child.getPaddingRight(),child.getHeight()-child.getPaddingBottom());
                assertTrue(v.getContentDescription()+" "+r+" outside "+parent,parent.contains(r));
            }
            return r;
        }
        void buttons(ViewGroup root,Map<String,Rect> all){
            for(int i=0;i<root.getChildCount();i++){
                View v=root.getChildAt(i);
                if(v.getVisibility()!=View.VISIBLE)continue;
                if(v instanceof ViewGroup)buttons((ViewGroup)v,all);
                if(!v.isClickable()&&v!=t.seek)continue;
                assertNotNull(v.getContentDescription());String name=v.getContentDescription().toString();
                assertFalse(name.trim().isEmpty());
                Rect hit=bounds(v);
                assertTrue(name+" "+hit,hit.width()>=a.dp(48)&&hit.height()>=a.dp(48));
                if(v!=t.seek){assertTrue(name,v.hasOnClickListeners());assertTrue(name,v.isFocusable());assertNotNull(name,v.getForeground());}
                assertNull(name,all.put(name,hit));
            }
        }
        void checkLayout(int w,int h,boolean full){
            p.update();p.caption.setText("中文字幕");
            measure(w,h,full);
            int usable=full?w-32:w;
            assertEquals(usable>=288,t.cc.getVisibility()==View.VISIBLE);
            assertEquals(usable>=352,t.quality.getVisibility()==View.VISIBLE);
            assertEquals(usable>=580,t.extras.getVisibility()==View.VISIBLE);
            assertSame(t.header,t.extras.getParent());
            assertEquals(LinearLayout.HORIZONTAL,t.rail.getOrientation());
            assertEquals(full?"退出全屏":"进入全屏",t.expand.getContentDescription());
            assertEquals(p.f.title,t.title.getText().toString());assertEquals("正在缓冲",t.notice.getText().toString());
            assertEquals("2880×2160",t.quality.getText().toString());
            Map<String,Rect> all=new LinkedHashMap<>();buttons(t.overlay,all);
            assertEquals(7+(usable>=288?1:0)+(usable>=352?1:0)+(usable>=580?3:0),all.size());
            for(String key:new String[]{"返回","更多播放选项","后退 10 秒","前进 10 秒","播放","播放进度",full?"退出全屏":"进入全屏"})assertTrue(key,all.containsKey(key));
            assertEquals(a.dp(w)/2,bounds(t.toggle).centerX(),1);
            all.put("片名",bounds(t.title));all.put("状态",bounds(t.notice));
            all.put("时间",bounds(t.clock));all.put("时长",bounds(t.end));
            if(p.caption.getVisibility()==View.VISIBLE){
                Rect text=bounds(p.caption);text.bottom-=p.caption.getPaddingBottom();
                assertFalse(text.isEmpty());all.put("字幕",text);
            }
            for(String x:all.keySet())for(String y:all.keySet())if(x.compareTo(y)<0)
                assertFalse(x+" "+all.get(x)+" intersects "+y+" "+all.get(y),Rect.intersects(all.get(x),all.get(y)));
        }
    }
    @Test public void detachedTransportGeometry()throws Exception{
        ActivityController<MainActivity> c=Robolectric.buildActivity(MainActivity.class);
        MainActivity a=c.create().get();int count=0;
        try{
            for(Design d:Design.values()){
                DetachedPlayer test=new DetachedPlayer(a,d);
                for(int[] size:new int[][]{{244,232},{280,258},{288,232},{320,258},{352,232},{360,258},{392,258},
                        {412,258},{580,326},{320,188,1},{480,220,1},{568,320,1},{611,320,1},{612,320,1},
                        {640,360,1},{780,360,1},{980,480,1},{360,232}}){
                    try{test.checkLayout(size[0],size[1],size.length==3);count++;}
                    catch(AssertionError error){throw new AssertionError(d+" "+Arrays.toString(size)+" "+error.getMessage(),error);}
                }
            }
        }finally{a.engine.player=null;c.destroy();}
        assertEquals(36,count);
        pass(count+" detached player layouts, touch bounds, non-overlap, labels, subtitles and orientation changes");
    }
    @Test public void detachedTransportStates()throws Exception{
        ActivityController<MainActivity> c=Robolectric.buildActivity(MainActivity.class);
        MainActivity a=c.create().get();
        try{
            for(Design d:Design.values()){
                DetachedPlayer test=new DetachedPlayer(a,d);
                PlayerPage p=test.p;Playback e=p.e;Transport t=p.hud;
                p.update();test.measure(780,360,true);
                assertFalse(p.shot.available());assertNull(p.shot.pending);assertFalse(p.shot.copying);
                assertFalse(t.capture.isEnabled());assertFalse(p.save.isEnabled());
                assertTrue(t.seek.isEnabled());assertTrue(t.forward.isEnabled());assertTrue(t.rewind.isEnabled());
                assertEquals(5000,t.seek.getProgress());assertEquals(7500,t.seek.getSecondaryProgress());
                assertEquals("1:20:00",t.clock.getText().toString());assertEquals("2:40:00",t.end.getText().toString());
                assertFalse(t.cc.isSelected());assertEquals("播放",t.toggle.getContentDescription());
                e.embeddedLabel="简体中文 CC";e.intent.start(true);p.rateIndex=4;p.speed=PlayerPage.SPEEDS[4];
                p.update();assertEquals("暂停",t.toggle.getContentDescription());assertTrue(t.cc.isSelected());
                assertTrue(t.cc.getContentDescription().toString().contains("简体中文 CC"));assertTrue(p.subtitle.isSelected());
                assertTrue(t.rate.isSelected());assertEquals("1.5×",t.rate.getText().toString());
                p.dragging=true;t.seek.setProgress(1234);p.update();assertEquals(1234,t.seek.getProgress());
                p.dragging=false;e.embeddedLabel="";test.state=androidx.media3.common.Player.STATE_ENDED;
                p.update();assertEquals("重新播放",t.toggle.getContentDescription());assertEquals(5000,t.seek.getProgress());
                assertFalse(t.cc.isSelected());
                e.failed=true;p.update();assertEquals("重试播放",t.toggle.getContentDescription());
                assertFalse(t.seek.isEnabled());assertFalse(t.forward.isEnabled());assertFalse(t.rewind.isEnabled());
                assertFalse(t.capture.isEnabled());assertNull(p.shot.pending);
            }
        }finally{a.engine.player=null;c.destroy();}
        pass("detached player states in both themes, disabled capture, subtitle, speed, retry and stale progress");
    }
    @Test public void qualitySelectionAndTranslation()throws Exception{
        ActivityController<MainActivity> controller=Robolectric.buildActivity(MainActivity.class);
        MainActivity a=controller.create().get();
        Playback e=a.engine;
        try{
            prefs.edit().putBoolean("online",true).putBoolean("sourcesChosen",true)
                .putStringSet("sourcesSelected",Collections.singleton(MainActivity.sourceKey(a.availableProviders.getJSONObject(0)))).commit();
            a.refreshProviders();
            Film btFilm=new Film(new JSONObject().put("id","btplay:test").put("pending",true)
                .put("title","BT 样片").put("sources",new JSONArray().put(new JSONObject().put("url","bt:///video"))));
            e.prepareBt(btFilm,"magnet:test");
            assertEquals(1,e.tracks.size());assertTrue(e.manual);assertFalse(e.strict);
            assertEquals("bt:///video",e.tracks.get(0).url);
            assertFalse(btFilm.bookmark().data.toString().contains("magnet:"));
            e.release();assertNull(e.magnet);assertTrue(e.tracks.isEmpty());
            long[] landed={-1},duration={6600000L};boolean[] running={false};
            Class<?> type=androidx.media3.exoplayer.ExoPlayer.class;
            e.player=(androidx.media3.exoplayer.ExoPlayer)java.lang.reflect.Proxy.newProxyInstance(type.getClassLoader(),
                new Class<?>[]{type},(proxy,method,args)->{
                    switch(method.getName()){
                        case "getDuration":return duration[0];
                        case "getCurrentPosition":return Math.min(123456L,duration[0]);
                        case "getMediaItemCount":return 1;
                        case "getPlaybackState":return androidx.media3.common.Player.STATE_READY;
                        case "getTrackSelectionParameters":return androidx.media3.common.TrackSelectionParameters.DEFAULT;
                        case "setMediaSource":landed[0]=(long)args[1];return null;
                        case "setPlayWhenReady":running[0]=(boolean)args[0];return null;
                        case "setTrackSelectionParameters":case "stop":case "clearMediaItems":case "prepare":return null;
                        default:throw new AssertionError("unexpected player call "+method.getName());
                    }
                });
            JSONObject video=new JSONObject().put("provider","fixture").put("community",true)
                .put("verifiedAt",System.currentTimeMillis()).put("durationSeconds",6600).put("codec","H.264");
            JSONObject low=new JSONObject(video.toString()).put("url","https://example.com/low.mp4").put("width",1280).put("height",720);
            JSONObject high=new JSONObject(video.toString()).put("url","https://example.com/high.mp4").put("width",2560).put("height",1440);
            JSONObject film=new JSONObject().put("id","web:test").put("title","样片").put("year",2000)
                .put("durationSeconds",6600).put("sources",new JSONArray().put(low));
            e.film=new Film(film);
            e.capability.put("video/avc1280x720@24.0-falsefalsefalse",true);
            e.capability.put("video/avc2560x1440@24.0-falsefalsefalse",true);
            e.active=e.ready=e.started=true;e.intent.start(true);e.quality=Quality.AUTO;
            e.current=e.film.sources.get(0);e.tracks.add(e.current);e.tried.add(e.current.key());
            assertFalse(e.tryQuality(Quality.UHD));assertEquals(-1L,landed[0]);
            e.addVerified(new Film(new JSONObject(film.toString()).put("sources",new JSONArray().put(high))));
            assertEquals(2,e.tracks.size());assertTrue(e.upgradeAt>0);
            e.upgradeAt=1;e.stall();
            assertEquals(123456L,landed[0]);assertEquals(1440,e.current.score());
            assertFalse(running[0]);assertTrue(e.checking);
            e.onVideoSizeChanged(new androidx.media3.common.VideoSize(2560,1440));
            assertTrue(running[0]);assertTrue(e.tryQuality(Quality.STANDARD));assertTrue(e.strict);
            assertFalse(running[0]);assertTrue(e.checking);
            e.onVideoSizeChanged(new androidx.media3.common.VideoSize(1280,720));
            assertTrue(running[0]);assertFalse(e.checking);
            JSONObject uhd=new JSONObject(video.toString()).put("url","https://example.com/highest.mp4").put("width",3840).put("height",2160);
            e.capability.put("video/avc3840x2160@24.0-falsefalsefalse",true);
            e.addVerified(new Film(new JSONObject(film.toString()).put("sources",new JSONArray().put(uhd))));
            e.upgradeAt=1;e.stall();
            assertEquals(720,e.current.score());assertTrue(running[0]);
            e.onVideoSizeChanged(new androidx.media3.common.VideoSize(3840,2160));
            assertFalse(running[0]);assertTrue(e.checking);assertTrue(e.reason.contains("720p"));
            e.onVideoSizeChanged(new androidx.media3.common.VideoSize(1280,720));
            assertFalse(running[0]);assertTrue(e.checking);assertTrue(e.rejected);
            assertEquals("4K",e.current.quality());
            e.intent.pause();e.fallback();assertTrue(e.failed);assertTrue(e.reason.contains("720p"));
            assertTrue(e.tryQuality(Quality.QHD));assertEquals(123456L,landed[0]);
            assertFalse(e.wantsPlayback());e.onVideoSizeChanged(new androidx.media3.common.VideoSize(2560,1440));
            assertFalse(running[0]);assertEquals("2K",e.qualityName());
            e.wanted=Quality.UHD;e.upgradeAt=1;e.intent.start(true);
            e.switchTo(e.tracks.indexOf(e.current));Source chosen=e.current;
            JSONObject late=new JSONObject(uhd.toString()).put("url","https://example.com/late.mp4");
            e.addVerified(new Film(new JSONObject(film.toString()).put("sources",new JSONArray().put(late))));
            e.stall();assertTrue(e.manual);assertNull(e.wanted);assertSame(chosen,e.current);
            assertTrue(e.tryQuality(Quality.UHD));assertEquals(123456L,landed[0]);
            duration[0]=120000L;e.ready=true;
            e.onVideoSizeChanged(new androidx.media3.common.VideoSize(3840,2160));
            assertEquals(123456L,e.position());
            assertFalse(running[0]);assertTrue(e.checking);assertTrue(e.reason.contains("片长"));
            assertEquals(123456L,landed[0]);
            JSONObject master=new JSONObject(low.toString()).put("url","https://example.com/root.m3u8").put("variant","720");
            JSONObject shortCut=new JSONObject(master.toString()).put("variant","4K").put("width",3840).put("height",2160)
                .put("durationSeconds",120);
            e.tracks.clear();e.current=new Source(master);e.tracks.add(e.current);e.ready=e.started=false;e.checkpoint=0;
            e.addVerified(new Film(new JSONObject(film.toString()).put("sources",new JSONArray().put(shortCut))));
            assertEquals(1,e.tracks.size());e.tracks.add(new Source(shortCut));
            assertFalse(e.tryQuality(Quality.UHD));assertEquals(720,e.current.score());
            List<Captions.Line> lines=Arrays.asList(new Captions.Line(20,100,"First"),new Captions.Line(101,300,"Next"),
                new Captions.Line(400,600,"https://hidden.example.com/"),new Captions.Line(30000,40000,"Far"));
            Map<String,String> cache=Collections.singletonMap("First","第一句");
            assertEquals(Collections.singletonList("Next"),CaptionTranslator.pending("First",lines,50,cache,true));
            assertEquals(Collections.singletonList("Far"),CaptionTranslator.pending("Far",lines,30001,cache,true));
            e.subtitle=-3;assertFalse(e.translatable());assertFalse(e.onlineText());
            e.subtitle=-2;e.current=new Source(high);
            JSONObject cc=new JSONObject().put("label","English CC").put("url","https://archive.org/download/test/en.srt").put("language","en");
            JSONObject local=new JSONObject().put("label","简体中文 · 机翻").put("url","subtitles/test.zh.vtt").put("language","zh-Hans");
            e.film=new Film(new JSONObject().put("id","archive:test").put("subtitles",new JSONArray().put(cc)));
            e.localTrack=0;assertTrue(e.translatable());assertTrue(e.onlineText());assertEquals("en",e.language());
            e.film=new Film(new JSONObject().put("id","archive:test").put("subtitles",new JSONArray().put(cc).put(local)));
            assertEquals(1,Captions.preferred(e.film.subtitles));assertTrue(e.nativeChinese());assertFalse(e.translatable());
            e.localTrack=1;assertFalse(e.onlineText());
            e.brokenCaptions.add(1);e.localTrack=Captions.preferred(e.film.subtitles,e.brokenCaptions);
            assertEquals(0,e.localTrack);assertTrue(e.translatable());assertTrue(e.onlineText());
            e.brokenCaptions.add(0);assertEquals(-1,Captions.preferred(e.film.subtitles,e.brokenCaptions));
            pass("fake player late upgrade, same-master trailer rejection, manual choice protected, strict 720p, saved position, pause and CC fallback");
        }finally{e.player=null;e.active=false;controller.destroy();}
    }
    @Test public void translatedCcTimingAndCancellation()throws Exception{
        ActivityController<MainActivity> controller=Robolectric.buildActivity(MainActivity.class);
        MainActivity a=controller.create().get();
        Playback e=a.engine;
        List<List<String>> calls=new java.util.concurrent.CopyOnWriteArrayList<>();
        int[] cancelled={0};
        CaptionTranslator translator=new CaptionTranslator(e,url->new CaptionTranslator.Service(){
            public List<String> apply(Context context,String lang,List<String> cues){
                calls.add(cues);
                if(!lang.equals("en")||cues.size()!=2)throw new IllegalArgumentException();
                return Arrays.asList("第一句","第二句");
            }
            public void cancel(){cancelled[0]++;}
        });
        try{
            a.foreground=true;e.intent.start(true);e.started=e.active=true;
            e.current=new Source(new JSONObject().put("url","https://example.com/v.mp4"));
            JSONObject cc=new JSONObject().put("label","English CC").put("language","en").put("url","https://archive.org/download/test/test.en.srt");
            e.film=new Film(new JSONObject().put("id","archive:test").put("subtitles",new JSONArray().put(cc)));
            e.localTrack=0;
            List<Captions.Line> rows=Arrays.asList(new Captions.Line(100,400,"First"),new Captions.Line(700,850,"Second"),
                new Captions.Line(1000,1300,"https://video.example.com/private"));
            assertEquals("First",translator.display("First",rows,200));assertTrue(calls.isEmpty());
            translator.start("https://example.com/translate",e.translationKey());
            assertEquals("First",translator.display("First",rows,200));
            e.fetch.shutdown();assertTrue(e.fetch.awaitTermination(3,java.util.concurrent.TimeUnit.SECONDS));
            Shadows.shadowOf(Looper.getMainLooper()).idle();
            assertEquals(Collections.singletonList(Arrays.asList("First","Second")),calls);
            assertEquals("第一句",translator.display(Captions.at(rows,200),rows,200));
            assertEquals("",translator.display(Captions.at(rows,550),rows,550));
            assertEquals("第二句",translator.display(Captions.at(rows,750),rows,750));
            translator.seek();assertEquals(1,cancelled[0]);
            assertEquals("第一句",translator.display(Captions.at(rows,200),rows,200));
            e.subtitle=-3;
            assertEquals("First",translator.display("First",rows,200));assertEquals(2,cancelled[0]);
            assertEquals("关",translator.label());assertEquals(1,calls.size());
            // API uses only the explicitly selected track, including imported text.
            Playback apiPlayer=new Playback(a,a.library);
            apiPlayer.active=apiPlayer.started=true;apiPlayer.intent.start(true);
            apiPlayer.subtitle=-3;apiPlayer.film=e.film;apiPlayer.checkpoint=200;
            List<Captions.Line> apiRows=Arrays.asList(new Captions.Line(100,400,"First"),
                new Captions.Line(700,850,"Second"),new Captions.Line(1100,1300,"中文字幕"),
                new Captions.Line(9000,9200,"After silence"));
            apiPlayer.imported=apiRows;
            TranslationProfiles.Profile profile=new TranslationProfiles.Profile("","Test","https://example.com/v1","test-model","test-key");
            List<List<String>> apiCalls=new java.util.concurrent.CopyOnWriteArrayList<>();
            java.util.concurrent.CountDownLatch firstDone=new java.util.concurrent.CountDownLatch(1),
                secondStarted=new java.util.concurrent.CountDownLatch(1),release=new java.util.concurrent.CountDownLatch(1);
            int[] apiCancelled={0};
            CaptionTranslator api=new CaptionTranslator(apiPlayer,url->null,p->new CaptionTranslator.Service(){
                public List<String> apply(Context context,String lang,List<String> batch){
                    apiCalls.add(new ArrayList<>(batch));
                    if(apiCalls.size()==1){firstDone.countDown();return Arrays.asList("第一句","第二句");}
                    secondStarted.countDown();
                    try{release.await();}catch(InterruptedException ignored){}
                    return Collections.singletonList("过期译文");
                }
                public void cancel(){apiCancelled[0]++;}
            });
            try{
                assertEquals("First",api.display("First",apiRows,200));assertTrue(apiCalls.isEmpty());
                api.startApi(profile,apiPlayer.translationKey());
                assertTrue(api.label().contains("Test"));
                assertEquals("First",api.display("First",apiRows,200));
                assertTrue(firstDone.await(3,java.util.concurrent.TimeUnit.SECONDS));
                // The worker posts its result to the paused main looper.
                for(int wait=0;wait<100;wait++){
                    Shadows.shadowOf(Looper.getMainLooper()).idle();
                    if("第一句".equals(api.display("First",apiRows,200)))break;
                    Thread.sleep(10);
                }
                assertEquals(Collections.singletonList(Arrays.asList("First","Second")),apiCalls);
                assertEquals("第一句",api.display("First",apiRows,200));
                assertEquals("第二句",api.display("Second",apiRows,750));
                List<Captions.Line> late=Collections.singletonList(new Captions.Line(3000,5000,"Late"));
                apiPlayer.checkpoint=3200;
                assertEquals("Late",api.display("Late",late,3200));
                assertTrue(secondStarted.await(3,java.util.concurrent.TimeUnit.SECONDS));
                apiPlayer.intent.pause();api.pause();release.countDown();
                apiPlayer.fetch.shutdown();assertTrue(apiPlayer.fetch.awaitTermination(3,java.util.concurrent.TimeUnit.SECONDS));
                Shadows.shadowOf(Looper.getMainLooper()).idle();
                assertTrue(apiCancelled[0]>0);assertEquals("Late",api.display("Late",late,3200));
            }finally{release.countDown();api.close();apiPlayer.fetch.shutdownNow();}
            pass("simulated timed CC translation, no requests before consent, no URL text, cache, seek and track cancellation");
        }finally{translator.close();a.foreground=e.active=false;controller.destroy();}
    }
    @Test public void embeddedSubtitleSelection()throws Exception{
        ActivityController<MainActivity> c=Robolectric.buildActivity(MainActivity.class);
        MainActivity a=c.create().start().resume().get();
        Playback e=a.engine;
        try{
            List<androidx.media3.common.Tracks.Group> groups=new ArrayList<>();
            for(String language:new String[]{"en","zh-Hant","zh-Hans"}){
                androidx.media3.common.Format fmt=new androidx.media3.common.Format.Builder()
                    .setSampleMimeType("text/vtt").setLanguage(language).build();
                groups.add(new androidx.media3.common.Tracks.Group(new androidx.media3.common.TrackGroup(language,fmt),false,
                    new int[]{androidx.media3.common.C.FORMAT_HANDLED},new boolean[]{false}));
            }
            for(String language:new String[]{"zh","en","fr"}){
                androidx.media3.common.Format audio=new androidx.media3.common.Format.Builder()
                    .setSampleMimeType("audio/mp4a-latm").setLanguage(language).setChannelCount(2).build();
                int support=language.equals("fr")?androidx.media3.common.C.FORMAT_UNSUPPORTED_TYPE:androidx.media3.common.C.FORMAT_HANDLED;
                groups.add(new androidx.media3.common.Tracks.Group(new androidx.media3.common.TrackGroup("a-"+language,audio),false,
                    new int[]{support},new boolean[]{language.equals("zh")}));
            }
            androidx.media3.common.Tracks tracks=new androidx.media3.common.Tracks(groups);
            androidx.media3.common.TrackSelectionParameters[] current={androidx.media3.common.TrackSelectionParameters.DEFAULT};
            Class<?> type=androidx.media3.exoplayer.ExoPlayer.class;
            e.player=(androidx.media3.exoplayer.ExoPlayer)java.lang.reflect.Proxy.newProxyInstance(type.getClassLoader(),
                new Class<?>[]{type},(proxy,method,args)->{
                    switch(method.getName()){
                        case "getCurrentTracks":return tracks;
                        case "getCurrentCues":return androidx.media3.common.text.CueGroup.EMPTY_TIME_ZERO;
                        case "getTrackSelectionParameters":return current[0];
                        case "setTrackSelectionParameters":current[0]=(androidx.media3.common.TrackSelectionParameters)args[0];return null;
                        default:throw new AssertionError(method.getName());
                    }
                });
            e.film=new Film(new JSONObject().put("title","fixture"));e.active=true;
            e.loadSubtitle(-2);
            assertTrue(current[0].disabledTrackTypes.contains(androidx.media3.common.C.TRACK_TYPE_TEXT));
            e.started=true;e.loadSubtitle(-2);
            assertFalse(current[0].disabledTrackTypes.contains(androidx.media3.common.C.TRACK_TYPE_TEXT));
            assertEquals(3,e.embedded.size());assertEquals(e.embedded.get(2).label,e.embeddedLabel);
            assertTrue(current[0].overrides.containsKey(groups.get(2).getMediaTrackGroup()));
            List<Playback.AudioTrack> audio=Playback.audioTracks(tracks);
            assertEquals(2,audio.size());assertTrue(audio.get(0).active);assertFalse(audio.get(1).active);
            assertFalse(e.manualAudio());assertTrue(e.chooseAudio(audio.get(1)));assertTrue(e.manualAudio());
            assertTrue(current[0].overrides.containsKey(groups.get(4).getMediaTrackGroup()));
            assertTrue(current[0].overrides.containsKey(groups.get(2).getMediaTrackGroup()));
            e.embeddedChoice=e.embedded.get(0).label;e.loadSubtitle(-4);
            assertTrue(current[0].overrides.containsKey(groups.get(4).getMediaTrackGroup()));
            e.paused=true;assertFalse(e.chooseAudio(null));e.paused=false;
            assertTrue(e.chooseAudio(null));assertFalse(e.manualAudio());assertFalse(current[0].overrides.containsKey(groups.get(4).getMediaTrackGroup()));
            assertTrue(current[0].overrides.containsKey(groups.get(0).getMediaTrackGroup()));
            assertEquals(7,PlayerPage.SPEEDS.length);assertEquals(PlayerPage.SPEEDS.length,PlayerPage.RATES.length);
            assertEquals(1.0f,PlayerPage.SPEEDS[2],0f);
            for(int n=1;n<PlayerPage.SPEEDS.length;n++)assertTrue(PlayerPage.SPEEDS[n-1]<PlayerPage.SPEEDS[n]);
            assertEquals(e.embeddedChoice,e.embeddedLabel);
            androidx.media3.common.text.Cue cue=new androidx.media3.common.text.Cue.Builder().setText("cc").build();
            e.onCues(new androidx.media3.common.text.CueGroup(Collections.singletonList(cue),1));
            assertEquals("cc",e.caption(1));
            assertTrue(e.nativeChinese());assertEquals("en",e.language());assertFalse(e.translatable());
            e.embedded.removeIf(t->!t.label.equals(e.embeddedLabel));
            e.current=new Source(new JSONObject().put("url","https://example.com/film.mp4"));
            assertTrue(e.translatable());assertTrue(e.onlineText());
            e.onCues(androidx.media3.common.text.CueGroup.EMPTY_TIME_ZERO);assertEquals("",e.caption(1500));
            e.loadSubtitle(-1);assertEquals("",e.caption(1));
            assertTrue(current[0].disabledTrackTypes.contains(androidx.media3.common.C.TRACK_TYPE_TEXT));
            e.imported=Captions.parse("00:00:00,000 --> 00:00:02,000\n中");e.loadSubtitle(-3);
            e.subtitleOffset=500;assertEquals("",e.caption(499));assertEquals("中",e.caption(500));
            JSONObject absent=new JSONObject().put("url","subtitles/modern/missing-fixture.zh.vtt")
                .put("language","zh-Hans").put("label","简体中文");
            e.film=new Film(new JSONObject().put("id","modern:fixture").put("subtitles",new JSONArray().put(absent)));
            e.loadSubtitle(-2);assertEquals(0,e.localTrack);
            e.fetch.shutdown();assertTrue(e.fetch.awaitTermination(3,java.util.concurrent.TimeUnit.SECONDS));
            Shadows.shadowOf(Looper.getMainLooper()).idle();
            assertEquals(-1,e.localTrack);assertTrue(e.brokenCaptions.contains(0));
            assertEquals(e.embedded.get(2).label,e.embeddedLabel);
            assertTrue(current[0].overrides.containsKey(groups.get(2).getMediaTrackGroup()));
            pass("Media3 audio and text selection, unsupported tracks, CC fallback, import offset and playback rates");
        }finally{e.player=null;e.active=false;c.pause().stop().destroy();}
    }
    @Test public void privateLibraryAndPlaybackSelection()throws Exception {
        ActivityController<MainActivity> c=Robolectric.buildActivity(MainActivity.class);
        MainActivity a=c.create().start().resume().get();
        try{
            Film local=null,offline=null;
            for(Film f:a.catalog){
                if(f.title.equals("小城之春")&&f.year==1948)local=f;
                if(f.id.equals("dailydweebs"))offline=f;
            }
            assertNotNull(local);assertNotNull(offline);
            long now=System.currentTimeMillis();
            JSONObject source=new JSONObject().put("url","https://example.invalid/watch.m3u8").put("provider","fixture")
                .put("community",true).put("verifiedAt",now).put("durationSeconds",5626).put("width",1920).put("height",1080);
            Film online=new Film(new JSONObject().put("id","web:test").put("title",local.title).put("year",1948)
                .put("durationSeconds",5626).put("sources",new JSONArray().put(source)));
            Film combined=local.merge(online);
            assertEquals(local.sources.size()+1,Routes.choose(a.catalog,combined,true,now).playable.sources.size());
            assertSame(local,Routes.choose(a.catalog,combined,false,now).playable);
            assertSame(local,Routes.choose(a.catalog,combined,true,now+180000).playable);
            String legacy=new JSONArray().put(combined.data).toString();
            assertTrue(prefs.edit().putString("saved",legacy).putString("recent",legacy).commit());
            Library migrated=new Library(prefs,a.catalog);
            assertFalse(prefs.getString("saved","").contains("example.invalid"));
            assertFalse(prefs.getString("recent","").contains("example.invalid"));
            assertTrue(migrated.saved(local));assertSame(local,Routes.choose(a.catalog,migrated.recent.get(local.key()),false,now).playable);
            migrated.save(local,90000,5626);
            assertEquals(90000,new Library(prefs,a.catalog).position(local));
            assertSame(Quality.HD,a.library.quality());assertFalse(a.library.fixedQuality());
            a.library.quality(Quality.UHD);assertTrue(a.library.fixedQuality());
            assertSame(Quality.UHD,new Library(prefs,a.catalog).quality());
            Playback player=a.engine;
            for(Quality grade:Quality.FILTERS){
                Film choice=a.discovery.byQuality.get(grade).get(0);
                assertFalse(player.reuseOrPrepare(choice,grade));
                assertSame(grade,player.quality);assertTrue(player.strict);assertTrue(grade.matches(player.tracks.get(0)));
                assertSame(Quality.UHD,a.library.quality());assertTrue(a.library.fixedQuality());
            }
            player.reuseOrPrepare(local,null);assertSame(Quality.UHD,player.quality);
            player.release();
            List<Source> sorted=new ArrayList<>(offline.sources);Quality.AUTO.sort(sorted,offline.seconds);
            assertTrue(sorted.get(0).offline());
            Source uhd=new Source(new JSONObject().put("width",3840).put("height",1608));
            Source hd=new Source(new JSONObject().put("width",1920).put("height",1080));
            sorted=new ArrayList<>(Arrays.asList(uhd,hd));
            Quality.HD.sort(sorted,100);assertSame(hd,sorted.get(0));
            Quality.AUTO.sort(sorted,100);assertSame(uhd,sorted.get(0));
            Scrub scrub=new Scrub();int prev=scrub.request(60000),last=scrub.request(30000);
            assertEquals(-1,scrub.send(prev,1000));assertEquals(30000,scrub.send(last,1001));
            assertEquals(30000,scrub.visible(60000,1100));assertEquals(30200,scrub.visible(30200,1300));
        }finally{c.pause().stop().destroy();}
        pass("Android JSON and SharedPreferences, local/online/expired routes, privacy migration, progress, ranking, stale seek suppression");
    }
}
