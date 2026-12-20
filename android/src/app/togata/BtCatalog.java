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
        final int year;
        Entry(JSONObject o) {
            title=o.optString("title");original=o.optString("originalTitle");
            imdb=o.optString("imdb");url=o.optString("url");
            quality=o.optString("quality");provider=o.optString("provider");year=o.optInt("year");searchUrl=o.optString("searchUrl");
        }
        boolean valid() {
            if(title.isEmpty()||original.isEmpty()||year<2021||year>2026||!quality.matches("(?i)2160p|1440p|4k|2k"))return false;
            if(!searchUrl.isEmpty() && (!provider.equals("NNM-Club") ||
                !searchUrl.matches("https://nnmclub\\.to/\\?q=[A-Za-z0-9+%._-]{1,200}&w=title")))return false;
            if(provider.equals("YTS"))return imdb.matches("tt[0-9]{7,10}") &&
                url.equals("https://movies-api.accel.li/api/v2/list_movies.json?query_term="+imdb+"&limit=5");
            return provider.equals("Rutor")&&url.matches("https://rutor\\.info/torrent/[0-9]+/[a-zA-Z0-9_.*-]+") ||
                provider.equals("NNM-Club")&&url.matches("https://nnmclub\\.to/forum/viewtopic\\.php\\?t=[0-9]+");
        }
        String label(){return title+" · "+year+"\n"+original+" · "+quality+" 站点标称 · "+provider;}
        String request(){return searchUrl.isEmpty()?url:searchUrl;}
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
        if(q.equals("2k")||q.equals("1440p"))return e.quality.equals("1440p");
        if(q.equals("4k")||q.equals("2160p"))return e.quality.equals("2160p");
        return q.isEmpty()||(e.title+" "+e.original+" "+e.year+" "+e.provider+" "+e.imdb).toLowerCase(Locale.ROOT).contains(q);
    }
    static String magnet(String hash,String name)throws IOException{
        if(!hash.matches("(?i)[a-f0-9]{40}"))throw new IOException("资源标识格式不正确");
        try{return "magnet:?xt=urn:btih:"+hash.toLowerCase(Locale.ROOT)+"&dn="+URLEncoder.encode(name,"UTF-8")+
            "&tr="+URLEncoder.encode("udp://tracker.opentrackr.org:1337/announce","UTF-8");}
        catch(UnsupportedEncodingException impossible){throw new IOException(impossible);}
    }
    static String parse(Entry entry,String body)throws IOException{
        if(!entry.valid())throw new IOException("不支持的来源");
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
                    !Pattern.compile("(?i)(?<![0-9])1440p(?![a-z0-9])").matcher(h).find())continue;
                if(block!=null)throw new IOException("多个匹配结果");
                block=body.substring(ends.get(i),i+1<starts.size()?starts.get(i+1):body.length());
            }
            if(block==null)throw new IOException("未找到对应 2K 条目");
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
                JSONArray torrents=film.optJSONArray("torrents");if(torrents==null)continue;
                for(int j=0;j<torrents.length();j++){
                    JSONObject t=torrents.optJSONObject(j);
                    if(t==null||!t.optString("quality").equals("2160p")||!t.optString("hash").matches("(?i)[a-f0-9]{40}"))continue;
                    if(best==null||t.optInt("seeds")>best.optInt("seeds"))best=t;
                }
            }
            if(best==null)throw new IOException("未找到匹配的 4K 版本");
            return magnet(best.getString("hash"),entry.original+" "+entry.year);
        }catch(JSONException ex){throw new IOException("站点返回格式有误",ex);}
    }
}
