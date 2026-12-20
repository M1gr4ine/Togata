package app.togata;

import java.util.*;
import java.util.function.Predicate;
import org.json.*;

/** Storage values are independent of the picker order. A fixed grade is an exact match, never a ceiling. */
enum Quality {
    AUTO(0,"自动"), UHD(2160,"4K"), QHD(1440,"2K"), HD(1080,"1080p"), STANDARD(720,"720p");
    final int grade;
    final String label;
    Quality(int grade,String label){this.grade=grade;this.label=label;}
    static final List<Quality> FILTERS=Collections.unmodifiableList(Arrays.asList(UHD,QHD,HD,STANDARD));

    // A directory label is not evidence of a stream's dimensions.
    static List<Integer> available(Film film,long now){
        Set<Integer> grades=new TreeSet<>(Collections.reverseOrder());
        for(Source source:film.sources){
            if(source.score()<=0 || source.community()&&!source.verified(now))continue;
            if(!source.offline()&&!source.url.startsWith("https://"))continue;
            if(film.seconds>0&&!Source.aligned(film.seconds,source.duration(film.seconds)))continue;
            grades.add(source.score());
        }
        return new ArrayList<>(grades);
    }
    static boolean visible(Film film,Quality selected,boolean fixed,long now){
        return !fixed || available(film,now).contains(selected.grade);
    }
    static String gradeLabel(int grade){
        return grade==4320?"8K":grade==2160?"4K":grade==1440?"2K":grade+"p";
    }

    // Only catalogue entries with actual dimensions and a matching cut qualify.
    // Keep each film in every grade it supplies, once per edition in that grade.
    boolean listed(Film film,Source s){
        return this!=AUTO&&matches(s)&&(!s.community()||s.verified(System.currentTimeMillis()))&&(s.offline()||s.url.startsWith("https://"))
            &&(film.seconds<=0||Source.aligned(film.seconds,s.duration(film.seconds)));
    }
    static Map<Quality,List<Film>> shelves(List<Film> movies){
        Map<Quality,List<Film>> result=new EnumMap<>(Quality.class);
        for(Quality grade:FILTERS){
            Set<String> seen=new HashSet<>();
            List<Film> films=new ArrayList<>();
            for(Film f:movies){
                if(f.online()||!f.longEnough())continue;
                for(Source s:f.sources)if(!s.community()&&grade.listed(f,s)){
                    if(seen.add(f.id.isEmpty()?f.key():f.id))films.add(f);
                    break;
                }
            }
            result.put(grade,Collections.unmodifiableList(films));
        }
        return result;
    }
    String details(Film film){
        Map<String,Set<String>> sizes=new LinkedHashMap<>();
        for(Source s:film.sources)if(listed(film,s)){
            String audio=s.data.optString("audioCodec").trim();
            sizes.computeIfAbsent(s.size(),k->new LinkedHashSet<>())
                .add(audio.isEmpty()?"未标音轨":audio.toUpperCase(Locale.ROOT));
        }
        List<String> tracks=new ArrayList<>();
        for(Map.Entry<String,Set<String>> row:sizes.entrySet())
            tracks.add(Film.join(row.getKey(),String.join(" / ",row.getValue())));
        boolean zh=false,en=false;
        for(Source text:film.subtitles){
            String lang=text.data.optString("language");
            if(Captions.rank(text.label+" "+lang)<2)zh=true;
            if(SubtitlePolicy.language(lang,text.label).equals("en"))en=true;
        }
        String cc=zh&&en?"中英字幕":zh?"中文字幕":en?"英文字幕":film.subtitles.isEmpty()?"":"随片字幕";
        return Film.join(String.join("\n",tracks),film.edition(grade),cc);
    }
    static Quality read(int value){
        for(Quality q:values())if(q.grade==value)return q;
        return AUTO;
    }
    static int grade(int width,int height){
        if(width<=0||height<=0||width>16384||height>16384)return 0;
        if(width>=7680||height>=4320)return 4320;
        if(width>=3840||height>=2160)return 2160;
        if(height>=1440)return 1440;
        if(width>=1920||height>=1072)return 1080;
        if(width>=1280||height>=720)return 720;
        return height;
    }
    static String label(int width,int height){
        int value=grade(width,height);
        if(value==0)return width==0&&height>0&&height<720?height+"p":"";
        if(value>=4320)return "8K";
        if(value>=2160)return "4K";
        if(value>=1440)return "2K";
        return value<720?width+"×"+height:value+"p";
    }
    boolean matches(Source source){return this==AUTO||source.score()==grade;}
    static final int COMPARE_MS=1100;
    // One comparison window per film. Returning -1 leaves existing timers untouched.
    int startDelay(Source incoming,boolean first,boolean fixed,boolean multiple,boolean comparing){
        if(matches(incoming)&&multiple&&incoming.frequentResets())return comparing?-1:COMPARE_MS;
        if(this!=AUTO&&matches(incoming))return 0;
        return first&&!fixed?(this==AUTO?700:1300):-1;
    }
    int preference(Source s){
        if(s.offline()&&this==AUTO)return -3;
        return matches(s)?(s.offline()?-2:-1):0;
    }
    static long rate(Source s,int duration){
        int seconds=s.duration(duration);
        long bits=s.data.optLong("bitrate");
        if(bits<=0&&seconds>0&&s.bytes>0&&s.bytes<=Long.MAX_VALUE/8)bits=s.bytes*8/seconds;
        return Math.max(0,bits);
    }
    // Only compare bitrates at equal pixel count and codec. Keep different codec
    // groups in first-response order without a non-transitive pairwise comparator.
    void sort(List<Source> tracks,int seconds){
        tracks.sort(Comparator.comparingInt(this::preference).thenComparingInt(s->-s.score())
            .thenComparingInt(s->s.frequentResets()?1:0)
            .thenComparingLong(s->-(long)s.w*s.h).thenComparingInt(s->-s.h).thenComparingInt(s->s.latency));
        Map<String,List<Integer>> peers=new LinkedHashMap<>();
        for(int i=0;i<tracks.size();i++){
            Source s=tracks.get(i);
            if(!s.codec.isEmpty()&&rate(s,seconds)>0&&!s.offline())
                peers.computeIfAbsent(s.size()+":"+s.codec+":"+s.frequentResets(),key->new ArrayList<>()).add(i);
        }
        for(List<Integer> slots:peers.values()){
            List<Source> versions=new ArrayList<>();
            for(int i:slots)versions.add(tracks.get(i));
            versions.sort(Comparator.comparingLong((Source s)->-rate(s,seconds)));
            for(int i=0;i<slots.size();i++)tracks.set(slots.get(i),versions.get(i));
        }
    }
    Source best(List<Source> sorted,boolean strict,Predicate<Source> eligible){
        for(Source s:sorted)if((!strict||matches(s))&&eligible.test(s))return s;
        return null;
    }
    boolean upgrade(Source current,Source next){
        if(current.offline()||next==null||next.score()==0)return false;
        if(this!=AUTO&&matches(current)!=matches(next))return matches(next);
        return next.score()>=720&&next.score()>current.score();
    }
}

