package app.togata;
import org.json.*;
import java.io.*;
import java.net.*;
import java.nio.file.*;
import java.nio.charset.StandardCharsets;
import java.util.*;
import java.util.concurrent.*;
import android.content.SharedPreferences;

public final class Checks {
    static int count;
    static Path content;
    static void ok(boolean condition){if(!condition)throw new AssertionError("Failed at "+count);count++;}
    static JSONArray json(String name)throws IOException{
        return new JSONArray(new String(Files.readAllBytes(content.resolve(name+".json")),StandardCharsets.UTF_8));
    }
    static Stream manifest(String key)throws Exception{
        StringBuilder body=new StringBuilder("#EXTM3U\n#EXT-X-TARGETDURATION:10\n"+key+"\n");
        for(int i=0;i<120;i++)body.append("#EXTINF:10,\n../s"+i+".ts\n");
        return new Stream("https://cdn.example.com/a/list.m3u8",Stream.lines(body+"#EXT-X-ENDLIST"));
    }
    static SharedPreferences memory(Map<String,String> data){
        return (SharedPreferences)java.lang.reflect.Proxy.newProxyInstance(Checks.class.getClassLoader(),
            new Class<?>[]{SharedPreferences.class,SharedPreferences.Editor.class},(proxy,method,args)->{
                switch(method.getName()){
                    case "getString":return data.getOrDefault(args[0],(String)args[1]);
                    case "putString":data.put((String)args[0],(String)args[1]);return proxy;
                    case "edit":return proxy;
                    case "apply":return null;
                    default:throw new AssertionError(method);
                }
            });
    }
    static void regression(Find find,JSONObject row,Film a)throws Exception{
        long now=System.currentTimeMillis();
        List<Film> catalog=new ArrayList<>();
        JSONArray films=json("classics");
        for(int i=0;i<films.length();i++)catalog.add(new Film(films.getJSONObject(i)));
        Film local=Routes.local(catalog,a);
        ok(local!=null&&local.year==1948&&local.seconds==5596);
        JSONObject line=new JSONObject(a.sources.get(0).data.toString()).put("community",true)
            .put("verifiedAt",now).put("durationSeconds",5663);
        Film pure=new Film(new JSONObject(a.data.toString()).put("durationSeconds",5663).put("sources",new JSONArray().put(line)));
        Film mixed=local.merge(pure);
        ok(mixed.sources.size()==local.sources.size()+1);
        ok(Routes.choose(catalog,mixed,false,now).playable==local);
        ok(Routes.choose(catalog,pure,false,now).playable==local);
        ok(Routes.choose(catalog,mixed,true,now).playable.sources.size()==mixed.sources.size());
        ok(Routes.choose(catalog,mixed,true,now-1).playable==local);
        Routes expired=Routes.choose(catalog,mixed,true,now+180000);
        ok(expired.playable==local&&expired.lookup.pending()&&expired.lookup.sources.isEmpty());
        ok(Routes.choose(catalog,local,true,now).lookup==null);
        Film other=new Film(new JSONObject(pure.data.toString()).put("id","web:other").put("title","另一部"));
        Routes off=Routes.choose(catalog,other,false,now);
        ok(off.playable==null&&off.lookup==null);
        Routes stale=Routes.choose(catalog,other,true,now+180000);
        ok(stale.playable==null&&stale.lookup.sources.isEmpty());
        Film wrongCut=new Film(new JSONObject(pure.data.toString()).put("sources",new JSONArray().put(
            new JSONObject(line.toString()).put("durationSeconds",6776))));
        ok(local.merge(wrongCut).sources.size()==local.sources.size());
        ok(Routes.choose(catalog,wrongCut,true,now).playable==local);
        Map<String,String> data=new HashMap<>();
        data.put("saved",new JSONArray().put(mixed.data).put(other.data).toString());
        data.put("recent",new JSONArray().put(mixed.data).toString());
        Library lib=new Library(memory(data),catalog);
        ok(!data.toString().contains("one.m3u8")&&!data.toString().contains("verifiedAt"));
        ok(Routes.choose(catalog,lib.recent.get(local.key()),false,now).playable==local);
        ok(Routes.choose(catalog,lib.favorites.get(local.key()),true,now).lookup!=null);
        lib.toggle(other);lib.toggle(other);lib.watched(other);
        lib=new Library(memory(data),catalog);
        ok(lib.saved(other)&&lib.recent.size()==2&&lib.recent.get(other.key()).sources.isEmpty());
        Library restored=new Library(memory(Collections.unmodifiableMap(data)),catalog);
        ok(restored.saved(other)&&restored.recent.size()==2);
        ok(Routes.choose(catalog,lib.recent.get(other.key()),false,now).playable==null);
        ok(!data.toString().contains("one.m3u8"));
        for(String raw:new String[]{"","119481","1948/2002","2098","0"})
            ok(find.parse(new JSONObject(row.toString()).put("vod_year",raw))==null);
        for(String raw:new String[]{"https://example.net/","file:///sdcard/p.mp4","C:\\Users\\name",
                "example.org","\\\\host\\folder","/home/me","a%2fb","http%253a%252f%252fexample",
                "magnet:?xt=123","test@domain.cn","片名\nsecret","127.0.0.1","../private","content://films/1"})
            ok(!MovieQuery.safe(raw));
        for(String raw:new String[]{"小城之春（1948）","奇迹","流浪地球2","Dogman","2012","The Dark Knight"})
            ok(MovieQuery.safe(raw));
        List<Film> seeds=new ArrayList<>();
        JSONArray all=json("discover");
        for(int i=0;i<all.length();i++)seeds.add(new Film(all.getJSONObject(i)));
        for(String q:new String[]{"奇迹","奇迹 2011","Dogman"})ok(new MovieQuery(q).lookup(q,catalog,seeds).equals(q));
        ok(new MovieQuery("Dogman 2023").lookup("Dogman 2023",catalog,seeds).equals("狗神 2023"));
        ok(new MovieQuery("奇迹").rank(seeds.stream().filter(f->f.title.equals("奇迹")).findFirst().get())==0);
        PlayIntent intent=new PlayIntent();
        intent.start(false);ok(!intent.wantsPlayback(true,false,false));
        intent.start(true);ok(intent.wantsPlayback(true,false,false));
        intent.pause();ok(!intent.wantsPlayback(true,false,false));
        intent.start(true);ok(!intent.wantsPlayback(true,true,false)&&!intent.wantsPlayback(true,false,true));
        intent.pause();ok(!intent.wantsPlayback(true,false,false));
        System.out.println("PASS saved provider migration, disabled and expired routes, editions, aliases, private queries, play intent");
    }
    static double luminance(int color){
        double value=0;
        for(int shift:new int[]{16,8,0}){
            double c=((color>>shift)&255)/255.0;
            value+=(shift==16?.2126:shift==8?.7152:.0722)*(c<=.04045?c/12.92:Math.pow((c+.055)/1.055,2.4));
        }
        return value;
    }
    static double ratio(int x,int y){
        double a=luminance(x)+.05,b=luminance(y)+.05;return Math.max(a,b)/Math.min(a,b);
    }
    static void design(){
        Set<String> names=new HashSet<>();
        for(Design d:Design.values()){
            ok(names.add(d.id)&&Design.read(d.id)==d);
            for(int base:new int[]{d.bg,d.surface}){
                ok(ratio(d.ink,base)>=7.0);
                ok(ratio(d.dim,base)>=4.5);
                ok(ratio(d.accent,base)>=4.5);
            }
        }
        ok(names.equals(new HashSet<>(Arrays.asList("editorial","material"))));
        for(String retired:new String[]{"glass","paper","old","",null})ok(Design.read(retired)==Design.EDITORIAL);
        for(int width:new int[]{320,340,360,375,392,412,480,600,768,1024,1440}){
            int n=LayoutSpec.columns(width),poster=LayoutSpec.poster(width);
            ok(poster>=85&&n*poster+(n-1)*LayoutSpec.gutter(width)+2*LayoutSpec.margin(width)<=width);
            ok(LayoutSpec.hero(width,640)>=280&&LayoutSpec.hero(width,1080)<=488);
            ok(LayoutSpec.shelfWidth(width,true)>LayoutSpec.shelfWidth(width,false));
        }
        int sizes=0;
        for(boolean m:new boolean[]{false,true})for(int width:new int[]{244,260,280,288,296,320,352,360,391,392,420,540,579,580,640,780,980}){
            for(int height:new int[]{180,195,210,232,235,258,288,310,370,400,580,760}){
                CinemaPlan c=new CinemaPlan(width,height,m);
                ok(c.main>=48&&c.side>=48&&c.foot>=48&&c.top>=48);
                ok(c.titleSpace(width)>=70&&c.railSpace(width)>=64&&c.transportWidth()<=width);
                ok(c.centerY-c.main/2>=c.top&&c.centerY+(c.main+1)/2<=height-c.foot);
                ok(c.stacked==(m&&height>=235));
                ok(c.captionLines==1||height-c.foot-c.centerY-(c.main+1)/2>=43);
                sizes++;
            }
        }
        for(int surface:new int[]{CinemaPlan.COCOA,CinemaPlan.PLATE}){
            ok(ratio(CinemaPlan.PEACH,surface)>6);ok(ratio(CinemaPlan.CREAM,surface)>9);
            ok(ratio(CinemaPlan.QUIET,surface)>5);
        }
        ok(ratio(CinemaPlan.PEACH,CinemaPlan.ON_PEACH)>6);
        for(int w:new int[]{144,1280,1920,3840,7680})for(int mb:new int[]{48,128,256,512}){
            int h=w*9/16;long memory=mb*1024L*1024;
            int[] dims=CinemaPlan.captureSize(w,h,memory);
            ok(dims[0]<=w&&dims[1]<=h&&dims[0]>0&&dims[1]>0);
            ok((long)dims[0]*dims[1]<=Math.min(3840L*2160,memory/32));
            ok(Math.abs((double)dims[0]/dims[1]-(double)w/h)<.01);
        }
        System.out.println("PASS "+sizes+" cinema layouts, color contrast, hit targets, timing clearance and 20 memory-limited capture sizes");
        Scrub scrub=new Scrub();
        ok(scrub.visible(500,1000)==500);
        int last=0;
        for(int i=1;i<=300;i++){
            last=scrub.request(i*1000L);
            if(scrub.send(last-1,2000+i)!=-1||scrub.visible(500,2000+i)!=i*1000L)throw new AssertionError("stale seek");
        }
        ok(scrub.send(last,3000)==300000&&scrub.send(last,3010)==-1);
        ok(scrub.visible(500,3150)==300000&&scrub.visible(299200,3180)==299200);
        int old=scrub.request(120000);ok(scrub.send(old,4000)==120000);
        int latest=scrub.request(0);
        ok(scrub.visible(120100,4020)==0&&scrub.send(latest,4100)==0&&scrub.visible(120500,4300)==0);
        ok(scrub.visible(80,4400)==80);
        int dropped=scrub.request(120000);scrub.clear();ok(scrub.send(dropped,5000)==-1);
        int stalled=scrub.request(22000);ok(scrub.send(stalled,6000)==22000&&scrub.visible(400,8500)==400);
        System.out.println("PASS 2 appearance keys, legacy fallback and text contrast, 11 grid widths, 300 rapid requests and stale seek responses");
    }
    static void timedMedia()throws Exception{
        JSONArray index=json("comments");
        Film f=new Film(new JSONObject().put("id","charge").put("title","充能").put("year",2022));
        List<Comments.Feed> selected=Comments.index(index,f,263);
        ok(!selected.isEmpty()&&selected.get(0).matches(263)&&!selected.get(0).matches(310));
        ok(Comments.index(index,new Film(new JSONObject().put("title","充能").put("year",2022)),263).size()==selected.size());
        ok(Comments.index(index,new Film(new JSONObject().put("title","充能").put("year",1980)),263).isEmpty());
        ok(!selected.get(0).matches(0)&&selected.get(0).matches(268));
        long big=5_000_000_000L;
        JSONObject remote=new JSONObject().put("id","charge").put("year",2022).put("bvid","ep123").put("duration",270).put("cid",big);
        List<Comments.Feed> sorted=Comments.index(new JSONArray().put(remote).put(index.get(0)),f,270);
        ok(sorted.get(0).cid==big);
        ok(Comments.parseBv("BV1QG4y1u7Qi")[1].equals("1"));
        ok(Comments.parseBv("https://www.bilibili.com/bangumi/play/ep123")[0].equals("ep123"));
        ok(Comments.parseBv("https://www.bilibili.com/video/av12/?p=2")[0].equals("av12"));
        JSONObject episode=new JSONObject().put("id",123).put("duration",125000).put("cid",big);
        JSONObject response=new JSONObject().put("code",0).put("result",new JSONObject().put("episodes",new JSONArray().put(episode)));
        Comments.Feed ep=Comments.pagesFrom("ep123",response).get(0);
        ok(ep.duration==125&&ep.cid==big);
        ok(Comments.root("https://example.com/").equals("https://example.com/api/v2/"));
        ok(Comments.root("https://example.com/series/api/v2/").equals("https://example.com/series/api/v2/"));
        String doc="{\"animes\":[{\"animeTitle\":\"A\",\"episodes\":[{\"episodeId\":37565000123,\"episodeTitle\":\"B\"}]}]}";
        ok(Comments.episodes(new JSONObject(doc)).get(0).number==37565000123L);
        try{Comments.search("https://example.com","/tmp/file",new Net.Transfer());throw new AssertionError();}catch(IOException expected){ok(true);}
        String nested=String.join("",Collections.nCopies(50,"["));
        try{Comments.parse(nested.getBytes("UTF-8"));throw new AssertionError();}catch(IOException expected){ok(true);}
        ok(Comments.parseBv("https://www.bilibili.com/video/BV1QG4y1u7Qi/?p=7&extra=1")[1].equals("7"));
        for(String invalid:new String[]{"https://localhost/video/BV1QG4y1u7Qi","https://u@www.bilibili.com/video/BV1QG4y1u7Qi",
                "https://www.bilibili.com/video/BV1QG4y1u7Qi?p=0","http://www.bilibili.com/video/BV1QG4y1u7Qi","/tmp/file"}){
            try{Comments.parseBv(invalid);throw new AssertionError();}catch(IOException expected){ok(true);}
        }
        ok(Comments.service("https://example.com/api/v2/comment/123").endsWith("/123"));
        for(String invalid:new String[]{"http://example.com/api/v2/comment/5","https://example.com/api/v2/comment/1?key=secret",
                "https://127.0.0.1/api/v2/comment/3","https://example.com/api/v2/comment/0"}){
            try{Comments.service(invalid);throw new AssertionError();}catch(IOException expected){ok(true);}
        }
        byte[] xml=("<i><d p=\"4,1,25,255\">1</d><d p=\"NaN,1,25,255\">1</d><d p=\"1.125,5,25,123\">&amp;</d></i>").getBytes("UTF-8");
        for(boolean raw:new boolean[]{true,false}){
            ByteArrayOutputStream buf=new ByteArrayOutputStream();
            try(OutputStream out=new java.util.zip.DeflaterOutputStream(buf,new java.util.zip.Deflater(6,raw))){out.write(xml);}
            List<Comments.Item> items=Comments.parse(buf.toByteArray());
            ok(items.size()==2&&items.get(0).ms==1125&&items.get(0).mode==5&&items.get(0).text.equals("&"));
            ok(Comments.lowerBound(items,1125)==0&&Comments.lowerBound(items,1126)==1&&Comments.lowerBound(items,4001)==2);
        }
        ok(Comments.parse("{\"comments\":[{\"p\":\"0,1,123\",\"m\":\"a\"}]}".getBytes("UTF-8")).size()==1);
        try{Comments.parse("<!DOCTYPE a><a/>".getBytes("UTF-8"));throw new AssertionError();}catch(IOException expected){ok(true);}
        String srt="1\r\n00:00:00,500 --> 00:00:01,625\r\n<i>中文</i>";
        for(String encoding:new String[]{"UTF-8","UTF-16","GB18030"}){
            List<Captions.Line> lines=Captions.parse(Captions.decode(srt.getBytes(encoding)));
            ok(Captions.at(lines,500).equals("中文")&&Captions.at(lines,499).isEmpty()&&Captions.at(lines,1625).isEmpty());
        }
        ok(Captions.at(Captions.parse("WEBVTT\n\n00:00.900 --> 00:04.000 align:center\n测试"),1250).equals("测试"));
        ok(Captions.at(Captions.parse("Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\\an8}a\\Nb"),1250).equals("a\nb"));
        ok(Captions.rank("zh-Hans")<Captions.rank("zh-Hant")&&Captions.rank("繁體")<Captions.rank("CC")&&Captions.rank("CC")<Captions.rank("English"));
        String json="{\"comments\":[{\"p\":\"1.123,1,16711680,UID\",\"m\":\"甲\"},{\"p\":\"1.4,5,16711680,UID\",\"m\":\"甲\"}]}";
        List<Comments.Item> deduplicated=Comments.parse(json.getBytes("UTF-8"));
        ok(deduplicated.size()==1&&deduplicated.get(0).ms==1123&&deduplicated.get(0).color==0xffff0000);
        List<Film> local=new ArrayList<>(),featured=new ArrayList<>();
        for(String section:new String[]{"films","classics","discover"}){
            JSONArray data=json(section);
            for(int i=0;i<data.length();i++){
                Film movie=new Film(data.getJSONObject(i));
                if(section.equals("discover"))featured.add(movie.preview());else local.add(movie);
            }
        }
        featured.add(f.preview());featured.add(f.preview());
        Comments.Shelves shelves=new Comments.Shelves(local,featured,index);
        ok(shelves.captions.size()==11&&shelves.indexed.size()==32);
        ok(shelves.indexed.stream().filter(Film::pending).count()==9);
        ok(shelves.indexed.stream().filter(movie->movie.key().equals(f.key())).count()==1);
        ok(shelves.indexed.stream().filter(movie->movie.key().equals(f.key())).noneMatch(Film::pending));
        ok(shelves.captions.stream().allMatch(movie->movie.subtitles.size()>=2));
        Film wrong=new Film(new JSONObject(f.data.toString()).put("year",1980));
        Comments.Shelves filtered=new Comments.Shelves(Collections.singletonList(wrong),Collections.emptyList(),index);
        ok(filtered.indexed.isEmpty()&&filtered.captions.isEmpty());
        System.out.println("PASS local shelves, 11 subtitled films and 32 linked films, year checks and duplicate editions");
        System.out.println("PASS timed media, "+index.length()+" feed entries, long IDs, safe sources, compressed XML, JSON, subtitle syntax and encoding");
    }
    static void hlsText()throws Exception{
        String root="https://video.example.org/title/master.m3u8";
        String master="#EXTM3U\n#EXT-X-VERSION:7\n"+
            "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"text\",NAME=\"English\",LANGUAGE=\"en\",URI=\"english.vtt\"\n"+
            "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"text\",NAME=\"中文,简体\",LANGUAGE=\"zh-Hans\",URI=\"../cc/index.m3u8\"\n"+
            "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"other\",NAME=\"繁體\",URI=\"unused.m3u8\"\n"+
            "#EXT-X-MEDIA:TYPE=CLOSED-CAPTIONS,GROUP-ID=\"cc1\",NAME=\"中文\",INSTREAM-ID=\"CC1\",LANGUAGE=\"zh\"\n"+
            "#EXT-X-STREAM-INF:BANDWIDTH=5000000,CODECS=\"avc1.42e01e,mp4a.40.2\",RESOLUTION=1920x1080,SUBTITLES=\"text\",CLOSED-CAPTIONS=\"cc1\"\n"+
            "video.m3u8";
        HlsText.Variant v=HlsText.variants(root,Stream.lines(master)).get(0);
        ok(v.width==1920&&v.height==1080&&v.text.size()==2&&v.cc.size()==1);
        ok(v.text.get(0).url.equals("https://video.example.org/cc/index.m3u8")&&v.text.get(0).rank==0);
        Stream stream=manifest("#EXT-X-KEY:METHOD=NONE");stream.attach(v);
        String clean=new String(stream.playlist(root,root),StandardCharsets.UTF_8);
        ok(!clean.contains("SUBTITLES")&&!clean.contains("example.org")&&!clean.contains("URI=")&&clean.contains("INSTREAM-ID=\"CC1\""));
        ok(stream.playlist(root,HlsText.VIDEO)==stream.manifest);
        try{stream.playlist(root,v.text.get(0).url);ok(false);}catch(IOException expected){ok(true);}
        for(String invalid:new String[]{master.replace("TYPE=SUBTITLES","TYPE=AUDIO"),master.replace("TYPE=SUBTITLES","TYPE=VIDEO"),
            master.replace("SUBTITLES=\"text\"","AUDIO=\"text\""),master.replace("URI=\"english.vtt\"","URI=\"http://remote.example.org/cc\""),
            master.replace("english.vtt","https://127.0.0.1/private"),master.replace("english.vtt","file:///private"),
            master.replace("english.vtt","https://bad.local/cc"),master.replace("INSTREAM-ID=\"CC1\"","URI=\"x\""),
            master.replace("INSTREAM-ID=\"CC1\"","INSTREAM-ID=\"SERVICE64\""),master.replace("BANDWIDTH=5000000","BANDWIDTH=1,BANDWIDTH=2"),
            master.replace("BANDWIDTH=5000000","BANDWIDTH=1,HDCP-LEVEL=TYPE-0"),master.replace("#EXT-X-VERSION:7","#EXT-X-SESSION-KEY:METHOD=AES-128"),
            master.replace("TYPE=SUBTITLES","TYPE=SUBTITLES,KEYFORMAT=\"identity\""),master.replace("URI=\"english.vtt\"","URI=\"ok\",URI=\"bad\"")}){
            try{HlsText.variants(root,Stream.lines(invalid));ok(false);}catch(IOException expected){ok(true);}
        }
        String play="#EXTM3U\n#EXT-X-TARGETDURATION:600\n#EXT-X-KEY:METHOD=NONE\n#EXTINF:600,\nfirst.vtt\n#EXTINF:600,\nlast.vtt\n#EXT-X-ENDLIST";
        String first="WEBVTT\n\n00:00:00.500 --> 00:00:03.500\nA";
        String last="WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:54090000\n\n00:00:00.500 --> 00:00:03.500\nB";
        List<String> calls=new ArrayList<>();
        HlsText.Reader reader=new HlsText.Reader(v.text.get(0),1200,90000,(url,limit)->{
            calls.add(url);
            String text=url.endsWith(".m3u8")?play:url.endsWith("first.vtt")?first:last;
            return new Net.Reply(url,text.getBytes(StandardCharsets.UTF_8));
        });
        ok(calls.isEmpty());ok(Captions.at(reader.at(601000).text,601000).equals("B"));
        ok(calls.size()==2&&calls.get(1).endsWith("/cc/last.vtt"));
        ok(Captions.at(reader.at(601800).text,601800).equals("B")&&calls.size()==2);
        ok(Captions.at(reader.at(1250).text,1250).equals("A")&&calls.size()==3);
        ok(reader.at(1200000).text.isEmpty()&&calls.size()==3);
        HlsText.Reader direct=new HlsText.Reader(v.text.get(1),1200,0,(url,limit)->new Net.Reply(url,first.getBytes(StandardCharsets.UTF_8)));
        ok(Captions.at(direct.at(800).text,800).equals("A"));
        for(String invalid:new String[]{play.replace("METHOD=NONE","METHOD=SAMPLE-AES"),play.replace("METHOD=NONE","METHOD=NONE,URI=\"x\""),
            play.replace("first.vtt","https://localhost/cc.vtt"),play.replace("#EXT-X-ENDLIST",""),play.replace("600,","120,"),
            play.replace("#EXT-X-KEY:METHOD=NONE","#EXT-X-MAP:URI=\"forbidden\""),"<html>","WEBVTT\n#EXT-X-SESSION-KEY:METHOD=AES-128",
            "#EXTM3U\n"+String.join("",Collections.nCopies(65,"#EXTINF:20,\nx.vtt\n"))+"#EXT-X-ENDLIST"}){
            try{
                new HlsText.Reader(v.text.get(0),1200,0,(url,limit)->new Net.Reply(url,invalid.getBytes(StandardCharsets.UTF_8))).at(20);
                ok(false);
            }catch(IOException expected){ok(true);}
        }
        try{
            new HlsText.Reader(v.text.get(0),1200,0,(url,limit)->new Net.Reply(url,new byte[limit+1])).at(20);
            ok(false);
        }catch(IOException expected){ok(true);}
        ok(stream.playlist(root,HlsText.VIDEO)==stream.manifest);
        System.out.println("PASS HLS group policy, CC reconstruction, lazy and timed WebVTT, errors isolated, restricted URLs and encryption");
    }
    static void unit()throws Exception{
        hlsText();
        timedMedia();
        design();
        JSONArray rules=json("sources");
        ok(rules.length()>=4);
        if(Files.isRegularFile(content.resolve("discover.json"))){
            JSONArray featured=json("discover");
            Set<String> identities=new HashSet<>();
            for(int i=0;i<featured.length();i++){
                Film seed=new Film(featured.getJSONObject(i)).preview();
                ok(seed.pending()&&!seed.title.isEmpty()&&seed.year>0);
                identities.add(seed.key());
                ok(new MovieQuery(seed.title+" "+seed.year).matches(seed));
                for(String art:new String[]{seed.poster,seed.backdrop}){
                    if(art.isEmpty())continue;
                    if(art.startsWith("images/"))ok(Files.exists(content.resolve(art)));
                    else if(!Net.resolve(null,art).startsWith("https://"))throw new AssertionError("Invalid art URL");
                }
            }
            if(Files.exists(content.resolve("CATALOG-CREDITS.md")))ok(Files.size(content.resolve("images/discover/tmdb.png"))>1000);
            System.out.println("PASS "+identities.size()+" distinct discovery titles by film name and release year");
        }
        Set<String> ids=new HashSet<>();
        int offline=0,subtitles=0,cues=0;
        for(String name:new String[]{"films","classics"}){
            JSONArray list=json(name);
            for(int i=0;i<list.length();i++){
                Film f=new Film(list.getJSONObject(i));
                ok(ids.add(f.id)&&!f.title.isEmpty()&&!f.sources.isEmpty());
                ok(Files.exists(content.resolve(f.poster))&&Files.exists(content.resolve(f.backdrop)));
                for(Source s:f.sources){
                    if(s.offline()){ok(Files.size(content.resolve(s.url))==s.bytes);offline++;}
                    else ok(Net.resolve(null,s.url).startsWith("https://"));
                }
                for(Source s:f.subtitles)if(s.url.startsWith("subtitles/")){
                    int parsed=Captions.parse(Captions.decode(Files.readAllBytes(content.resolve(s.url)))).size();
                    ok(parsed>0);subtitles++;cues+=parsed;
                    if(Captions.rank(s.label)==0)ok(Captions.rank(f.subtitles.get(Captions.preferred(f.subtitles)).label)==0);
                }
            }
        }
        ok(ids.size()>=39&&offline>=1&&subtitles>=22&&cues>=1234);
        for(String id:new String[]{"charge","spring","sprite-fright","dailydweebs","big-buck-bunny","sintel"})ok(ids.contains(id));
        ok(Source.quality(7680,4320).equals("8K"));
        Source high=new Source(new JSONObject().put("width",3840).put("height",1608));
        Source low=new Source(new JSONObject().put("width",1920).put("height",1080));
        Source local=new Source(new JSONObject().put("url","videos/demo.mp4"));
        ok(Source.order(1080).compare(high,low)>0&&Source.order(Integer.MAX_VALUE).compare(high,low)<0);
        ok(Source.order(Integer.MAX_VALUE).compare(high,local)>0);
        Net.pause();
        try{Net.get("https://example.com/",1,true);ok(false);}
        catch(InterruptedIOException expected){ok(true);}
        finally{Net.resume();}
        ok(Source.quality(3840,1608).equals("4K")&&Source.quality(2880,2160).equals("2880×2160"));
        for(String bad:new String[]{"http://a.cn/x","https://a.cn:x@localhost/","https://10.0.0.1/","https://example.com:7443/","https://a.local/","file:///sdcard/a.mp4","https://127.0.0.1/","https://[::1]/"}){
            try{Net.resolve(null,bad);ok(false);}catch(IOException right){ok(true);}
        }
        for(String ip:new String[]{"::1","169.254.1.1","192.168.1.1","10.0.0.1","100.100.1.9","198.18.0.5"})ok(!Net.isPublic(InetAddress.getByName(ip)));
        Find find=new Find(rules.getJSONObject(0),"小城之春");
        JSONObject row=new JSONObject().put("vod_id",22).put("vod_name","小城之春（国语）").put("vod_year",1948).put("vod_play_url","高清$https://cdn.example.com/one.m3u8");
        Film a=find.parse(row);
        regression(find,row,a);
        ok(a.exact("小城之春")&&a.year==1948&&a.sources.size()==1);
        for(String q:new String[]{"小城之春 1948","小城之春（1948）","小城之春(1948)"}){
            MovieQuery terms=new MovieQuery(q);ok(terms.matches(a)&&terms.year==1948&&terms.title.equals(a.title));
        }
        ok(!new MovieQuery("小城之春 2002").matches(a));
        ok(a.preview().pending()&&a.preview().sources.isEmpty()&&a.preview().key().equals(a.key()));
        ok(new MovieQuery("2012").year==0&&new MovieQuery("流浪地球2").title.equals("流浪地球2"));
        ok(Source.sameCut(5596,5663)&&Source.sameCut(6776,6786)&&!Source.sameCut(5663,6786)&&!Source.sameCut(0,5663));
        Film b=find.parse(new JSONObject(row.toString()).put("vod_play_url","https://cdn.example.com/two.m3u8"));
        ok(a.key().equals(b.key())&&a.merge(b).sources.size()==2&&a.merge(a).sources.size()==1);
        for(String bad:new String[]{"vip","预告片","电影解说","第1集","伦理片","美剧","试看","成人","付费"})ok(find.parse(new JSONObject(row.toString()).put("type_name",bad))==null);
        for(String title:new String[]{"预告犯","爱的成人式"}){
            JSONObject sample=new JSONObject(row.toString()).put("vod_name",title);
            ok(find.parse(sample)!=null);
            ok(find.parse(new JSONObject(sample.toString()).put("vod_name",title+"试看"))==null);
            ok(find.parse(new JSONObject(sample.toString()).put("type_name","成人"))==null);
            ok(find.parse(new JSONObject(sample.toString()).put("is_vip",1))==null);
            ok(find.parse(new JSONObject(sample.toString()).put("vod_play_url","预告$https://cdn.example.com/f.m3u8"))==null);
        }
        for(String key:new String[]{"vod_price","is_vip","vod_pwd","vod_pay","vod_points_play","is_free","vod_total"})ok(!Find.eligible(new JSONObject(row.toString()).put(key,2)));
        ok(!Find.eligible(new JSONObject(row.toString()).put("is_free",false)));
        ok(Find.eligible(new JSONObject(row.toString()).put("is_free",true)));
        Stream s=manifest("#EXT-X-KEY:METHOD=NONE");
        ok(s.seconds==1200&&s.first.equals("https://cdn.example.com/s0.ts"));
        for(String bad:new String[]{"#EXT-X-KEY:METHOD=AES-128,URI=\"key\"","#EXT-X-MAP:URI=\"init\"","#EXT-X-KEY:METHOD=NONE,URI=\"key\"","#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES"}){
            try{manifest(bad);ok(false);}catch(IOException right){ok(true);}
        }
        try{s.dimensions(new byte[2000]);ok(false);}catch(IOException right){ok(true);}
        System.out.println("PASS "+count+" checks, "+ids.size()+" films, "+offline+" offline file, "+subtitles+" bundled captions, "+cues+" cues");
    }
    static void live()throws Exception{
        JSONArray rules=json("sources");
        ExecutorService pool=Executors.newFixedThreadPool(5);
        List<Film> hits=Collections.synchronizedList(new ArrayList<>());
        Set<String> titles=ConcurrentHashMap.newKeySet();
        Set<String> secondPage=ConcurrentHashMap.newKeySet();
        List<Film> resolved=Collections.synchronizedList(new ArrayList<>());
        List<Throwable> bugs=Collections.synchronizedList(new ArrayList<>());
        for(int i=0;i<rules.length();i++){
            JSONObject rule=rules.getJSONObject(i);
            pool.execute(()->{
                try{
                    Find.Listing page=new Find(rule,"").browse("科幻",1);
                    System.out.println(rule.optString("name")+" sci-fi page 1: "+page.films.size()+" titles, "+page.pages+" pages");
                    for(Film f:page.films){
                        if(!f.pending()||f.year<=0||f.sources.isEmpty())throw new AssertionError("Directory validation");
                        titles.add(f.key());
                    }
                    if(page.pages>1)for(Film f:new Find(rule,"").browse("科幻",2).films)secondPage.add(f.key());
                }catch(IOException|JSONException ex){System.out.println(rule.optString("name")+" directory unavailable");}
                catch(Throwable t){bugs.add(t);}
                try{
                    long start=System.nanoTime();
                    new Find(rule,"小城之春（1948）").search(f->{
                        if(f.year!=1948)return;
                        Source s=f.sources.get(0);
                        System.out.println(rule.optString("name")+" fixture "+f.year+" "+s.w+"x"+s.h+" "+f.seconds+"s "+(System.nanoTime()-start)/1_000_000+"ms");
                        hits.add(f);
                        try{
                            JSONObject raw=new JSONObject(f.data.toString()).put("pending",true);
                            JSONObject candidate=raw.getJSONArray("sources").getJSONObject(0);
                            candidate.remove("community");candidate.remove("verifiedAt");
                            Film direct=new Film(raw);
                            new Find(rule,"小城之春 1948").resolve(direct,verified->{
                                if(verified.pending()||!verified.key().equals(f.key())||verified.sources.size()!=1)
                                    throw new AssertionError("Selection validation");
                                resolved.add(verified);
                            });
                        }catch(Throwable t){bugs.add(t);}
                    });
                }catch(IOException|JSONException ex){System.out.println(rule.optString("name")+" lookup unavailable");}
                catch(Throwable t){bugs.add(t);}
            });
        }
        pool.execute(()->{
            try{
                Source source=new Film(json("films").getJSONObject(0)).sources.get(0);
                long start=System.nanoTime();byte[] bytes=Net.get(source.url,65536,true).data;
                System.out.println(source.quality()+" header "+bytes.length+" bytes in "+(System.nanoTime()-start)/1_000_000+"ms, "+new String(bytes,4,4,StandardCharsets.US_ASCII));
            }catch(Exception ex){System.err.println(ex);}
        });
        pool.shutdown();ok(pool.awaitTermination(80,TimeUnit.SECONDS));
        if(!bugs.isEmpty())throw new AssertionError(bugs.get(0));
        secondPage.removeAll(titles);
        ok(!titles.isEmpty()&&!secondPage.isEmpty()&&!hits.isEmpty()&&!resolved.isEmpty());
        System.out.println("PASS directory: "+titles.size()+" distinct page 1 titles, "+secondPage.size()+" additional on page 2");
        System.out.println("PASS selection: "+resolved.size()+" verified 1948 matches via direct source checks");
        System.out.println("PASS 1948 feature, "+hits.size()+" checked sources");
    }
    public static void main(String[] args)throws Exception{content=Paths.get(args[0]);unit();if(Boolean.parseBoolean(args[1]))live();}
}
