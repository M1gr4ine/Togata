package app.togata;

import java.util.*;
import org.json.*;

/** Only the bundled catalogue is authoritative for built-in URLs. */
final class Routes {
    final Film playable, lookup;
    private Routes(Film playable,Film lookup){this.playable=playable;this.lookup=lookup;}
    static Film local(List<Film> catalog,Film request){
        // A shelf can point to one of two differently mastered editions of the same title.
        for(Film f:catalog)if(f==request||f.id.equals(request.id)&&f.key().equals(request.key()))return f;
        for(Film f:catalog)if(f.key().equals(request.key()))return f;
        return null;
    }
    static Routes choose(List<Film> catalog,Film request,boolean enabled,long now){
        Film base=local(catalog,request);
        if(!enabled||!request.community()||!MovieQuery.validYear(request.year)||!MovieQuery.safe(request.title))
            return new Routes(base,null);
        // Direct directory candidates have not yet been probed. Never replay persisted links.
        if(request.pending()){
            if(base!=null)return new Routes(base,base.preview());
            return new Routes(null,request);
        }
        JSONArray usable=new JSONArray();
        boolean expired=false;
        for(Source s:request.sources){
            if(!s.community())continue;
            if(!s.verified(now)){expired=true;continue;}
            if(base!=null&&!Source.sameCut(base.seconds,s.duration(0)))continue;
            usable.put(s.data);
        }
        if(usable.length()>0){
            try{
                Film checked=new Film(new JSONObject(request.data.toString()).put("sources",usable));
                base=base==null?checked:base.merge(checked);
            }catch(JSONException ex){throw new IllegalArgumentException(ex);}
        }
        return new Routes(base,expired||base==null?(base==null?request:base).preview():null);
    }
}

/** Separate the user's intent from an asynchronously preparing or suspended player. */
final class PlayIntent {
    private boolean requested;
    void start(boolean visible){requested=visible;}
    void pause(){requested=false;}
    boolean wantsPlayback(boolean active,boolean paused,boolean suspended){
        return requested&&active&&!paused&&!suspended;
    }
}
