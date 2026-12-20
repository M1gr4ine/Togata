package app.togata;

import android.content.SharedPreferences;
import org.json.*;
import java.util.*;

final class Library {
    final SharedPreferences prefs;
    final List<Film> catalog;
    private final Map<String,Film> byIdentity=new HashMap<>(),byKey=new HashMap<>();
    final LinkedHashMap<String,Film> favorites=new LinkedHashMap<>(), recent=new LinkedHashMap<>();
    Library(SharedPreferences p,List<Film> catalog){
        prefs=p;this.catalog=catalog;reindex();read("saved",favorites);read("recent",recent);
    }
    private Film entry(Film f){
        Film local=Routes.local(catalog,f);
        return local!=null&&!f.community()?local:f.bookmark();
    }
    private void read(String key,Map<String,Film> target){
        try{
            JSONArray arr=new JSONArray(prefs.getString(key,"[]"));
            boolean migrate=false;
            for(int i=0;i<arr.length();i++){
                Film f=new Film(arr.getJSONObject(i));
                if(!f.sources.isEmpty()||f.data.has("subtitles"))migrate=true;
                if(!f.titleKey.isEmpty()&&!f.id.isEmpty())target.put(f.key(),entry(f));
            }
            // Migrate previous versions that persisted entire provider responses.
            if(migrate)store(key,target);
        }catch(JSONException ignored){}
    }
    private void store(String key,Map<String,Film> map){
        JSONArray arr=new JSONArray();
        for(Film f:map.values())arr.put(f.bookmark().data);
        prefs.edit().putString(key,arr.toString()).apply();
    }
    List<Film> list(boolean saved){
        List<Film> result=new ArrayList<>((saved?favorites:recent).values());Collections.reverse(result);return result;
    }
    boolean saved(Film f){return favorites.containsKey(f.key());}
    void toggle(Film f){
        if(favorites.remove(f.key())==null)favorites.put(f.key(),entry(f));
        store("saved",favorites);
    }
    Quality quality(){return Quality.read(prefs.getInt("quality",prefs.getInt("limit",1080)));}
    boolean fixedQuality(){return quality()!=Quality.AUTO&&prefs.contains("quality");}
    void reindex(){
        byIdentity.clear();byKey.clear();
        for(Film f:catalog){
            byIdentity.putIfAbsent(f.id+"\n"+f.key(),f);
            byKey.putIfAbsent(f.key(),f);
        }
    }
    Film present(Film film){
        if(film.station()){
            Film local=byIdentity.get(film.id+"\n"+film.key());
            return local!=null?local:film.bookmark();
        }
        if(!film.sources.isEmpty())return film;
        Film local=byIdentity.get(film.id+"\n"+film.key());
        if(local!=null)return local;
        local=byKey.get(film.key());
        // A title/year match alone cannot establish which cut is on the card.
        return local!=null&&Source.sameCut(local.seconds,film.seconds)?local:film;
    }
    boolean visible(Film film){return !fixedQuality()||Quality.visible(present(film),quality(),true,System.currentTimeMillis());}
    boolean browse(Film film){return film.longEnough()&&visible(film);}
    void quality(Quality q){prefs.edit().putInt("quality",q.grade).remove("limit").apply();}
    long position(Film f){return prefs.getLong("ms/"+f.key(),0);}
    int edition(Film f){return prefs.getInt("cut/"+f.key(),0);}
    void save(Film f,long ms,int seconds){
        prefs.edit().putLong("ms/"+f.key(),ms).putInt("cut/"+f.key(),seconds).apply();
    }
    void watched(Film f){
        recent.remove(f.key());recent.put(f.key(),entry(f));
        if(recent.size()>100){
            String first=recent.keySet().iterator().next();recent.remove(first);
            prefs.edit().remove("ms/"+first).remove("cut/"+first).apply();
        }
        store("recent",recent);
    }
    void clearHistory(){
        SharedPreferences.Editor edit=prefs.edit();
        for(String k:recent.keySet())edit.remove("ms/"+k).remove("cut/"+k);
        recent.clear();edit.remove("recent").apply();
    }
}
