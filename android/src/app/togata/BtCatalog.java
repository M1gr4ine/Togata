package app.togata;

import org.json.*;
import java.net.*;
import java.util.*;
import java.util.regex.*;
import java.io.*;

/** User-selected catalogue results, kept separate from verified playable films. */
final class BtCatalog {
    static final class Entry {
        final String title,original,imdb,url,quality,provider,searchUrl;
        final int year,minutes,grades,prior;
        final String search;
        Entry(JSONArray row) {
            imdb=row.optString(0);original=row.optString(1);String local=row.optString(2);
            title=local.isEmpty()?original:local;
            year=row.optInt(3);minutes=row.optInt(4);grades=row.optInt(5);prior=row.optInt(6);
            url="https://movies-api.accel.li/api/v2/list_movies.json?query_term="+imdb+"&limit=5";
            searchUrl="";provider="YTS";
            quality=grades>=8?"2160p":grades>=4?"1440p":grades>=2?"1080p":"720p";
            search=terms();
        }
        private String terms(){return (title+" "+original+" "+year+" "+provider+" "+imdb).toLowerCase(Locale.ROOT);}
        Entry(JSONObject o) {
            title=o.optString("title");original=o.optString("originalTitle");
            imdb=o.optString("imdb");url=o.optString("url");
            quality=o.optString("quality");provider=o.optString("provider");year=o.optInt("year");searchUrl=o.optString("searchUrl");
            minutes=o.optInt("durationSeconds")/60;grades=bit(quality);prior=o.optInt("upgradeFrom");search=terms();
        }
        boolean has(String grade){return (grades&bit(grade))!=0;}
        boolean valid() {
            if(title.isEmpty()||original.isEmpty()||year<1888||year>2100||grades<=0||grades>15||bit(quality)==0)return false;
            if(!searchUrl.isEmpty() && (!provider.equals("NNM-Club") ||
                !searchUrl.matches("https://nnmclub\\.to/\\?q=[A-Za-z0-9+%._-]{1,450}&w=title")))return false;
            if(provider.equals("YTS"))return imdb.matches("tt[0-9]{7,10}") &&
                url.equals("https://movies-api.accel.li/api/v2/list_movies.json?query_term="+imdb+"&limit=5");
            return provider.equals("Rutor")&&url.matches("https://rutor\\.info/torrent/[0-9]+/[a-zA-Z0-9_.*-]+") ||
                provider.equals("NNM-Club")&&url.matches("https://nnmclub\\.to/forum/viewtopic\\.php\\?t=[0-9]+");
        }
        String label(){
            List<String> labels=new ArrayList<>();
            for(String q:TIERS)if(has(q))labels.add(pretty(q));
            return title+" · "+year+(minutes>0?" · "+minutes+" 分":"")+(prior>0?" · 原 "+prior+"p":"")+"\n"+
                (title.equals(original)?"":original+" · ")+String.join(" / ",labels)+" · "+provider;
        }
        String request(){return searchUrl.isEmpty()?url:searchUrl;}
    }
    static final String[] TIERS={"2160p","1440p","1080p","720p"};
    static int bit(String q){
        switch(q){case "2160p":return 8;case "1440p":return 4;case "1080p":return 2;case "720p":return 1;default:return 0;}
    }
    static String pretty(String q){return q.equals("2160p")?"4K":q.equals("1440p")?"2K":q;}
    static List<Entry> expanded(JSONArray data,List<Entry> curated){
        Set<String> seen=new HashSet<>();List<Entry> out=new ArrayList<>();
        for(int i=0;i<data.length();i++){
            JSONArray row=data.optJSONArray(i);
            if(row==null||row.length()!=7)continue;
            Entry entry=new Entry(row);
            if(entry.minutes<60||entry.minutes>600||!entry.valid()||!seen.add(entry.imdb))continue;
            out.add(entry);
        }
        for(Entry entry:curated)if(!entry.provider.equals("YTS")||seen.add(entry.imdb))out.add(entry);
        out.sort(Comparator.comparingInt(e->e.prior>0?0:!e.provider.equals("YTS")||!e.title.equals(e.original)?1:2));
        return out;
    }
    static List<Entry> read(JSONArray... lists) {
        List<Entry> out=new ArrayList<>();
        for(JSONArray list:lists)for(int i=0;i<list.length();i++){
            JSONObject row=list.optJSONObject(i);if(row==null)continue;
            Entry e=new Entry(row);if(e.valid())out.add(e);
        }
        return out;
    }
    static boolean matches(Entry e,String query){
        String q=query.trim().toLowerCase(Locale.ROOT);
        if(q.equals("升级"))return e.prior>0;
        if(q.equals("2k"))q="1440p";
        if(q.equals("4k"))q="2160p";
        if(bit(q)>0)return e.has(q);
        return q.isEmpty()||e.search.contains(q);
    }
    static String magnet(String hash,String name)throws IOException{
        if(!hash.matches("(?i)[a-f0-9]{40}"))throw new IOException("资源标识格式不正确");
        try{return "magnet:?xt=urn:btih:"+hash.toLowerCase(Locale.ROOT)+"&dn="+URLEncoder.encode(name,"UTF-8")+
            "&tr="+URLEncoder.encode("udp://tracker.opentrackr.org:1337/announce","UTF-8");}
        catch(UnsupportedEncodingException impossible){throw new IOException(impossible);}
    }
    static String parse(Entry entry,String body)throws IOException{return parse(entry,body,entry.quality);}
    static String parse(Entry entry,String body,String grade)throws IOException{
        return parse(entry,body,grade,null);
    }
    static String parse(Entry entry,String body,String grade,BtVerified.Record record)throws IOException{
        if(!entry.has(grade))throw new IOException("当前站点没有所选版本");
        if(!entry.valid())throw new IOException("不支持的来源");
        if(record!=null && (!record.source.provider.equals(entry.provider) ||
            !record.source.url.equals(entry.url) || record.source.year!=entry.year ||
            !record.grade.equals(grade) || !entry.imdb.isEmpty()&&!record.source.imdb.equals(entry.imdb)))
            throw new IOException("来源或影片不匹配");
        if(entry.provider.equals("Rutor")){
            Matcher section=Pattern.compile("(?is)<div\\b[^>]*\\bid\\s*=\\s*['\"]download['\"][^>]*>(.*?)</div\\s*>").matcher(body);
            if(!section.find())throw new IOException("站点主下载区不存在");
            body=section.group(1);
        }
        if(entry.provider.equals("NNM-Club")&&!entry.searchUrl.isEmpty()){
            Matcher headers=Pattern.compile("(?is)<td\\b[^>]*\\bclass\\s*=\\s*['\"]pcatHead['\"][^>]*>(.*?)</td\\s*>").matcher(body);
            List<Integer> starts=new ArrayList<>(),ends=new ArrayList<>();
            List<String> headings=new ArrayList<>();
            while(headers.find()){starts.add(headers.start());ends.add(headers.end());headings.add(headers.group(1));}
            String id=entry.url.substring(entry.url.lastIndexOf('=')+1);
            String block=null;
            for(int i=0;i<headings.size();i++){
                String h=headings.get(i);
                if(!Pattern.compile("(?i)href\\s*=\\s*['\"](?:https://nnmclub\\.to/forum/)?viewtopic\\.php\\?t="+Pattern.quote(id)+"['\"]").matcher(h).find())continue;
                if(!Pattern.compile("(?<![0-9])"+entry.year+"(?![0-9])").matcher(h).find() ||
                    !Pattern.compile("(?i)(?<![0-9])"+Pattern.quote(grade)+"(?![a-z0-9])").matcher(h).find())continue;
                if(block!=null)throw new IOException("多个匹配结果");
                block=body.substring(ends.get(i),i+1<starts.size()?starts.get(i+1):body.length());
            }
            if(block==null)throw new IOException("未找到对应画质的条目");
            Matcher match=Pattern.compile("(?i)href\\s*=\\s*['\"]magnet:\\?xt=urn:btih:([a-f0-9]{40})(?:[&'\"#]|$)").matcher(block);
            if(!match.find())throw new IOException("该条目没有磁力链接");
            String hash=match.group(1);
            if(match.find())throw new IOException("该条目包含多个磁力链接");
            return magnet(hash,entry.original+" "+entry.year);
        }
        if(entry.provider.equals("Rutor")||entry.provider.equals("NNM-Club")){
            Matcher m=Pattern.compile("(?i)href\\s*=\\s*['\"]magnet:\\?xt=urn:btih:([a-f0-9]{40})(?:[&'\"#]|$)").matcher(body);
            if(!m.find())throw new IOException("站点没有提供磁力链接");
            return magnet(m.group(1),entry.original+" "+entry.year);
        }
        try{
            JSONObject root=new JSONObject(body);
            if(!root.optString("status").equals("ok"))throw new IOException("站点搜索失败");
            JSONArray movies=root.getJSONObject("data").optJSONArray("movies");
            if(movies==null)throw new IOException("未找到影片");
            JSONObject best=null;
            for(int i=0;i<movies.length();i++){
                JSONObject film=movies.optJSONObject(i);
                if(film==null||!entry.imdb.equals(film.optString("imdb_code"))||film.optInt("year")!=entry.year)continue;
                int minutes=film.optInt("runtime");
                if(entry.minutes>0 && (minutes<60||minutes>600||Math.abs(entry.minutes-minutes)>Math.max(3,entry.minutes/20)))continue;
                JSONArray torrents=film.optJSONArray("torrents");if(torrents==null)continue;
                for(int j=0;j<torrents.length();j++){
                    JSONObject t=torrents.optJSONObject(j);
                    if(t==null||!t.optString("quality").equals(grade)||!t.optString("hash").matches("(?i)[a-f0-9]{40}"))continue;
                    if(record!=null){
                        try{record.verify(magnet(t.optString("hash"),entry.original+" "+entry.year));}
                        catch(IOException mismatch){continue;}
                    }
                    if(best==null||t.optInt("seeds")>best.optInt("seeds"))best=t;
                }
            }
            if(best==null)throw new IOException("未找到匹配的 "+pretty(grade)+" 版本");
            return magnet(best.getString("hash"),entry.original+" "+entry.year);
        }catch(JSONException ex){throw new IOException("站点返回格式有误",ex);}
    }
}
