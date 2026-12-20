package app.togata;

import org.json.*;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.security.*;
import java.time.*;
import java.util.*;
import java.util.regex.*;

/** The persisted record is a past measurement, not a current playback URL. */
final class BtVerified {
    static final class Record {
        final BtCatalog.Entry source;
        final String grade,fingerprint;
        final int seconds,width,height;
        final long checked;
        Record(JSONObject row,BtCatalog.Entry listing) throws Exception {
            source=listing;
            grade=row.getString("quality");fingerprint=row.getString("fingerprint");
            seconds=row.getInt("seconds");width=row.getInt("width");height=row.getInt("height");
            checked=OffsetDateTime.parse(row.getString("checkedAt")).toInstant().toEpochMilli();
        }
        boolean valid(long now){
            return source.valid() && (!source.provider.equals("YTS") || source.imdb.matches("tt[0-9]{7,10}")) &&
                width>=320 && width<=16384 && height>=240 && height<=8640 &&
                source.year>=1888 && seconds>=3600 && seconds<=36000 &&
                fingerprint.matches("[0-9a-f]{64}") && checked<=now &&
                now-checked<30L*24*60*60*1000 && source.has(grade) && BtCatalog.bit(grade)>0 &&
                (source.minutes<=0 || Math.abs((long)seconds-source.minutes*60L)<=
                    Math.max(90,Math.max(seconds,source.minutes*60)*0.065)) &&
                Quality.grade(width,height)==Integer.parseInt(grade.substring(0,grade.length()-1));
        }
        boolean matches(Film f){
            if(f.year!=source.year || f.seconds<3600 || !Source.sameCut(f.seconds,seconds))return false;
            String a=Film.norm(source.title),b=Film.norm(source.original);
            return !a.isEmpty() && (a.equals(f.titleKey)||a.equals(f.altKey)) ||
                !b.isEmpty() && (b.equals(f.titleKey)||b.equals(f.altKey));
        }
        void verify(String magnet)throws IOException{
            Matcher m=Pattern.compile("(?i)^magnet:\\?xt=urn:btih:([0-9a-f]{40})(?:&|$)").matcher(magnet);
            if(!m.find())throw new IOException("资源标识不匹配");
            try{
                byte[] digest=MessageDigest.getInstance("SHA-256").digest(m.group(1).toUpperCase(Locale.ROOT).getBytes(StandardCharsets.US_ASCII));
                StringBuilder value=new StringBuilder();for(byte b:digest)value.append(String.format(Locale.ROOT,"%02x",b&255));
                if(!MessageDigest.isEqual(value.toString().getBytes(StandardCharsets.US_ASCII),fingerprint.getBytes(StandardCharsets.US_ASCII)))
                    throw new IOException("资源与验证记录不一致");
            }catch(NoSuchAlgorithmException e){throw new IOException(e);}
        }
    }
    final List<Record> records=new ArrayList<>();
    private final Map<String,List<Record>> titles=new HashMap<>();
    private static String key(String title,int year){return Film.norm(title)+":"+year;}
    private void index(String title,int year,Record row){
        String k=key(title,year);if(Film.norm(title).isEmpty())return;
        List<Record> list=titles.computeIfAbsent(k,ignored->new ArrayList<>());
        if(!list.contains(row))list.add(row);
    }
    BtVerified(JSONArray data,long now,List<BtCatalog.Entry> listings){
        Map<String,List<BtCatalog.Entry>> bySource=new HashMap<>();
        for(BtCatalog.Entry e:listings)bySource.computeIfAbsent(e.provider+"\n"+e.url,ignored->new ArrayList<>()).add(e);
        for(int i=0;i<data.length();i++){
            JSONObject row=data.optJSONObject(i);if(row==null)continue;
            for(BtCatalog.Entry e:bySource.getOrDefault(row.optString("provider")+"\n"+row.optString("url"),Collections.emptyList())){
                if(!e.title.equals(row.optString("title")) || !e.original.equals(row.optString("originalTitle")) ||
                    !e.imdb.equals(row.optString("imdb")) || e.year!=row.optInt("year"))continue;
                try{Record r=new Record(row,e);if(r.valid(now)){
                    records.add(r);index(r.source.title,r.source.year,r);index(r.source.original,r.source.year,r);break;
                }}catch(Exception ignored){}
            }
        }
    }
    List<Record> forFilm(Film f,Quality grade){
        List<Record> out=new ArrayList<>();
        long now=System.currentTimeMillis();
        Set<Record> options=new LinkedHashSet<>(titles.getOrDefault(key(f.title,f.year),Collections.emptyList()));
        options.addAll(titles.getOrDefault(key(f.alt,f.year),Collections.emptyList()));
        for(Record r:options)if(r.valid(now)&&(grade==null||grade==Quality.AUTO||r.grade.equals(grade.grade+"p"))&&r.matches(f))out.add(r);
        return out;
    }
    List<Film> addCards(List<Film> catalog){
        List<Film> added=new ArrayList<>();
        Map<String,List<Film>> lookup=new HashMap<>();
        for(Film f:catalog){
            lookup.computeIfAbsent(key(f.title,f.year),ignored->new ArrayList<>()).add(f);
            if(!f.alt.isEmpty())lookup.computeIfAbsent(key(f.alt,f.year),ignored->new ArrayList<>()).add(f);
        }
        for(Record r:records){
            List<Film> possible=new ArrayList<>(lookup.getOrDefault(key(r.source.title,r.source.year),Collections.emptyList()));
            possible.addAll(lookup.getOrDefault(key(r.source.original,r.source.year),Collections.emptyList()));
            boolean present=false;for(Film f:possible)if(r.matches(f)){present=true;break;}
            if(present)continue;
            try{
                byte[] digest=MessageDigest.getInstance("SHA-256").digest((r.source.provider+"\n"+r.source.url).getBytes(StandardCharsets.UTF_8));
                StringBuilder id=new StringBuilder();for(byte b:digest)id.append(String.format(Locale.ROOT,"%02x",b&255));
                JSONObject row=new JSONObject().put("id","btverified:"+id).put("title",r.source.title)
                    .put("originalTitle",r.source.original).put("year",r.source.year)
                    .put("durationSeconds",r.seconds).put("pending",true).put("sources",new JSONArray());
                Film f=new Film(row);added.add(f);
                lookup.computeIfAbsent(key(f.title,f.year),ignored->new ArrayList<>()).add(f);
                if(!f.alt.isEmpty())lookup.computeIfAbsent(key(f.alt,f.year),ignored->new ArrayList<>()).add(f);
            }catch(JSONException|NoSuchAlgorithmException ignored){}
        }
        return added;
    }
    Map<Quality,List<Film>> shelves(Map<Quality,List<Film>> base,List<Film> catalog){
        Map<Quality,List<Film>> result=new EnumMap<>(Quality.class);
        for(Quality q:Quality.FILTERS){
            List<Film> films=new ArrayList<>(base.get(q));Set<String> seen=new HashSet<>();
            for(Film f:films)seen.add(f.key());
            for(Film f:catalog)if(!forFilm(f,q).isEmpty() && seen.add(f.key()))films.add(f);
            result.put(q,Collections.unmodifiableList(films));
        }
        return result;
    }
}
