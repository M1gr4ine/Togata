package app.togata;

import java.io.IOException;
import java.util.*;
import java.util.regex.Pattern;
import okhttp3.HttpUrl;
import org.json.*;

/** Only exact sidecars declared in the bundled catalogue. No playback addresses in translations. */
final class SubtitlePolicy {
    private static final Set<String> TIMED=new HashSet<>(Arrays.asList("action","title","lang","trackformat","origin"));
    private static final Pattern PRIVATE=Pattern.compile("(?i)(?:https?:|ftp:|://|www\\.|@|[\\\\/]|\\b[a-z0-9-]+\\.[a-z]{2,24}\\b|\\b\\d{1,3}(?:\\.\\d{1,3}){3}\\b|\\p{Cc})");
    private static final Set<String> MODERN=new HashSet<>(Arrays.asList(
        "assets.science.nasa.gov","images-assets.nasa.gov","www.eso.org","www.valkaama.com"));
    private static final Pattern DOMINION_CC=Pattern.compile(
        "https://dominionmovement\\.com/downloads/subtitles/Dominion\\.(Chinese|Chinese_traditional|English)\\.srt");
    static String origin(List<Film> catalog,Film requested,String raw){
        for(Film film:catalog)if(film.id.equals(requested.id)&&film.key().equals(requested.key())
                &&film.subtitles.stream().anyMatch(s->!s.community()&&s.url.equals(raw))){
            if(film.recent()!=null&&requested.sources.stream().noneMatch(s->!s.community()&&
                film.sources.stream().anyMatch(t->!t.community()&&s.url.equals(t.url))))return null;
            if(film.id.startsWith("world:ia-")||film.id.startsWith("recent:ia-")){
                HttpUrl sidecar=HttpUrl.parse(raw);
                if(sidecar==null||!raw.startsWith("https://archive.org/download/")||sidecar.pathSize()<3||
                    sidecar.pathSize()>6||raw.matches("(?i).*(?:/\\.{1,2}/|%2e|%2f|%5c|%25|\\\\).*"))return null;
                String item=sidecar.pathSegments().get(1);
                if(!item.matches("[A-Za-z0-9._-]+"))return null;
                for(Source s:film.sources)if(!s.community()&&s.url.startsWith("https://archive.org/download/"+item+"/"))
                    return "world\n"+sidecar;
                return null;
            }
            if(film.recent()!=null){
                if(film.id.equals("recent:world-dominion"))
                    return DOMINION_CC.matcher(raw).matches()&&film.sources.stream()
                        .anyMatch(s->!s.community()&&ForeignCatalog.dominion(s.url))?"dominion\n"+raw:null;
                HttpUrl text=HttpUrl.parse(raw);
                if(text==null||raw.matches("(?i).*(?:/\\.{1,2}/|%2e|%2f|%5c|%25|\\\\).*"))return null;
                for(Source source:film.sources){
                    if(source.community())continue;
                    HttpUrl video=HttpUrl.parse(source.url);
                    if(video==null||!video.isHttps())continue;
                    if(film.id.startsWith("recent:world-")&&video.host().equals("upload.wikimedia.org")
                        &&video.encodedPath().startsWith("/wikipedia/commons/")&&video.pathSize()==5
                        &&("File:"+video.pathSegments().get(4)).equals(text.queryParameter("title")))
                        return "timed\n"+text;
                    if(film.id.startsWith("recent:docs-")&&video.host().equals("images-assets.nasa.gov")
                        &&video.host().equals(text.host())&&video.pathSize()==3&&text.pathSize()==3
                        &&video.pathSegments().get(0).equals("video")
                        &&video.pathSegments().subList(0,2).equals(text.pathSegments().subList(0,2)))
                        return "modern\n"+text;
                }
                return null;
            }
            if(!film.modern)return legacy(film,raw);
            if(film.id.equals("archive:valkaama")&&raw.startsWith("https://archive.org/download/valkaama/"))return film.id;
            HttpUrl url=HttpUrl.parse(raw);
            return url==null?null:"modern\n"+url;
        }
        return null;
    }
    private static String legacy(Film film,String raw){
        if(!film.id.startsWith("archive:"))return film.id;
        HttpUrl text=HttpUrl.parse(raw);
        if(text==null||text.pathSize()!=3)return film.id;
        String item=text.pathSegments().get(1);
        // The restored edition can have a different Archive item from the original.
        // Only the bundled sources may establish this relationship.
        for(Source s:film.sources)if(!s.community()&&s.url.startsWith("https://archive.org/download/")){
            HttpUrl video=HttpUrl.parse(s.url);
            if(video!=null&&video.pathSize()>=3&&video.pathSegments().get(1).equals(item))return "archive:"+item;
        }
        return film.id;
    }
    static boolean allowed(String id,HttpUrl url,boolean redirected){
        if(id==null||url==null||!url.isHttps()||url.port()!=443||url.fragment()!=null||
           !url.username().isEmpty()||!url.password().isEmpty())return false;
        if(id.startsWith("dominion\n"))
            return !redirected&&id.equals("dominion\n"+url)&&DOMINION_CC.matcher(url.toString()).matches();
        if(id.startsWith("world\n")){
            HttpUrl original=HttpUrl.parse(id.substring(6));
            if(original==null||!original.host().equals("archive.org")||original.pathSize()<3||original.pathSize()>6||
                !original.pathSegments().get(0).equals("download")||url.query()!=null)return false;
            for(String p:url.pathSegments())if(p.isEmpty()||p.matches(".*[/\\\\%\\p{Cc}].*")||p.equals(".")||p.equals(".."))return false;
            if(!url.encodedPath().matches("(?i)/.+\\.(srt|vtt)"))return false;
            if(url.equals(original))return true;
            if(!redirected||!url.host().endsWith(".archive.org"))return false;
            List<String> path=url.pathSegments();
            int start=path.size()-original.pathSize();
            return start>=0&&start<=2&&"items".equals(path.get(start))&&
                path.subList(start+1,path.size()).equals(original.pathSegments().subList(1,original.pathSize()));
        }
        if(id.startsWith("modern\n"))return !redirected&&id.equals("modern\n"+url)&&MODERN.contains(url.host())
            &&url.query()==null&&url.encodedPath().toLowerCase(Locale.ROOT).matches("/.+\\.(vtt|srt)");
        if(id.startsWith("timed\n")&&(redirected||!id.equals("timed\n"+url)))return false;
        if(id.startsWith("commons:")||id.startsWith("timed\n")){
            String title=url.queryParameter("title"),language=url.queryParameter("lang");
            return url.host().equals("commons.wikimedia.org")&&url.encodedPath().equals("/w/api.php")
                &&url.querySize()==url.queryParameterNames().size()&&TIMED.containsAll(url.queryParameterNames())
                &&"timedtext".equals(url.queryParameter("action"))&&"vtt".equals(url.queryParameter("trackformat"))
                &&title!=null&&title.startsWith("File:")&&title.length()>5&&title.length()<=400
                &&language!=null&&language.matches("[a-zA-Z-]{2,16}")
                &&(!url.queryParameterNames().contains("origin")||"*".equals(url.queryParameter("origin")));
        }
        if(!id.startsWith("archive:")||url.query()!=null||!(url.host().equals("archive.org")||
                redirected&&url.host().endsWith(".archive.org")))return false;
        List<String> parts=url.pathSegments();
        if(parts.size()<3)return false;
        int base=parts.size()-3;
        String file=parts.get(base+2);
        return (base==0&&parts.get(0).equals("download")||redirected&&parts.get(base).equals("items"))
            &&parts.get(base+1).equals(id.substring(8))&&file.matches("(?i)[^/\\\\\\p{Cc}]+\\.(srt|vtt)");
    }
    static String endpoint(String input)throws IOException{
        if(input==null||input.length()>1024||!input.trim().startsWith("https://"))throw new IOException();
        HttpUrl url=HttpUrl.get(Net.resolve(null,input.trim()));
        if(url.query()!=null||!url.encodedPath().matches("/(?:[a-zA-Z0-9_~-]+/)*(?:translate)?"))throw new IOException();
        return url.toString()+(url.encodedPath().endsWith("/")?"translate":"");
    }
    static String language(String tag,String label){
        String code=Locale.forLanguageTag(tag.replace('_','-')).getLanguage();
        if(code.equals("eng")||code.isEmpty()&&label.toLowerCase(Locale.ROOT).matches(".*(english|英语|英文).*"))return "en";
        return code.matches("[a-z]{2}")&&!code.equals("zh")?code:"";
    }
    static boolean transferable(String cue){
        return cue!=null&&!cue.trim().isEmpty()&&cue.length()<=500&&!PRIVATE.matcher(cue.replace('\n',' ')).find();
    }
    static String body(List<String> cues,String lang)throws IOException{
        if(cues.isEmpty()||cues.size()>8||!lang.matches("[a-z]{2}")||lang.equals("zh"))throw new IOException();
        JSONArray array=new JSONArray();
        for(String cue:cues){if(!transferable(cue))throw new IOException();array.put(cue);}
        try{return new JSONObject().put("q",array).put("source",lang).put("target","zh").put("format","text").toString();}
        catch(JSONException ex){throw new IOException(ex);}
    }
    static List<String> parse(String json,int expected)throws IOException{
        try{
            Object result=new JSONObject(json).get("translatedText");
            JSONArray rows=result instanceof JSONArray?(JSONArray)result:new JSONArray().put(result);
            if(rows.length()!=expected)throw new IOException();
            List<String> text=new ArrayList<>();
            for(int i=0;i<rows.length();i++){
                Object value=rows.get(i);
                if(!(value instanceof String))throw new IOException();
                text.add(clean((String)value));
            }
            return text;
        }catch(JSONException ex){throw new IOException(ex);}
    }
    static String clean(String value)throws IOException{
        String text=value.replaceAll("[\\p{Cf}\\p{Cc}]+"," ").trim();
        if(text.isEmpty()||text.length()>1200)throw new IOException();
        return text;
    }
}
