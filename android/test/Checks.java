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
        for(String section:new String[]{"films","classics","commons","modern","discover"}){
            if((section.equals("commons")||section.equals("modern"))&&!Files.exists(content.resolve(section+".json")))continue;
            JSONArray data=json(section);
            for(int i=0;i<data.length();i++){
                Film movie=new Film(data.getJSONObject(i),section.equals("modern"));
                if(section.equals("discover"))featured.add(movie.preview());else local.add(movie);
            }
        }
        StringBuilder badTail=new StringBuilder("WEBVTT\n\n");
        for(int i=0;i<80;i++)badTail.append(String.format(Locale.ROOT,
            "00:%02d:%02d.000 --> 00:%02d:%02d.900\nCue %d\n\n",i/60,i%60,i/60,i%60,i));
        badTail.append("00:06:33.393 --> 00:00:00.000\n[Beeping]");
        List<Captions.Line> kept=Captions.parse(badTail.toString());
        ok(kept.size()==80&&Captions.at(kept,79001).equals("Cue 79")&&Captions.at(kept,393393).isEmpty());
        Source latin=new Source(new JSONObject().put("encoding","windows-1252"));
        byte[] encoded="00:00:00,123 --> 00:00:01,300\n“Don’t!”".getBytes("windows-1252");
        ok(Captions.at(Captions.parse(Captions.decode(encoded,latin)),400).equals("“Don’t!”"));
        ok(!Captions.decode(encoded).equals(Captions.decode(encoded,latin)));
        featured.add(f.preview());featured.add(f.preview());
        Comments.Shelves shelves=new Comments.Shelves(local,featured,index);
        ok(shelves.captions.size()==local.stream().filter(m->!m.subtitles.isEmpty()).map(Film::key).distinct().count());
        ok(!shelves.indexed.isEmpty()&&shelves.indexed.size()==shelves.indexed.stream().map(Film::key).distinct().count());
        ok(shelves.indexed.stream().filter(movie->movie.key().equals(f.key())).count()==1);
        ok(shelves.indexed.stream().filter(movie->movie.key().equals(f.key())).noneMatch(Film::pending));
        ok(shelves.captions.stream().allMatch(movie->!movie.subtitles.isEmpty()));
        ok(shelves.sound.size()==local.stream().filter(m->m.id.startsWith("commons:")||m.modern)
            .filter(m->m.sources.stream().anyMatch(s->!s.data.optString("audioCodec").trim().isEmpty()))
            .map(Film::key).distinct().count());
        ok(shelves.sound.stream().allMatch(m->m.hasSound()&&m.soundHint().isEmpty()));
        ok(local.stream().filter(m->m.id.startsWith("commons:")&&!m.hasSound()).allMatch(m->m.soundHint().equals("未标音轨")));
        Film wrong=new Film(new JSONObject(f.data.toString()).put("year",1980));
        Comments.Shelves filtered=new Comments.Shelves(Collections.singletonList(wrong),Collections.emptyList(),index);
        ok(filtered.indexed.isEmpty()&&filtered.captions.isEmpty());
        System.out.println("PASS local shelves, "+shelves.sound.size()+" with sound, "+shelves.captions.size()+" subtitled films and "+shelves.indexed.size()+" linked films, year checks and duplicate editions");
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
    static Source track(String url,int w,int h,int rate)throws Exception{
        return new Source(new JSONObject().put("url",url).put("width",w).put("height",h).put("codec","H.264").put("bitrate",rate));
    }
    static void routeSignals(byte[] packet)throws Exception{
        ok(MovieQuery.safe("天启Z：完结的起点")&&MovieQuery.safe("风云宝石Ⅰ：罗汉岩"));
        ok(!MovieQuery.safe("C:私人文件")&&!MovieQuery.safe("电影 C:私人文件"));
        JSONObject rule=new JSONObject().put("name","样例").put("url","https://movie.example.org/api");
        Find regular=new Find(rule,"长片");
        Find features=new Find(new JSONObject(rule.toString()).put("featureOnly",true),"长片");
        String url="https://movie.example.org/ts/video.m3u8";
        JSONObject row=new JSONObject().put("vod_id",7).put("vod_name","长片").put("vod_year",2023)
            .put("vod_play_url","正片$"+url);
        for(String mark:new String[]{"抢先版","搶先版","枪版","槍版","枪先版","抢鲜版","TC版","CAM版","TS版","TC","HDTC","hdcam","cam"}){
            ok(regular.parse(new JSONObject(row.toString()).put("vod_version","["+mark+"]"))==null);
            ok(regular.parse(new JSONObject(row.toString()).put("vod_play_from",mark))==null);
            JSONObject options=new JSONObject(row.toString()).put("vod_play_url",mark+"$https://movie.example.org/bad.mp4#正片$"+url);
            Film filtered=regular.parse(options);
            ok(filtered.sources.size()==1&&filtered.sources.get(0).url.equals(url));
        }
        ok(regular.parse(new JSONObject(row.toString()).put("vod_sub","Camera").put("vod_play_from","TS"))!=null);
        for(String duration:new String[]{"30分钟","30","00:30:00","0:39:59","00:49:47","0:59:59"}){
            JSONObject clip=new JSONObject(row.toString()).put("vod_duration",duration);
            ok(features.parse(clip)==null&&regular.parse(clip)!=null);
        }
        ok(features.parse(new JSONObject(row.toString()).put("vod_duration","01:00:00")).seconds==3600);
        ok(features.parse(new JSONObject(row.toString()).put("vod_duration","1:42:56")).seconds==6176);
        Film pending=features.parse(row);
        ok(pending.seconds==0);
        StringBuilder b=new StringBuilder("#EXTM3U\n");
        for(int n=0;n<180;n++){
            if(n%6==0)b.append("#EXT-X-DISCONTINUITY\n");
            b.append("#EXTINF:10,\n").append(n).append(".ts\n");
        }
        String playlist=b.append("#EXT-X-ENDLIST\n").toString();
        List<Stream> streams=new ArrayList<>();
        for(long length:new long[]{1_880_000L,0,1_880_001L,188}){
            Stream.scan(url,Quality.AUTO,"",Long.MAX_VALUE,(u,cap,prefix)->prefix?
                new Net.Reply(u,packet,length):new Net.Reply(u,playlist.getBytes(StandardCharsets.UTF_8)),streams::add);
        }
        Stream checked=streams.get(0);
        ok(checked.seconds==1800&&checked.discontinuities==30&&checked.openingKbps==1504);
        ok(streams.subList(1,4).stream().allMatch(s->s.openingKbps==0));
        String tiny=playlist.replaceFirst("#EXTINF:10,","#EXTINF:0.5,");
        Stream.scan(url,Quality.AUTO,"",Long.MAX_VALUE,(u,cap,prefix)->prefix?
            new Net.Reply(u,packet,1_880_000):new Net.Reply(u,tiny.getBytes(StandardCharsets.UTF_8)),streams::add);
        ok(streams.get(4).openingKbps==0);
        List<Film> received=new ArrayList<>();
        Source candidate=pending.sources.get(0);
        features.emitHls(pending,candidate,checked,System.nanoTime(),received::add);
        Stream shortCut=new Stream(url,Stream.lines(playlist.replace("#EXTINF:10,","#EXTINF:16.595,")));
        ok(shortCut.seconds==2987);
        features.emitHls(pending,candidate,shortCut,System.nanoTime(),received::add);
        ok(received.isEmpty());
        Stream fullCut=new Stream(url,Stream.lines(playlist.replace("#EXTINF:10,","#EXTINF:20,")));
        features.emitHls(pending,candidate,fullCut,System.nanoTime(),received::add);
        ok(received.size()==1&&received.get(0).seconds==3600);received.clear();
        regular.emitHls(pending,candidate,checked,System.nanoTime(),received::add);
        Source measured=received.get(0).sources.get(0);
        ok(measured.frequentResets()&&measured.timelineLabel().contains("30")&&measured.openingLabel().equals("首段 1.50 Mb/s"));
        ok(Quality.rate(measured,1800)==0);
        Source reset=new Source(track("reset",1920,1080,9000000).data.put("discontinuities",20).put("durationSeconds",1200));
        Source wider=new Source(track("wide",2500,1080,8000000).data.put("discontinuities",25).put("durationSeconds",1200));
        Source clean=track("clean",1920,1080,1000000),low=track("low",1280,720,500000);
        ok(reset.frequentResets()&&!reset.measured(1920,1080,1201).frequentResets());
        ok(!new Source(new JSONObject(reset.data.toString()).put("discontinuities",19)).frequentResets());
        List<Source> order=new ArrayList<>(Arrays.asList(reset,wider,low,clean));
        Quality.AUTO.sort(order,1200);
        ok(order.equals(Arrays.asList(clean,wider,reset,low)));
        ok(Quality.HD.best(order,true,s->s==low)==null);
        ok(Quality.HD.startDelay(reset,true,true,true,false)==1100);
        ok(Quality.HD.startDelay(reset,false,true,true,true)==-1);
        ok(Quality.HD.startDelay(clean,false,true,true,true)==0);
        ok(Quality.HD.startDelay(reset,true,true,false,false)==0);
        ok(Quality.HD.startDelay(low,true,true,true,false)==-1);
        ok(Quality.HD.startDelay(low,true,false,true,false)==1300);
        ok(Quality.AUTO.startDelay(reset,true,false,true,false)==1100);
        ok(Quality.AUTO.startDelay(clean,true,false,true,false)==700);
        System.out.println("PASS feature duration, early copies, opening segment rate, timeline ranking and bounded comparison");
    }
    static void grades()throws Exception{
        for(int[] v:new int[][]{{7680,3200,4320},{2880,2160,2160},{3840,1608,2160},{2560,1440,1440},
            {2580,1080,1080},{1440,1072,1080},{1920,800,1080},{1280,536,720},{1720,720,720},{640,480,480},{0,2160,0}})
            ok(Quality.grade(v[0],v[1])==v[2]);
        Source uhd=track("uhd",3840,2160,6000000),hd=track("hd",1920,804,3000000),
            lower=track("low",1280,720,800000),best=track("hq",1920,804,5000000),unknown=track("x",0,0,0);
        List<Source> all=new ArrayList<>(Arrays.asList(uhd,hd,lower,best,unknown));
        Quality.HD.sort(all,100);
        ok(all.get(0)==best&&all.get(1)==hd);
        ok(Quality.QHD.best(all,true,s->true)==null);
        ok(Quality.UHD.best(all,true,s->s!=uhd)==null);
        ok(Quality.AUTO.upgrade(hd,uhd)&&Quality.HD.upgrade(lower,hd)&&!Quality.HD.upgrade(hd,uhd));
        ok(!Quality.UHD.matches(uhd.measured(1280,720,90)));
        ok(Quality.HD.best(all,false,s->s==lower)==lower);
        ok(Quality.STANDARD.best(all,true,s->true)==lower&&Quality.STANDARD.best(all,true,s->s!=lower)==null);
        ok(!Quality.STANDARD.upgrade(lower,uhd));
        Source old=track("old",2968,2160,8000000);
        ok(Quality.UHD.matches(old)&&old.quality().equals("2968×2160"));
        JSONObject sample=new JSONObject().put("id","edition:one").put("title","同片").put("year",1988).put("durationSeconds",7000)
            .put("sources",new JSONArray()
                .put(track("https://example.com/first",2968,2160,0).data)
                .put(track("https://example.com/backup",2968,2160,0).data)
                .put(track("https://example.com/small",1920,1080,0).data.put("audioCodec","AAC"))
                .put(track("https://example.com/trailer",2560,1440,0).data.put("durationSeconds",120))
                .put(track("https://example.com/search",1280,720,0).data.put("community",true)));
        Film edition=new Film(sample),secondCut=new Film(new JSONObject(sample.toString()).put("id","edition:two"));
        List<Film> movies=Arrays.asList(edition,edition,secondCut,edition.preview());
        Map<Quality,List<Film>> groups=Quality.shelves(movies);
        ok(groups.get(Quality.UHD).equals(Arrays.asList(edition,secondCut)));
        ok(groups.get(Quality.HD).equals(groups.get(Quality.UHD)));
        ok(groups.get(Quality.QHD).isEmpty()&&groups.get(Quality.STANDARD).isEmpty());
        ok(Routes.local(movies,secondCut)==secondCut);
        ok(Quality.UHD.details(edition).equals(Film.join("2968×2160","未标音轨")));
        ok(Quality.HD.details(edition).equals(Film.join("1920×1080","AAC")));
        ok(Arrays.equals(CinemaPlan.fitVideo(1280,720,2880,2160,1),new int[]{960,720}));
        ok(Arrays.equals(CinemaPlan.fitVideo(1280,720,1440,1080,4f/3),new int[]{1280,720}));
        ok(Arrays.equals(CinemaPlan.fitVideo(1920,1080,3840,1608,1),new int[]{1920,804}));
        ok(Arrays.equals(CinemaPlan.fitVideo(1080,600,1440,1080,Float.NaN),new int[]{800,600}));
        ok(Source.sameCut(7200,7030)&&!Source.aligned(7200,7030));
        ok(Source.aligned(5093,5094)&&Source.aligned(405,406)&&!Source.aligned(406,420));
        ok(Source.quality(640,480).equals("640×480")&&Source.quality(0,2160).isEmpty());
        java.nio.ByteBuffer mp4=java.nio.ByteBuffer.allocate(132);
        mp4.putInt(12).putInt(0x66747970).putInt(0);
        mp4.putInt(120).putInt(0x6d6f6f76);
        mp4.putInt(28).putInt(0x6d766864).putLong(0).putInt(0).putInt(1000).putInt(3600000);
        for(int box:new int[]{0x7472616b,0x6d646961,0x6d696e66,0x7374626c,0x73747364})mp4.putInt(mp4.remaining()).putInt(box);
        mp4.putInt(0).putInt(1).putInt(36).putInt(0x61766331);
        mp4.position(128);mp4.putShort((short)1920).putShort((short)804);
        VideoHeader mp=VideoHeader.inspect(mp4.array());
        ok(mp.width==1920&&mp.height==804&&mp.seconds==3600);
        samples(Arrays.copyOf(mp4.array(),4096));
        ok(VideoHeader.inspect(Arrays.copyOf(mp4.array(),120)).width==0);
        java.nio.ByteBuffer start=java.nio.ByteBuffer.allocate(20);
        start.putInt(12).putInt(0x66747970).putInt(0).putInt(0x7fffffff).putInt(0x6d646174);
        VideoHeader late=VideoHeader.inspect(start.array());ok(late.index==2147483659L);
        late.complete(Arrays.copyOfRange(mp4.array(),12,132));ok(late.width==1920&&late.seconds==3600);
        Source huge=new Source(new JSONObject().put("codec","H.265").put("bytes",40000000000L).put("durationSeconds",8000));
        ok(Quality.rate(huge,0)==40000000);
        ok(Quality.rate(new Source(new JSONObject().put("bytes",Long.MAX_VALUE).put("codec","H.264")),1)==0);
        VideoHeader web=VideoHeader.inspect(new byte[]{26,69,-33,-93,-128,24,83,-128,103,-1,22,84,-82,107,-116,-82,-118,-32,-120,-80,-126,10,0,-70,-126,5,-96});
        ok(web.width==2560&&web.height==1440);
        String master="#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=4000,RESOLUTION=3840x2160\n4.m3u8\n"+
            "#EXT-X-STREAM-INF:BANDWIDTH=1500,RESOLUTION=1280x720\n720.m3u8\n"+
            "#EXT-X-STREAM-INF:BANDWIDTH=2600,RESOLUTION=2560x1440\n2.m3u8\n";
        String root="https://movie.example.com/multi.m3u8";
        byte[] media=manifest("").manifest,packet=new byte[188*3];
        for(int i=0;i<packet.length;i+=188){packet[i]=0x47;packet[i+2]=32;packet[i+3]=0x10;}
        packet[1]=64;packet[6]=1;packet[7]=(byte)224;
        routeSignals(packet);
        List<Stream> versions=new ArrayList<>();
        Stream.scan(root,Quality.QHD,"",Long.MAX_VALUE,(url,cap,prefix)->
            new Net.Reply(url,prefix?packet:url.equals(root)?master.getBytes(StandardCharsets.UTF_8):media),versions::add);
        ok(versions.size()==3&&versions.get(0).variant.endsWith("/2.m3u8"));
        ok(versions.stream().allMatch(s->s.w==0&&s.h==0));
        Film joined=null;
        for(Stream stream:versions){
            JSONObject src=new JSONObject().put("url",root).put("variant",stream.variant);
            Film f=new Film(new JSONObject().put("id","web:sample").put("title","电影").put("year",2020)
                .put("sources",new JSONArray().put(src)));
            joined=joined==null?f:joined.merge(f);
            ok(Stream.open(f.sources.get(0))==stream);
            Source wrong=new Source(new JSONObject(src.toString()).put("durationSeconds",7200));
            try{Stream.open(wrong);ok(false);}catch(IOException expected){ok(true);}
        }
        ok(joined.sources.size()==3&&joined.merge(joined).sources.size()==3&&joined.bookmark().sources.isEmpty());
        String other="https://movie.example.com/trailers.m3u8";
        byte[] trailer=new String(media,StandardCharsets.UTF_8).replace("#EXTINF:10.0,","#EXTINF:1.0,").getBytes(StandardCharsets.UTF_8);
        versions.clear();
        Stream.scan(other,Quality.STANDARD,"",Long.MAX_VALUE,(url,cap,prefix)->
            new Net.Reply(url,prefix?packet:url.equals(other)?master.getBytes(StandardCharsets.UTF_8):
                url.endsWith("/4.m3u8")?trailer:media),versions::add);
        ok(versions.size()==2&&versions.get(0).variant.endsWith("/720.m3u8"));
        ok(versions.stream().noneMatch(s->s.variant.endsWith("/4.m3u8")));
        System.out.println("PASS preferred vs fixed grades, direct headers, bitrate order, verified HLS alternatives and distinct cache keys");
    }
    static void samples(byte[] header)throws Exception{
        String endpoint="https://catalog.example.org/api";
        JSONObject rule=new JSONObject().put("name","样例站").put("url",endpoint);
        JSONObject row=new JSONObject().put("vod_id",7).put("vod_name","测试影片").put("vod_year",2021)
            .put("type_id",2).put("vod_play_url","4K$https://media.example.org/test.mp4");
        JSONArray rows=new JSONArray().put(row);
        for(int i=1;i<=3;i++)rows.put(new JSONObject(row.toString()).put("vod_id",7+i)
            .put("vod_name","长片"+i).put("vod_play_url","4K$https://media.example.org/test"+i+".mp4"));
        byte[] list=new JSONObject().put("list",rows).toString().getBytes(StandardCharsets.UTF_8);
        byte[] categories="{\"class\":[{\"type_id\":2,\"type_name\":\"剧情片\"}]}".getBytes(StandardCharsets.UTF_8);
        List<String> calls=new ArrayList<>();List<Film> found=new ArrayList<>();
        Stream.Loader fixture=(url,cap,prefix)->{
            calls.add(url);ok(!url.contains("wd=")&&cap<=(512<<10));
            if(prefix)ok(cap==VideoHeader.LIMIT);
            return new Net.Reply(url,prefix?header:url.endsWith("?ac=list&pg=1")?categories:list);
        };
        JSONArray selection=new JSONArray().put(rule);
        new Find.Samples(fixture,()->false).scan(selection,found::add);ok(calls.isEmpty());
        new Find.Samples(fixture,()->true).scan(selection,found::add);
        ok(calls.size()==4&&calls.get(1).endsWith("detail&t=2&pg=1")&&found.size()==2);
        Film checked=found.get(0);
        ok(checked.sources.get(0).score()==1080&&checked.seconds==3600);
        Measurements hints=new Measurements();long now=System.currentTimeMillis();
        ok(!hints.record(checked,now+180000)&&hints.record(checked,now)&&!hints.record(checked,now));
        Film card=hints.shelves(Collections.emptyList()).get(Quality.HD).get(0);
        ok(card.pending()&&card.sources.isEmpty()&&card.subtitles.isEmpty()&&card.key().equals(checked.key()));
        ok(hints.size(card,Quality.UHD)==null&&hints.size(card,Quality.HD).equals("1920×804"));
        ok(Routes.choose(Collections.emptyList(),card,true,now).playable==null);
        hints.clear();ok(hints.size(card,Quality.HD)==null);
        Find.installIndex(new JSONArray().put(new JSONObject(rule.toString()).put("films",new JSONArray()
            .put(new JSONObject().put("title","测试影片").put("year",2021).put("ids",new JSONArray().put(7)))
            .put(new JSONObject().put("title","另一部").put("year",2021).put("ids",new JSONArray().put(8))))));
        calls.clear();found.clear();
        new Find.Samples(fixture,()->true).scan(selection,found::add);
        ok(calls.size()==2&&calls.get(0).endsWith("detail&ids=7,8")&&found.size()==1);
        Find.installIndex(new JSONArray());Find.clearCatalogCache();
        int[] read={0};Find.Samples budget=new Find.Samples((url,cap,prefix)->{
            read[0]+=cap;return new Net.Reply(url,new byte[cap]);
        },()->true);
        for(int i=0;i<50;i++)try{budget.get(endpoint,2<<20,false);}catch(IOException exhausted){break;}
        ok(read[0]==(12<<20));
        System.out.println("PASS bounded sample, cancellation, fixed IDs, real header over 4K label, pending playback and expiry");
    }
    static void stations()throws Exception{
        List<Film> active=new ArrayList<>();
        Set<String> ids=new HashSet<>();
        for(String type:new String[]{"nasa","documentaries","world","recent-archive","recent-world","recent-docs"}){
            if(!Files.exists(content.resolve("stations/"+type+".json")))continue;
            JSONArray items=json("stations/"+type);
            int visible=0,cc=0;
            for(int i=0;i<items.length();i++){
                Film f=new Film(items.getJSONObject(i),!type.equals("world"));
                if(type.startsWith("recent-")){
                    ok(ForeignCatalog.validRecent(f));
                    JSONObject invalid=new JSONObject(f.data.toString());
                    ok(!ForeignCatalog.validRecent(new Film(invalid.put("year",2017))));
                    invalid.put("year",f.year);
                    ok(!ForeignCatalog.validRecent(new Film(invalid.put("durationSeconds",3599))));
                    invalid.put("durationSeconds",f.seconds);
                    JSONObject single=new JSONObject(f.sources.get(0).data.toString());
                    invalid.put("sources",new JSONArray().put(single));
                    ok(!ForeignCatalog.validRecent(new Film(invalid.put("id","recent:unknown-title"))));
                    invalid.put("id",f.id);
                    single.put("width",1920).put("height",1080);
                    ok(!ForeignCatalog.validRecent(new Film(invalid)));
                    single.put("width",3840).put("height",2160).remove("audioCodec");
                    ok(!ForeignCatalog.validRecent(new Film(invalid)));
                    single.put("audioCodec","AAC").put("url","https://example.org/other.mp4");
                    ok(!ForeignCatalog.validRecent(new Film(invalid)));
                    ok(ids.add(f.id)&&f.recent()!=null&&f.year>=2018&&f.seconds>=3600);
                    ok(f.sources.stream().anyMatch(s->s.h>=1440||s.w>=3840));
                    ok(f.sources.stream().allMatch(s->!s.community()&&!s.data.optString("audioCodec").isEmpty()
                        &&s.duration(0)>=3600&&!ForeignCatalog.host(s.url).isEmpty()));
                    ok(f.recent()==(f.genres.contains("舞台")?Film.Recent.STAGE:
                        f.genres.contains("纪录")?Film.Recent.DOCS:Film.Recent.MOVIES));
                    if(f.id.equals("recent:ia-sky-in-2165")){
                        ok(Quality.UHD.details(f).contains("重制版")&&Quality.HD.details(f).contains("原版"));
                        ok(!Quality.HD.details(f).contains("重制版"));
                    }
                    if(f.id.equals("recent:world-dominion")){
                        String url=f.sources.get(0).url;
                        ok(f.recent()==Film.Recent.DOCS&&f.year==2018&&f.title.contains("慎看"));
                        ok(ForeignCatalog.host(url).equals("Dropbox")&&Net.resolve(null,url).equals(url));
                        ok(ForeignCatalog.host(url.replace("original","other")).isEmpty());
                        ok(ForeignCatalog.host(url+"&other=1").isEmpty());
                        ok(!f.bookmark().data.toString().contains("rlkey="));
                        ok(f.subtitles.size()==3&&Captions.preferred(f.subtitles,Collections.emptySet())==0);
                    }
                    if(f.id.equals("recent:docs-umbilical-cord")){
                        ok(!f.bookmark().data.toString().contains("signature="));
                        for(Source source:f.sources){
                            String url=source.url;
                            ok(ForeignCatalog.host(url).equals("Vimeo")&&Net.resolve(null,url).equals(url));
                            ok(ForeignCatalog.host(url+"&other=1").isEmpty());
                            ok(ForeignCatalog.host(url.replace("770644720","123456789")).isEmpty());
                            ok(ForeignCatalog.host(url.replaceFirst("/rendition/\\d+p/","/rendition/720p/")).isEmpty());
                        }
                    }
                }
                ok(f.station());if(!f.longEnough())continue;
                active.add(f);visible++;
                for(Source s:f.subtitles){
                    String id=SubtitlePolicy.origin(active,f,s.url);
                    ok(SubtitlePolicy.allowed(id,okhttp3.HttpUrl.get(s.url),false));
                    ok(SubtitlePolicy.origin(Collections.emptyList(),f,s.url)==null);
                    ok(SubtitlePolicy.origin(active,f,s.url+"?other")==null);
                    if(f.recent()!=null){
                        ok(SubtitlePolicy.origin(active,f.bookmark(),s.url)==null);
                        JSONObject copy=new JSONObject(f.data.toString());
                        String other=s.url.replace("title=File","title=File%3AOther").replace("/download/","/download/other-")
                            .replace("/video/","/video/other-").replace("/subtitles/Dominion.","/subtitles/other.");
                        ok(!s.url.equals(other)&&!SubtitlePolicy.allowed(id,okhttp3.HttpUrl.get(other),true));
                        copy.put("subtitles",new JSONArray().put(new JSONObject().put("url",other)));
                        Film crossed=new Film(copy,true);
                        ok(SubtitlePolicy.origin(Collections.singletonList(crossed),crossed,other)==null);
                    }
                    if(type.equals("world")||type.equals("recent-archive")){
                        String redirect=s.url.replace("https://archive.org/download/","https://ia800000.us.archive.org/12/items/");
                        ok(SubtitlePolicy.allowed(id,okhttp3.HttpUrl.get(redirect),true));
                        for(String change:new String[]{"2","%2f","%5c"})
                            ok(!SubtitlePolicy.allowed(id,okhttp3.HttpUrl.get(redirect.replaceFirst("(\\.[^.]+)$",change+"$1")),true));
                    }
                    cc++;
                }
            }
            System.out.println("PASS "+type+" "+visible+" long films, "+cc+" trusted CC tracks");
        }
        ForeignCatalog extras=new ForeignCatalog(active);
        List<ForeignCatalog.Entry> selected=extras.select(ForeignCatalog.ALL,false,Quality.AUTO);
        List<Film> first=ForeignCatalog.preview(selected);
        ok(first.size()<=12&&first.stream().allMatch(Film::station));
        for(ForeignCatalog.Entry e:selected)ok(first.stream().anyMatch(f->f.sources.stream().anyMatch(s->ForeignCatalog.host(s.url).equals(e.site))));
        if(!Files.exists(content.resolve("stations/quality.json")))return;
        JSONArray all=json("discover"),records=json("stations/quality"),sites=json("sources");
        Map<String,Film> cards=new HashMap<>();Set<String> enabled=new HashSet<>(),titles=new HashSet<>();
        for(int i=0;i<all.length();i++){
            Film f=new Film(all.getJSONObject(i)).preview();cards.put(f.key(),f);
        }
        for(int i=0;i<sites.length();i++)enabled.add(sites.getJSONObject(i).getString("name"));
        Measurements index=new Measurements();index.load(records,Collections.emptySet(),cards);
        ok(index.shelves(Collections.emptyList()).values().stream().allMatch(List::isEmpty));
        JSONObject seed=records.getJSONObject(0);
        for(JSONObject bad:Arrays.asList(new JSONObject(seed.toString()).put("year",1800),
                new JSONObject(seed.toString()).put("seconds",900),new JSONObject(seed.toString()).put("width",0),
                new JSONObject(seed.toString()).put("site","未知来源"))){
            index.load(new JSONArray().put(bad),enabled,cards);
            ok(index.shelves(Collections.emptyList()).values().stream().allMatch(List::isEmpty));
        }
        index.load(records,enabled,cards);index.load(records,enabled,cards);
        for(List<Film> grade:index.shelves(Collections.emptyList()).values()){
            ok(grade.size()==grade.stream().map(Film::key).distinct().count());
            for(Film f:grade){ok(f.pending()&&f.sources.isEmpty()&&f.longEnough());titles.add(f.key());}
        }
        ok(!titles.isEmpty());System.out.println("PASS "+records.length()+" snapshot records, "+titles.size()+" unique pending films");
    }
    static void translation()throws Exception{
        String timed="https://commons.wikimedia.org/w/api.php?action=timedtext&title=File%3ASample.webm&lang=en&trackformat=vtt&origin=%2A";
        ok(SubtitlePolicy.allowed("commons:Q1",okhttp3.HttpUrl.get(timed),false));
        for(String bad:new String[]{timed+"&action=edit",timed.replace("commons.","example."),timed.replace("vtt","html")})
            ok(!SubtitlePolicy.allowed("commons:Q1",okhttp3.HttpUrl.get(bad),false));
        String archive="https://archive.org/download/film/movie.en.srt";
        ok(SubtitlePolicy.allowed("archive:film",okhttp3.HttpUrl.get(archive),false));
        String ia="https://archive.org/download/valkaama/Valkaama_Subtitles_en.srt";
        Film movieCc=new Film(new JSONObject().put("id","archive:valkaama")
            .put("subtitles",new JSONArray().put(new JSONObject().put("url",ia))),true);
        ok(SubtitlePolicy.allowed(SubtitlePolicy.origin(Collections.singletonList(movieCc),movieCc,ia),okhttp3.HttpUrl.get(ia),false));
        ok(SubtitlePolicy.origin(Collections.singletonList(movieCc),movieCc,ia+".srt")==null);
        ok(!SubtitlePolicy.allowed("archive:other",okhttp3.HttpUrl.get(archive),false));
        ok(!SubtitlePolicy.allowed("web:film",okhttp3.HttpUrl.get(archive),false));
        JSONObject fhd=new JSONObject().put("url","https://archive.org/download/film/video.mp4");
        JSONObject film=new JSONObject().put("id","archive:old").put("sources",new JSONArray().put(fhd));
        film.put("subtitles",new JSONArray().put(new JSONObject().put("url",archive)));
        Film restored=new Film(film);
        ok(SubtitlePolicy.origin(Collections.singletonList(restored),restored,archive).equals("archive:film"));
        fhd.put("community",true);
        ok(SubtitlePolicy.origin(Collections.singletonList(restored),restored,archive).equals("archive:old"));
        for(String host:new String[]{"assets.science.nasa.gov","www.eso.org","www.valkaama.com"}){
            String url="https://"+host+"/data/CC.en.vtt";
            Film movie=new Film(new JSONObject().put("id","modern:test").put("subtitles",
                new JSONArray().put(new JSONObject().put("url",url))),true);
            ok(movie.classic());
            List<Film> catalog=Collections.singletonList(movie);
            String origin=SubtitlePolicy.origin(catalog,movie,url);
            ok(SubtitlePolicy.allowed(origin,okhttp3.HttpUrl.get(url),false));
            ok(!SubtitlePolicy.allowed(origin,okhttp3.HttpUrl.get(url),true));
            ok(SubtitlePolicy.origin(catalog,movie,url+"1")==null);
            ok(SubtitlePolicy.origin(Collections.emptyList(),movie,url)==null);
            ok(!SubtitlePolicy.allowed(SubtitlePolicy.origin(Collections.singletonList(new Film(movie.data)),movie,url),
                okhttp3.HttpUrl.get(url),false));
            for(String invalid:new String[]{url+"?other",url.replace("CC","XX"),url.replace(host,host+".example.org"),
                    url.replace("https:","http:"),url.replace(".vtt",".html")}){
                ok(!SubtitlePolicy.allowed(origin,okhttp3.HttpUrl.get(invalid),false));
                if(!invalid.contains("XX"))ok(!SubtitlePolicy.allowed("modern\n"+invalid,okhttp3.HttpUrl.get(invalid),false));
            }
        }
        ok(SubtitlePolicy.allowed("archive:film",okhttp3.HttpUrl.get("https://ia1.us.archive.org/1/items/film/movie.vtt"),true));
        ok(SubtitlePolicy.endpoint("https://api.example.com/").equals("https://api.example.com/translate"));
        for(String bad:new String[]{"http://site.com","https://localhost/translate","https://example.com/translate?token=x",
            "https://127.0.0.1","https://key@example.com/"})try{SubtitlePolicy.endpoint(bad);ok(false);}catch(IOException expected){ok(true);}
        for(String privateLine:new String[]{"https://movie.example.com/path","name@example.org","C:\\private.srt","example.com","1.2.3.4"})
            ok(!SubtitlePolicy.transferable(privateLine));
        ok(SubtitlePolicy.language("en-US","").equals("en")&&SubtitlePolicy.language("zh-Hant","").isEmpty());
        JSONObject json=new JSONObject(SubtitlePolicy.body(Arrays.asList("Hello","Goodbye"),"en"));
        ok(json.length()==4&&json.getString("source").equals("en")&&json.getString("target").equals("zh")
            &&json.getJSONArray("q").length()==2&&json.getString("format").equals("text"));
        String response="{\"translatedText\":[\"你好\",\"再见\"]}";
        ok(SubtitlePolicy.parse(response,2).get(1).equals("再见"));
        try{SubtitlePolicy.parse(response,1);ok(false);}catch(IOException expected){ok(true);}
        try{SubtitlePolicy.body(Collections.singletonList("https://movie.example.com"),"en");ok(false);}catch(IOException expected){ok(true);}
        System.out.println("PASS subtitle host and movie boundaries, language selection, translation payload, response shape and private text");
    }
    static void unit()throws Exception{
        {
        long gradeNow=System.currentTimeMillis();
        JSONObject high=new JSONObject().put("url","https://example.org/high.mp4").put("width",3840).put("height",2160).put("durationSeconds",600);
        JSONObject hd=new JSONObject().put("url","https://example.org/hd.mp4").put("width",1920).put("height",1080).put("durationSeconds",600);
        JSONObject wrong=new JSONObject().put("url","https://example.org/other.mp4").put("width",1920).put("height",1440).put("durationSeconds",900);
        JSONObject raw=new JSONObject().put("id","test:multi").put("title","多档测试").put("year",2020).put("durationSeconds",600);
        JSONObject sd=new JSONObject().put("url","https://example.org/sd.mp4").put("width",854).put("height",480).put("durationSeconds",600);
        Film multi=new Film(new JSONObject(raw.toString()).put("sources",new JSONArray().put(high).put(hd).put(high).put(wrong).put(sd)));
        ok(Quality.available(multi,gradeNow).equals(Arrays.asList(2160,1080,480)));
        ok(!multi.longEnough()&&Quality.shelves(Collections.singletonList(multi)).get(Quality.UHD).isEmpty());
        ok(Routes.choose(Collections.singletonList(multi),multi,false,gradeNow).playable==multi);
        ok(new Film(new JSONObject().put("durationSeconds",900)).longEnough()&&new Film(new JSONObject()).longEnough());
        ok(!new Film(new JSONObject().put("durationSeconds",899)).longEnough());
        ok(Quality.visible(multi,Quality.UHD,true,gradeNow)&&Quality.visible(multi,Quality.HD,true,gradeNow));
        ok(!Quality.visible(multi,Quality.QHD,true,gradeNow)&&Quality.visible(multi,Quality.QHD,false,gradeNow));
        Film pending=new Film(new JSONObject(raw.toString()).put("pending",true));
        ok(!Quality.visible(pending,Quality.UHD,true,gradeNow)&&Quality.visible(pending,Quality.HD,false,gradeNow));
        JSONObject online=new JSONObject(high.toString()).put("community",true).put("verifiedAt",gradeNow);
        Film checked=new Film(new JSONObject(raw.toString()).put("sources",new JSONArray().put(online)));
        ok(Quality.visible(checked,Quality.UHD,true,gradeNow)&&!Quality.visible(checked,Quality.UHD,true,gradeNow+180000));
        ok(Quality.gradeLabel(4320).equals("8K")&&Quality.gradeLabel(1440).equals("2K"));
        }
        String sonyEndpoint="https://suoniapi.com/api.php/provide/vod";
        String sonyImage="https://snzypic.vip/upload/vod/20261201-2/0123456789abcdef0123456789abcdef.jpg";
        ok(Find.indexedPoster(sonyEndpoint,sonyImage).equals(sonyImage));
        for(String bad:new String[]{sonyImage+"?track=1",sonyImage.replace("https:","http:"),
                sonyImage.replace("snzypic.vip","127.0.0.1"),sonyImage.replace("/upload/vod/","/other/"),
                sonyImage.replace("snzypic.vip","snzypic.vip:443"),sonyImage.replace("abcdef","ABCDEF")})
            ok(Find.indexedPoster(sonyEndpoint,bad).isEmpty());
        ok(Find.indexedPoster("https://cj.yayazy.net/api.php/provide/vod",sonyImage).isEmpty());
        JSONArray artIndex=new JSONArray().put(new JSONObject().put("url",sonyEndpoint)
            .put("films",new JSONArray().put(new JSONObject().put("title","带画面的影片").put("year",2021)
                .put("ids",new JSONArray().put(11)).put("poster",sonyImage).put("region","法国")
                .put("genres",new JSONArray().put("剧情").put("喜剧")))));
        Find.installIndex(artIndex);
        Film withPoster=new Find(new JSONObject().put("name","索尼").put("url",sonyEndpoint),"").indexedPage(1).films.get(0);
        ok(withPoster.poster.equals(sonyImage)&&withPoster.data.optString("posterProvider").equals(sonyEndpoint));
        ok(withPoster.meta().contains("法国")&&withPoster.meta().contains("剧情"));
        JSONArray index=new JSONArray().put(new JSONObject().put("url","https://one.example/api")
            .put("films",new JSONArray()
                .put(new JSONObject().put("title","测试影片").put("year",2021)
                    .put("ids",new JSONArray().put(13).put(14).put("bad")))
                .put(new JSONObject().put("title","测试影片").put("year",2019)
                    .put("ids",new JSONArray().put(20)))
                .put(new JSONObject().put("title","测试影片续集").put("year",2021)
                    .put("ids",new JSONArray().put(30)))));
        Find.installIndex(index);
        ok(Find.indexedIds("https://two.example/api","测试影片",2021,Collections.emptySet()).isEmpty());
        ok(Find.indexedIds("https://one.example/api","测试影片",2020,Collections.emptySet()).isEmpty());
        Map<String,Find.IndexedFilm> indexed=Find.indexedIds("https://one.example/api","测试影片",2021,Collections.singleton("13"));
        ok(indexed.size()==2&&indexed.keySet().iterator().next().equals("14")&&indexed.get("14").year==2021);
        MovieQuery indexQuery=new MovieQuery("测试影片 2021");
        Film exactIndex=new Film(new JSONObject().put("title","测试影片").put("year",2021));
        Film wrongYear=new Film(new JSONObject().put("title","测试影片").put("year",2019));
        Film wrongTitle=new Film(new JSONObject().put("title","其他影片").put("year",2021));
        ok(Find.indexedMatch(exactIndex,indexed.get("14"),indexQuery));
        ok(!Find.indexedMatch(wrongYear,indexed.get("14"),indexQuery));
        ok(!Find.indexedMatch(wrongTitle,indexed.get("14"),indexQuery));
        ok(Find.indexedIds("https://one.example/api","测试影片",0,Collections.emptySet()).size()==4);
        ok(Find.indexedIds("https://one.example/api","测试",2021,Collections.emptySet()).size()==3);
        ok(Find.indexedIds("https://one.example/api","测",2021,Collections.emptySet()).isEmpty());
        List<String> requests=new ArrayList<>();
        JSONObject sourceRule=new JSONObject().put("name","样例").put("url","https://one.example/api");
        Find.Request mock=params->{
            requests.add(params);
            if(!params.equals("detail&ids=13,14,30"))throw new AssertionError("unexpected request "+params);
            JSONArray rows=new JSONArray()
                .put(new JSONObject().put("vod_id",13).put("vod_name","测试影片").put("vod_year",2021)
                    .put("type_name","剧情片").put("vod_play_url","https://video.example.org/movie.m3u8"))
                .put(new JSONObject().put("vod_id",14).put("vod_name","测试影片").put("vod_year",2019)
                    .put("type_name","剧情片").put("vod_play_url","https://video.example.org/other.m3u8"));
            return new JSONObject().put("code",1).put("list",rows);
        };
        List<Film> found=new Find(sourceRule,"测试影片 2021",Quality.HD,mock).lookup();
        ok(requests.equals(Collections.singletonList("detail&ids=13,14,30"))&&found.size()==1&&found.get(0).year==2021);
        requests.clear();
        ok(new Find(sourceRule,"完全没有此片",Quality.HD,mock).lookup().isEmpty()&&requests.isEmpty());
        ok(new Find(sourceRule,"测试影片 2020",Quality.HD,mock).lookup().isEmpty()&&requests.isEmpty());
        Find.Request standard=params->{requests.add(params);return new JSONObject().put("code",1).put("list",new JSONArray());};
        JSONObject ordinary=new JSONObject().put("name","普通站").put("url","https://two.example/api");
        ok(new Find(ordinary,"hello",Quality.HD,standard).lookup().isEmpty());
        ok(requests.equals(Collections.singletonList("detail&pg=1&wd=hello")));
        requests.clear();
        {
            Film seed=new Film(new JSONObject().put("id","feature:abc").put("title","春风")
                .put("originalTitle","Spring Wind").put("year",2021).put("durationSeconds",7200));
            Find.Request aliases=params->{
                requests.add(params);
                JSONArray rows=new JSONArray();
                if(params.endsWith("wd=Spring+Wind")||params.equals("detail&ids=13,14")){
                    String alias=params.contains("ids=")?"测试影片":"Spring Wind";
                    JSONObject good=new JSONObject().put("vod_id",13).put("vod_name",alias).put("vod_year",2021)
                        .put("vod_play_url","https://video.example.org/right.m3u8");
                    rows.put(new JSONObject(good.toString()).put("vod_id",14).put("vod_year",2019))
                        .put(new JSONObject(good.toString()).put("vod_id",15).put("vod_name",alias+" Second"))
                        .put(new JSONObject(good.toString()).put("vod_id",16).put("vod_duration",45))
                        .put(new JSONObject(good.toString()).put("vod_id",17).put("vod_pay",1))
                        .put(good);
                }
                return new JSONObject().put("code",1).put("list",rows);
            };
            Find live=new Find(ordinary,"春风 2021",Quality.HD,aliases);
            long end=System.nanoTime()+18_000_000_000L;
            Film hit=live.resolveCandidate(seed,end);
            ok(hit!=null&&hit.key().equals(seed.key())&&hit.title.equals(seed.title)&&hit.seconds==0&&hit.alt.equals(seed.alt));
            ok(requests.size()==2&&requests.get(1).equals("detail&pg=1&wd=Spring+Wind"));
            requests.clear();
            Film primary=new Film(new JSONObject(seed.data.toString()).put("title","Spring Wind").put("originalTitle","春风"));
            ok(new Find(ordinary,"Spring Wind 2021",Quality.HD,aliases).resolveCandidate(primary,end)!=null&&requests.size()==1);
            requests.clear();
            Film alternate=new Film(new JSONObject(seed.data.toString()).put("originalTitle","测试影片"));
            ok(new Find(sourceRule,"春风 2021",Quality.HD,aliases).resolveCandidate(alternate,end).key().equals(seed.key()));
            ok(requests.equals(Collections.singletonList("detail&ids=13,14")));
            requests.clear();
            for(String bad:new String[]{"https://example.org/film","me@example.org","春 风","%252Fprivate"}){
                ok(live.resolveCandidate(new Film(new JSONObject(seed.data.toString()).put("originalTitle",bad)),end)==null);
            }
            ok(live.resolveCandidate(new Film(new JSONObject(seed.data.toString()).put("id","web:untrusted")),end)==null);
            ok(live.resolveCandidate(seed,System.nanoTime()+1_000_000_000L)==null&&requests.size()==6);
            requests.clear();
            Thread.currentThread().interrupt();
            try{ok(live.resolveCandidate(seed,end)==null&&requests.isEmpty());}
            finally{Thread.interrupted();}
            Find.Request refusal=params->{requests.add(params);throw new IOException("HTTP 429");};
            try{new Find(ordinary,"春风 2021",Quality.HD,refusal).resolveCandidate(seed,end);ok(false);}
            catch(IOException expected){ok(requests.size()==1);}
            requests.clear();
        }
        Find indexedFeed=new Find(sourceRule,"",Quality.HD,mock);
        Find.Listing directory=indexedFeed.indexedPage(1);
        ok(requests.isEmpty()&&directory.pages==1&&directory.films.size()==3);
        ok(directory.films.stream().allMatch(Film::pending));
        Find.installIndex(new JSONArray());
        JSONObject missingRule=new JSONObject(sourceRule.toString()).put("indexCategory","4K电影");
        ok(new Find(missingRule,"测试影片 2021",Quality.HD,mock).lookup().isEmpty()&&requests.isEmpty());
        ok(new Find(missingRule,"",Quality.HD,mock).indexedPage(1).films.isEmpty()&&requests.isEmpty());
        Find.installIndex(json("site-index"));
        JSONArray rulesForDirectory=new JSONArray(),allRules=json("sources");
        JSONArray sonyOnly=new JSONArray();
        for(int i=0;i<allRules.length();i++){
            JSONObject r=allRules.getJSONObject(i);
            if(!r.optString("indexCategory").isEmpty())rulesForDirectory.put(r);
            if(r.optString("name").equals("索尼资源"))sonyOnly.put(r);
        }
        ok(sonyOnly.length()==1);
        List<Film> localMatch=Find.indexSuggestions(sonyOnly,"10号舱里的女人",9);
        ok(!localMatch.isEmpty()&&localMatch.get(0).title.equals("10号舱里的女人")
            &&localMatch.get(0).year==2025&&localMatch.get(0).pending()&&localMatch.get(0).sources.isEmpty());
        JSONObject resolvedData=new JSONObject(localMatch.get(0).data.toString()).put("pending",false)
            .put("sources",new JSONArray().put(new JSONObject().put("url","https://video.example.org/film.mp4")
                .put("community",true).put("verifiedAt",System.currentTimeMillis()).put("width",1920).put("height",1080)));
        Film mergedResult=localMatch.get(0).merge(new Film(resolvedData));
        ok(!mergedResult.pending()&&mergedResult.sources.size()==1&&mergedResult.title.equals(localMatch.get(0).title));
        ok(Find.indexSuggestions(sonyOnly,"10号",9).stream().anyMatch(f->f.title.equals("10号舱里的女人")));
        ok(Find.indexSuggestions(sonyOnly,"10号舱里的女人 2024",9).isEmpty());
        ok(Find.indexSuggestions(new JSONArray(),"10号舱里的女人",9).isEmpty());
        ok(Find.indexSuggestions(sonyOnly,"http://private.example",9).isEmpty());
        ok(Find.indexSuggestions(sonyOnly,"人",9).size()<=9);
        List<Film> directoryAll=Find.indexedDirectory(rulesForDirectory);
        ok(MovieQuery.safe("F1：狂飙飞车")&&MovieQuery.safe("Duki：来自世界尽头的说唱天王"));
        ok(!MovieQuery.safe("http:中文")&&!MovieQuery.safe("file:中文")&&!MovieQuery.safe("magnet:中文"));
        if(directoryAll.size()!=10180){
            Set<String> raw=new LinkedHashSet<>(),actual=new HashSet<>();
            JSONArray sites=json("site-index");
            for(int i=0;i<sites.length();i++){
                JSONArray list=sites.getJSONObject(i).getJSONArray("films");
                for(int j=0;j<list.length();j++){
                    JSONObject f=list.getJSONObject(j);raw.add(Film.norm(f.optString("title"))+":"+f.optInt("year"));
                }
            }
            for(Film f:directoryAll)actual.add(f.key());
            raw.removeAll(actual);
            throw new AssertionError("directory size "+directoryAll.size()+" missing "+raw);
        }
        ok(true);
        Set<String> directoryKeys=new HashSet<>();
        for(Film f:directoryAll)ok(directoryKeys.add(f.key()));
        ok(directoryAll.stream().filter(f->f.titleKey.equals(Film.norm("爱+战争"))).count()==1);
        Find.installIndex(new JSONArray());
        grades();translation();stations();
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
        List<Film> allGrades=new ArrayList<>();
        int offline=0,subtitles=0,cues=0,expectedFilms=0,routes=0,external=0,parallel=0;
        for(String name:new String[]{"films","classics","commons","modern"}){
            if((name.equals("commons")||name.equals("modern"))&&!Files.exists(content.resolve(name+".json")))continue;
            JSONArray list=json(name);expectedFilms+=list.length();
            for(int i=0;i<list.length();i++){
                Film f=new Film(list.getJSONObject(i),name.equals("modern"));
                ok(ids.add(f.id)&&!f.title.isEmpty()&&!f.sources.isEmpty());
                allGrades.add(f);routes+=f.sources.size();
                if(f.modern||f.id.startsWith("commons:")){
                    ok(f.classic()&&f.poster.startsWith("images/"));
                    for(Source source:f.sources)ok(source.score()>0&&Source.aligned(source.duration(f.seconds),f.seconds));
                    List<Source> ordered=new ArrayList<>(f.sources);
                    Quality.HD.sort(ordered,f.seconds);
                    if(ordered.stream().anyMatch(Quality.HD::matches))ok(Quality.HD.matches(ordered.get(0)));
                    for(Quality q:Quality.values()){
                        Source selected=q.best(ordered,true,s->true);
                        ok(selected==null?!ordered.stream().anyMatch(q::matches):q.matches(selected));
                    }
                }
                Map<String,List<Captions.Line>> languages=new HashMap<>();
                for(String art:new String[]{f.poster,f.backdrop}){
                    if(art.startsWith("https://"))ok(Net.resolve(null,art).startsWith("https://"));
                    else ok(!art.isEmpty()&&Files.isRegularFile(content.resolve(art)));
                }
                for(Source s:f.sources){
                    if(s.offline()){ok(Files.size(content.resolve(s.url))==s.bytes);offline++;}
                    else ok(Net.resolve(null,s.url).startsWith("https://"));
                }
                for(Source s:f.subtitles)if(!s.url.startsWith("subtitles/")){
                    ok(SubtitlePolicy.allowed(SubtitlePolicy.origin(Collections.singletonList(f),f,s.url),okhttp3.HttpUrl.get(s.url),false));external++;
                }else{
                    List<Captions.Line> lines=Captions.parse(Captions.decode(Files.readAllBytes(content.resolve(s.url)),s));
                    languages.put(s.data.optString("language"),lines);
                    int parsed=lines.size();
                    ok(parsed>0);subtitles++;cues+=parsed;
                    if(Captions.rank(s.label)==0)ok(Captions.rank(f.subtitles.get(Captions.preferred(f.subtitles)).label)==0);
                }
                if(f.modern&&languages.containsKey("zh-Hans")&&languages.containsKey("en")){
                    List<Captions.Line> zh=languages.get("zh-Hans"),en=languages.get("en");
                    ok(zh.size()==en.size());parallel+=zh.size();
                    for(int j=0;j<zh.size();j++){
                        Captions.Line z=zh.get(j),e=en.get(j);
                        ok(z.start==e.start&&z.end==e.end&&z.end<=f.seconds*1000L+1000);
                    }
                }
            }
        }
        ok(ids.size()==expectedFilms&&offline>=1&&subtitles>0&&cues>=subtitles);
        ForeignCatalog foreign=new ForeignCatalog(allGrades);
        List<ForeignCatalog.Entry> hdFilms=foreign.select(ForeignCatalog.ALL,false,Quality.AUTO);
        ok(hdFilms.size()>12&&hdFilms.stream().allMatch(e->e.grade>=720&&e.film.longEnough()));
        ok(hdFilms.stream().map(e->e.film.key()).distinct().count()==hdFilms.size());
        ok(ForeignCatalog.preview(hdFilms).size()==12);
        for(String site:new String[]{ForeignCatalog.NASA,ForeignCatalog.ARCHIVE,ForeignCatalog.COMMONS}){
            List<ForeignCatalog.Entry> group=foreign.select(site,false,Quality.AUTO);
            ok(!group.isEmpty());
            for(ForeignCatalog.Entry e:group)ok(e.film.sources.stream().anyMatch(s->
                s.score()==e.grade&&ForeignCatalog.host(s.url).equals(site)));
        }
        for(Quality fixed:Quality.FILTERS)for(ForeignCatalog.Entry e:foreign.select(ForeignCatalog.ALL,true,fixed))
            ok(e.grade==fixed.grade&&!e.film.subtitles.isEmpty());
        for(String rejected:new String[]{"http://archive.org/a","https://archive.org.example/a","https://nasa.gov.example/a",
                "https://upload.wikimedia.org@other.net/a","https://somewhere.net/a","videos/local.mp4"})
            ok(ForeignCatalog.host(rejected).isEmpty());
        System.out.println("PASS "+hdFilms.size()+" foreign HD films by media host, CC, grade and bounded preview");
        Map<Quality,List<Film>> shelves=Quality.shelves(allGrades);
        for(Quality grade:Quality.FILTERS){
            List<Film> list=shelves.get(grade);
            ok(list.size()==list.stream().map(f->f.id).distinct().count());
            for(Film f:list){
                ok(f.longEnough());
                String details=grade.details(f);
                ok(f.sources.stream().anyMatch(s->s.w>0&&s.h>0&&s.score()==grade.grade&&details.contains(s.size())));
                ok(f.subtitles.isEmpty()||details.contains("字幕"));
            }
            System.out.println("PASS "+grade.label+" shelf "+list.size()+" editions with grade-specific dimensions and sound");
        }
        for(String id:new String[]{"charge","spring","sprite-fright","dailydweebs","big-buck-bunny","sintel"})ok(ids.contains(id));
        ok(Source.quality(7680,4320).equals("8K"));
        Source high=new Source(new JSONObject().put("width",3840).put("height",1608));
        Source low=new Source(new JSONObject().put("width",1920).put("height",1080));
        Source local=new Source(new JSONObject().put("url","videos/demo.mp4"));
        List<Source> order=new ArrayList<>(Arrays.asList(high,low,local));
        Quality.HD.sort(order,100);ok(order.get(0)==low);
        Quality.AUTO.sort(order,100);ok(order.get(0)==local&&order.get(1)==high);
        Net.pause();
        try{Net.get("https://example.com/",1,true);ok(false);}
        catch(InterruptedIOException expected){ok(true);}
        finally{Net.resume();}
        ok(Source.quality(3840,1608).equals("4K")&&Source.quality(2880,2160).equals("4K"));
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
        System.out.println("PASS "+routes+" routes, "+external+" remote captions, "+parallel+" synchronized modern EN/ZH cue pairs");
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
    static void bt()throws Exception{
        JSONArray world=new JSONArray(new String(Files.readAllBytes(content.resolve("stations/bt-international.json")),StandardCharsets.UTF_8));
        JSONArray russian=new JSONArray(new String(Files.readAllBytes(content.resolve("stations/bt-russia.json")),StandardCharsets.UTF_8));
        JSONArray qhdRows=new JSONArray(new String(Files.readAllBytes(content.resolve("stations/bt-qhd.json")),StandardCharsets.UTF_8));
        List<BtCatalog.Entry> entries=BtCatalog.read(world,russian);
        JSONArray extra=new JSONArray(new String(Files.readAllBytes(content.resolve("stations/bt-upgrades.json")),StandardCharsets.UTF_8));
        List<BtCatalog.Entry> upgrades=BtCatalog.read(extra);
        ok(upgrades.size()==extra.length() && upgrades.stream().allMatch(e->e.minutes>=60));
        List<BtCatalog.Entry> hd=BtCatalog.read(qhdRows);
        ok(!hd.isEmpty() && hd.size()==qhdRows.length() && hd.stream().allMatch(e->BtCatalog.matches(e,"2K")&&!BtCatalog.matches(e,"4k")));
        ok(entries.size()==world.length()+russian.length());
        JSONArray longFilms=new JSONArray(new String(Files.readAllBytes(content.resolve("stations/bt-features.json")),StandardCharsets.UTF_8));
        List<BtCatalog.Entry> bulk=BtCatalog.expanded(longFilms,new ArrayList<>());
        ok(bulk.size()==longFilms.length()&&bulk.size()>1000&&bulk.stream().allMatch(e->e.minutes>=60&&e.grades>0));
        ok(bulk.stream().anyMatch(e->BtCatalog.matches(e,"4K")&&BtCatalog.matches(e,"1080p")&&BtCatalog.matches(e,"720p")));
        BtCatalog.Entry en=entries.stream().filter(e->e.title.equals("沙丘2")&&e.provider.equals("YTS")).findFirst().get();
        ok(BtCatalog.matches(en,"沙丘")&&BtCatalog.matches(en,"dune")&&!BtCatalog.matches(en,"其他片名"));
        String h="0123456789012345678901234567890123456789";
        String response="{\"status\":\"ok\",\"data\":{\"movies\":[{\"imdb_code\":\"tt15239678\",\"year\":2024,\"torrents\":[{\"quality\":\"2160p\",\"hash\":\""+h+"\",\"seeds\":10}]}]}}";
        BtCatalog.Entry feature=new BtCatalog.Entry(new JSONArray().put("tt15239678").put("Dune: Part Two").put("沙丘2").put(2024).put(166).put(11).put(1080));
        ok(BtCatalog.matches(feature,"升级") && BtCatalog.matches(feature,"tt15239678"));
        ok(BtCatalog.matches(feature,"") && BtCatalog.matches(feature,"   "));
        ok(BtCatalog.isGradeQuery(" 4K ") && BtCatalog.isGradeQuery("1080p") &&
            !BtCatalog.isGradeQuery("沙丘 4K") && !BtCatalog.isGradeQuery(""));
        Film same=new Film(new JSONObject().put("id","web:dune").put("title","沙丘2")
            .put("originalTitle","Dune: Part Two").put("year",2024).put("durationSeconds",9960));
        BtCatalog.Entry alias=new BtCatalog.Entry(new JSONArray().put("tt15239678").put("Dune: Part Two")
            .put("另一译名").put(2024).put(166).put(8).put(0));
        BtCatalog.Entry wrongYear=new BtCatalog.Entry(new JSONArray().put("tt15239678").put("Dune: Part Two")
            .put("沙丘2").put(2023).put(166).put(8).put(0));
        BtCatalog.Entry wrongCut=new BtCatalog.Entry(new JSONArray().put("tt15239678").put("Dune: Part Two")
            .put("沙丘2").put(2024).put(90).put(8).put(0));
        ok(BtCatalog.forFilm(same,Arrays.asList(feature,alias,wrongYear,wrongCut)).equals(Arrays.asList(feature,alias)));
        BtCatalog.Entry ambiguous=new BtCatalog.Entry(new JSONArray().put("tt99999999").put("Dune: Part Two")
            .put("沙丘2").put(2024).put(166).put(8).put(0));
        ok(BtCatalog.forFilm(same,Arrays.asList(feature,ambiguous)).isEmpty());
        Film noTime=new Film(new JSONObject().put("title","沙丘2").put("year",2024));
        ok(BtCatalog.forFilm(noTime,Arrays.asList(feature)).isEmpty());
        Film offline=new Film(new JSONObject().put("title","沙丘2").put("year",2024).put("durationSeconds",9960)
            .put("sources",new JSONArray().put(new JSONObject().put("url","videos/test.mp4"))));
        ok(BtCatalog.forFilm(offline,Arrays.asList(feature)).isEmpty());
        ok(BtCatalog.posterUrl("tt15239678").equals("https://images.metahub.space/poster/medium/tt15239678/img"));
        for(String invalid:new String[]{"","tt123","tt15239678/evil","https://example.com","TT15239678"})
            ok(BtCatalog.posterUrl(invalid).isEmpty());
        Film poster=new Film(new JSONObject().put("id","web:dune").put("title","沙丘2")
            .put("originalTitle","Dune: Part Two").put("year",2024).put("durationSeconds",9960).put("poster","images/example.jpg"));
        Film badPoster=new Film(new JSONObject().put("id","web:wrong").put("title","沙丘2")
            .put("year",2024).put("durationSeconds",5400).put("poster","images/wrong.jpg"));
        ok(BtCatalog.posterMatches(Arrays.asList(feature),Arrays.asList(poster,badPoster)).get(feature)==poster);
        Film collision=new Film(new JSONObject().put("id","web:collision").put("title","另一译名")
            .put("originalTitle","Dune: Part Two").put("year",2024).put("durationSeconds",9960).put("poster","images/other.jpg"));
        ok(BtCatalog.posterMatches(Arrays.asList(feature),Arrays.asList(poster,collision)).isEmpty());
        Film tagsFilm=new Film(new JSONObject(poster.data.toString()).put("region","美国 / 英国")
            .put("genres",new JSONArray().put("科幻").put("剧情")));
        Map<BtCatalog.Entry,Film> known=BtCatalog.matchedFilms(Arrays.asList(feature),Arrays.asList(tagsFilm),false);
        JSONArray extraTags=new JSONArray().put(new JSONArray().put("tt15239678").put("中国香港").put("冒险"))
            .put(new JSONArray().put("bad").put("无效地区").put("无效类型"));
        BtCatalog.Tags metadata=BtCatalog.tags(Arrays.asList(feature),known,extraTags).get(feature);
        ok(metadata.regions.containsAll(Arrays.asList("美国","英国","香港"))&&metadata.genres.containsAll(Arrays.asList("科幻","剧情","冒险")));
        ok(BtCatalog.filtered(feature,metadata,"2160p","美国","2020 年代","科幻",false,true));
        ok(!BtCatalog.filtered(feature,metadata,"1080p","美国","2020 年代","科幻",false,true));
        ok(!BtCatalog.filtered(feature,metadata,"2160p","法国","","",false,false));
        BtCatalog.Tags missing=BtCatalog.tags(Arrays.asList(feature),Collections.emptyMap(),new JSONArray()).get(feature);
        ok(BtCatalog.filtered(feature,missing,"","","","",false,false));
        ok(!BtCatalog.filtered(feature,missing,"","美国","","",false,false));
        BtCatalog.Entry noUpgrade=new BtCatalog.Entry(new JSONArray().put("tt15239678").put("Dune: Part Two")
            .put("沙丘2").put(2024).put(166).put(3).put(1080));
        ok(!BtCatalog.filtered(noUpgrade,null,"","","","",false,true));
        ok(BtCatalog.allowedGrades(feature,true).equals(Arrays.asList("2160p")));
        ok(BtCatalog.allowedGrades(feature,false).equals(Arrays.asList("2160p","1080p","720p")));
        ok(BtCatalog.allowedGrades(noUpgrade,true).isEmpty());
        String full=response.replace("\"year\":2024","\"year\":2024,\"runtime\":166");
        ok(BtCatalog.parse(feature,full.replace("2160p","720p"),"720p").startsWith("magnet:?"));
        boolean shortRejected=false;
        try{BtCatalog.parse(feature,full.replace("166","59"),"2160p");}catch(IOException expected){shortRejected=true;}
        ok(shortRejected);
        ok(BtCatalog.parse(en,response).startsWith("magnet:?xt=urn:btih:"+h));
        boolean failed=false;try{BtCatalog.parse(en,response.replace("tt15239678","tt0000000"));}catch(IOException expected){failed=true;}ok(failed);
        BtCatalog.Entry ru=entries.stream().filter(e->e.provider.equals("Rutor")).findFirst().get();
        ok(BtCatalog.parse(ru,"<div id=\"download\"><a href=\"magnet:?xt=urn:btih:"+h+"&amp;dn=x\">下载</a></div>").startsWith("magnet:?xt=urn:btih:"+h));
        BtCatalog.Entry qhd=new BtCatalog.Entry(new JSONObject().put("title","示例").put("originalTitle","Example").put("year",2024).put("quality","1440p").put("provider","NNM-Club").put("url","https://nnmclub.to/forum/viewtopic.php?t=123"));
        ok(qhd.valid()&&BtCatalog.parse(qhd,"<a href=\"magnet:?xt=urn:btih:"+h+"&amp;dn=x\">").startsWith("magnet:?xt=urn:btih:"+h));
        JSONObject query=new JSONObject().put("title","示例").put("originalTitle","Example").put("year",2024).put("quality","1440p").put("provider","NNM-Club").put("url","https://nnmclub.to/forum/viewtopic.php?t=123").put("searchUrl","https://nnmclub.to/?q=Example+2024&w=title");
        BtCatalog.Entry lookup=new BtCatalog.Entry(query);
        String heading="<td class=\"pcatHead\"><a href=\"viewtopic.php?t=123\" title=\"Example (2024) 1440p\">Example (2024) 1440p</a></td>";
        String linked=heading+"<a href=\"magnet:?xt=urn:btih:"+h+"\">磁力</a>";
        ok(lookup.valid()&&lookup.request().equals(query.getString("searchUrl"))&&BtCatalog.parse(lookup,linked).startsWith("magnet:?xt=urn:btih:"+h));
        failed=false;try{BtCatalog.parse(lookup,linked.replace("t=123","t=1234"));}catch(IOException expected){failed=true;}ok(failed);
        failed=false;try{BtCatalog.parse(lookup,linked.replace("1440p","1080p"));}catch(IOException expected){failed=true;}ok(failed);
        failed=false;try{BtCatalog.parse(lookup,linked.replace("2024","2023"));}catch(IOException expected){failed=true;}ok(failed);
        failed=false;try{BtCatalog.parse(lookup,heading+"<td class=\"pcatHead\">another</td><a href=\"magnet:?xt=urn:btih:"+h+"\">");}catch(IOException expected){failed=true;}ok(failed);
        ok(!new BtCatalog.Entry(new JSONObject(query.toString()).put("searchUrl","https://nnmclub.to/?q=Example+2024&w=title&extra=1")).valid());
        ok(BtCatalog.read(world,russian,new JSONArray()).size()==entries.size());
        failed=false;try{BtCatalog.parse(ru,"<div id=\"download\">无下载</div><a href=\"magnet:?xt=urn:btih:"+h+"\">其他电影</a>");}catch(IOException expected){failed=true;}ok(failed);
        ok(!new BtCatalog.Entry(new JSONObject().put("title","x").put("originalTitle","x").put("year",2024).put("quality","2160p").put("provider","Rutor").put("url","https://rutor.info.example.com/torrent/1/x")).valid());
        System.out.println("PASS BT index filtering, exact IMDb, magnet extraction and source restrictions");
    }
    static void verifiedBt()throws Exception{
        long now=System.currentTimeMillis();
        String id="0123456789ABCDEF0123456789ABCDEF01234567";
        byte[] digest=java.security.MessageDigest.getInstance("SHA-256").digest(id.getBytes(StandardCharsets.US_ASCII));
        StringBuilder hash=new StringBuilder();for(byte b:digest)hash.append(String.format(Locale.ROOT,"%02x",b&255));
        JSONObject row=new JSONObject().put("title","沙丘2").put("originalTitle","Dune: Part Two").put("year",2024)
            .put("imdb","tt15239678").put("provider","YTS")
            .put("url","https://movies-api.accel.li/api/v2/list_movies.json?query_term=tt15239678&limit=5")
            .put("quality","2160p").put("width",3840).put("height",1608).put("seconds",9960)
            .put("checkedAt",java.time.Instant.ofEpochMilli(now-1000).toString()).put("fingerprint",hash.toString());
        Film f=new Film(new JSONObject().put("id","feature:test").put("title","沙丘2")
            .put("originalTitle","Dune: Part Two").put("year",2024).put("durationSeconds",9960)
            .put("pending",true).put("sources",new JSONArray()));
        List<BtCatalog.Entry> listings=Collections.singletonList(new BtCatalog.Entry(new JSONObject(row.toString()).put("durationSeconds",9960)));
        BtVerified data=new BtVerified(new JSONArray().put(row),now,listings);
        ok(data.records.size()==1 && data.forFilm(f,Quality.UHD).size()==1 && data.forFilm(f,Quality.HD).isEmpty());
        ok(!data.records.get(0).matches(new Film(new JSONObject(f.data.toString()).put("year",2023))));
        ok(!data.records.get(0).matches(new Film(new JSONObject(f.data.toString()).put("durationSeconds",4500))));
        ok(data.addCards(Collections.singletonList(f)).isEmpty());
        List<Film> cards=data.addCards(Collections.emptyList());ok(cards.size()==1);
        Map<Quality,List<Film>> shelves=data.shelves(Quality.shelves(Collections.emptyList()),Arrays.asList(f,cards.get(0)));
        ok(shelves.get(Quality.UHD).size()==1 && shelves.get(Quality.HD).isEmpty());
        data.records.get(0).verify("magnet:?xt=urn:btih:"+id.toLowerCase(Locale.ROOT)+"&dn=x");
        String response="{\"status\":\"ok\",\"data\":{\"movies\":[{\"imdb_code\":\"tt15239678\",\"year\":2024,\"runtime\":166,\"torrents\":["+
            "{\"quality\":\"2160p\",\"hash\":\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\",\"seeds\":100},"+
            "{\"quality\":\"2160p\",\"hash\":\""+id+"\",\"seeds\":1}]}]}}";
        ok(BtCatalog.parse(data.records.get(0).source,response,"2160p",data.records.get(0)).contains(id.toLowerCase(Locale.ROOT)));
        BtCatalog.Entry other=new BtCatalog.Entry(new JSONObject(row.toString()).put("imdb","tt0000001")
            .put("url","https://movies-api.accel.li/api/v2/list_movies.json?query_term=tt0000001&limit=5")
            .put("durationSeconds",9960));
        boolean failed=false;try{BtCatalog.parse(other,response,"2160p",data.records.get(0));}catch(IOException expected){failed=true;}ok(failed);
        failed=false;try{data.records.get(0).verify("magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA");}catch(IOException expected){failed=true;}ok(failed);
        ok(new BtVerified(new JSONArray().put(new JSONObject(row.toString()).put("checkedAt",java.time.Instant.ofEpochMilli(now-30L*86400000).toString())),now,listings).records.isEmpty());
        ok(new BtVerified(new JSONArray().put(new JSONObject(row.toString()).put("seconds",120)),now,listings).records.isEmpty());
        ok(new BtVerified(new JSONArray().put(new JSONObject(row.toString()).put("seconds",36001)),now,listings).records.isEmpty());
        ok(new BtVerified(new JSONArray().put(new JSONObject(row.toString()).put("width",1920).put("height",1080)),now,listings).records.isEmpty());
        ok(new BtVerified(new JSONArray().put(new JSONObject(row.toString()).put("width",319)),now,listings).records.isEmpty());
        ok(new BtVerified(new JSONArray().put(new JSONObject(row.toString()).put("height",8641)),now,listings).records.isEmpty());
        ok(new BtVerified(new JSONArray().put(new JSONObject(row.toString()).put("fingerprint","garbage")),now,listings).records.isEmpty());
        ok(new BtVerified(new JSONArray().put(new JSONObject(row.toString()).put("url","https://other.example/")),now,listings).records.isEmpty());
        ok(new BtVerified(new JSONArray().put(row),now,Collections.emptyList()).records.isEmpty());
        ok(new BtVerified(new JSONArray(),now,listings).shelves(Quality.shelves(Collections.emptyList()),Collections.singletonList(f)).get(Quality.UHD).isEmpty());
        JSONObject ru=new JSONObject(row.toString()).put("title","测试影片").put("originalTitle","Test Film")
            .put("imdb","").put("provider","Rutor").put("url","https://rutor.info/torrent/123/test-film")
            .put("durationSeconds",9960);
        List<BtCatalog.Entry> russian=Collections.singletonList(new BtCatalog.Entry(ru));
        BtVerified rus=new BtVerified(new JSONArray().put(ru),now,russian);
        ok(rus.records.size()==1 && rus.addCards(Collections.emptyList()).size()==1 &&
            rus.addCards(Collections.emptyList()).get(0).id.startsWith("btverified:") &&
            rus.addCards(Collections.emptyList()).get(0).id.equals(rus.addCards(Collections.emptyList()).get(0).id));
        ok(new BtVerified(new JSONArray().put(new JSONObject(ru.toString()).put("imdb","tt15239678")),now,russian).records.isEmpty());
        System.out.println("PASS verified BT dimensions, time, cut, source, fingerprint and shelves");
    }
    public static void main(String[] args)throws Exception{content=Paths.get(args[0]);unit();bt();verifiedBt();if(Boolean.parseBoolean(args[1]))live();}
}
