package app.togata;

import android.app.Application;
import android.content.*;
import android.content.pm.*;
import android.content.res.AssetFileDescriptor;
import android.os.*;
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
        assertEquals("1.2.1",pkg.versionName);assertEquals(6,pkg.versionCode);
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
    @Test public void lifecycleAndPreferences()throws Exception {
        for(String old:new String[]{"glass","paper","material","editorial"}){
            prefs.edit().putString("appearance",old).commit();
            ActivityController<MainActivity> controller=Robolectric.buildActivity(MainActivity.class);
            MainActivity a=controller.create().start().resume().get();
            try{
                assertTrue(a.foreground);
                if(!a.material)assertSame(a.displayFace(),a.displayFace());
                assertEquals(41,a.catalog.size());
                assertEquals(1562,new JSONArray(a.asset("discover.json")).length());
                assertEquals(7,a.providers.length());
                assertFalse(a.discovery.enabled());assertNull(a.engine.player);
                String resolved=old.equals("material")?"material":"editorial";
                assertEquals(resolved,a.design.id);assertEquals(resolved,prefs.getString("appearance",""));
                Bundle state=new Bundle();controller.pause().saveInstanceState(state);
                assertFalse(a.foreground);assertEquals(a.focus,state.getInt("focus",-1));
                controller.resume();assertTrue(a.foreground);
            }finally{
                controller.pause().stop().destroy();
            }
            assertTrue(a.isDestroyed());assertTrue(a.images.isShutdown());
            assertTrue(a.searches.isShutdown());assertTrue(a.discovery.lists.isShutdown());assertTrue(a.engine.fetch.isShutdown());
        }
        pass("MainActivity lifecycle x4, saved state, API-specific setup, 41 films, 1562 discovery rows, 7 providers, persisted theme migration, shutdown");
    }
    @Test public void timedMedia()throws Exception{
        ActivityController<MainActivity> c=Robolectric.buildActivity(MainActivity.class);
        MainActivity a=c.create().start().resume().get();
        try{
            JSONArray feeds=new JSONArray(a.asset("comments.json"));
            int n=0,eligible=0;
            for(Film f:a.catalog){
                List<Comments.Feed> list=Comments.index(feeds,f,f.seconds);
                if(!list.isEmpty()&&list.get(0).matches(f.seconds))eligible++;
                int best=Captions.preferred(f.subtitles);
                for(Source s:f.subtitles)if(s.url.startsWith("subtitles/")){
                    assertFalse(Captions.parse(a.asset(s.url)).isEmpty());n++;
                    if(Captions.rank(s.label)==0)assertEquals(0,Captions.rank(f.subtitles.get(best).label));
                }
            }
            assertTrue(eligible>0);assertTrue(n>=22);
            Set<Long> matchedIds=new HashSet<>();
            List<Film> all=new ArrayList<>(a.catalog);
            JSONArray titles=new JSONArray(a.asset("discover.json"));
            for(int i=0;i<titles.length();i++)all.add(new Film(titles.getJSONObject(i)));
            for(Film film:all){
                for(Comments.Feed entry:Comments.index(feeds,film,film.seconds))matchedIds.add(entry.cid);
            }
            assertEquals(feeds.length(),matchedIds.size());
            Comments.Shelves shelves=new Comments.Shelves(a.catalog,all.subList(a.catalog.size(),all.size()),feeds);
            assertEquals(11,shelves.captions.size());assertEquals(32,shelves.indexed.size());
            assertEquals(32,shelves.indexed.stream().map(Film::key).distinct().count());
            List<Comments.Item> items=Comments.parse("<i><d p=\"1.125,1,25,16777215\">&amp;</d></i>".getBytes("UTF-8"));
            assertEquals(1125L,items.get(0).ms);assertEquals("&",items.get(0).text);
            assertEquals(1,Comments.parse("{\"comments\":[{\"p\":\"0,1,123\",\"m\":\"a\"}]}".getBytes("UTF-8")).size());
            Film sample=a.catalog.get(0);
            List<Comments.Feed> matched=Comments.index(feeds,sample,263);
            assertFalse(matched.isEmpty());assertTrue(matched.get(0).matches(263));
            assertFalse(matched.get(0).matches(310));
            pass("APK timed media, "+matchedIds.size()+" linked IDs, "+eligible+" duration matches from the offline catalogue, "+n+" bundled tracks, XML and JSON parsing, Chinese preferred");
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
            e.embeddedChoice=e.embedded.get(0).label;e.loadSubtitle(-4);
            assertEquals(e.embeddedChoice,e.embeddedLabel);
            androidx.media3.common.text.Cue cue=new androidx.media3.common.text.Cue.Builder().setText("cc").build();
            e.onCues(new androidx.media3.common.text.CueGroup(Collections.singletonList(cue),1));
            assertEquals("cc",e.caption(1));
            e.loadSubtitle(-1);assertEquals("",e.caption(1));
            assertTrue(current[0].disabledTrackTypes.contains(androidx.media3.common.C.TRACK_TYPE_TEXT));
            e.imported=Captions.parse("00:00:00,000 --> 00:00:02,000\n中");e.loadSubtitle(-3);
            e.subtitleOffset=500;assertEquals("",e.caption(499));assertEquals("中",e.caption(500));
            pass("Media3 supported text groups, Simplified/Traditional/English selection, off, import and offset, simulated player");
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
            assertTrue(Collections.min(offline.sources,Source.order(Integer.MAX_VALUE)).offline());
            Source uhd=new Source(new JSONObject().put("width",3840).put("height",1608));
            Source hd=new Source(new JSONObject().put("width",1920).put("height",1080));
            assertTrue(Source.order(1080).compare(uhd,hd)>0);
            assertTrue(Source.order(Integer.MAX_VALUE).compare(uhd,hd)<0);
            Scrub scrub=new Scrub();int prev=scrub.request(60000),last=scrub.request(30000);
            assertEquals(-1,scrub.send(prev,1000));assertEquals(30000,scrub.send(last,1001));
            assertEquals(30000,scrub.visible(60000,1100));assertEquals(30200,scrub.visible(30200,1300));
        }finally{c.pause().stop().destroy();}
        pass("Android JSON and SharedPreferences, local/online/expired routes, privacy migration, progress, ranking, stale seek suppression");
    }
}