/** A measurement is a hint for browsing only. No route or CC from a provider is stored here. */
final class Measurements {
    private static final class Entry {
        final Film film;
        final int seconds;
        final Map<Quality,String> sizes=new EnumMap<>(Quality.class);
        Entry(Film film,int seconds){this.film=film;this.seconds=seconds;}
        boolean compatible(Film f){return f.pending()&&(f.seconds<=0||Source.sameCut(seconds,f.seconds));}
    }
    private final Map<String,Entry> entries=new LinkedHashMap<>();
    void clear(){entries.clear();}
    void load(JSONArray records,Set<String> builtins,Map<String,Film> cards){
        for(int i=0;i<records.length();i++){
            JSONObject r=records.optJSONObject(i);
            if(r==null||!builtins.contains(r.optString("site")))continue;
            String title=r.optString("title");
            Film card=cards.get(Film.norm(title)+":"+r.optInt("year"));
            int seconds=r.optInt("seconds");
            if(card==null||!card.pending()||!card.title.equals(title)||!card.id.startsWith("feature:")||
                !Source.sameCut(card.seconds,seconds))continue;
            put(card,r.optInt("width"),r.optInt("height"),seconds);
        }
    }
    boolean record(Film verified,long now){
        if(!verified.online()||verified.pending()||!MovieQuery.validYear(verified.year)||!MovieQuery.safe(verified.title))return false;
        boolean changed=false;
        for(Source s:verified.sources)if(s.verified(now)&&s.url.startsWith("https://")&&Source.aligned(verified.seconds,s.duration(0)))
            changed|=put(verified,s.w,s.h,s.duration(0));
        return changed;
    }
    private boolean put(Film f,int w,int h,int seconds){
        Quality grade=Quality.read(Quality.grade(w,h));
        if(grade==Quality.AUTO||!f.longEnough()||seconds<900||seconds>86400)return false;
        Entry entry=entries.get(f.key());
        if(entry==null){
            if(entries.size()>=4096)return false;
            entry=new Entry(f.pending()?f:f.bookmark(),seconds);
            entries.put(f.key(),entry);
        }else if(!Source.sameCut(entry.seconds,seconds))return false;
        return entry.sizes.putIfAbsent(grade,w+"×"+h)==null;
    }
    String size(Film f,Quality grade){
        Entry e=entries.get(f.key());
        return e!=null&&e.compatible(f)?e.sizes.get(grade):null;
    }
    List<Integer> available(Film f,long now){
        List<Integer> values=Quality.available(f,now);
        for(Quality q:Quality.FILTERS)if(size(f,q)!=null&&!values.contains(q.grade))values.add(q.grade);
        values.sort(Collections.reverseOrder());return values;
    }
    Map<Quality,List<Film>> shelves(List<Film> catalog){
        Map<Quality,List<Film>> result=Quality.shelves(catalog);
        for(Quality grade:Quality.FILTERS){
            Set<String> seen=new HashSet<>();
            List<Film> list=new ArrayList<>(result.get(grade));
            for(Film f:list)seen.add(f.key());
            for(Entry e:entries.values())if(e.sizes.containsKey(grade)&&seen.add(e.film.key()))list.add(e.film);
            result.put(grade,Collections.unmodifiableList(list));
        }
        return result;
    }
}
