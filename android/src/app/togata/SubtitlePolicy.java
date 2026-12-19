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
        "assets.science.nasa.gov","www.eso.org","www.valkaama.com"));
    static String origin(List<Film> catalog,Film requested,String raw){
        for(Film film:catalog)if(film.id.equals(requested.id)&&film.key().equals(requested.key())
                &&film.subtitles.stream().anyMatch(s->!s.community()&&s.url.equals(raw))){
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
        if(id.startsWith("modern\n"))return !redirected&&id.equals("modern\n"+url)&&MODERN.contains(url.host())
            &&url.query()==null&&url.encodedPath().toLowerCase(Locale.ROOT).matches("/.+\\.(vtt|srt)");
        if(id.startsWith("commons:")){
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
