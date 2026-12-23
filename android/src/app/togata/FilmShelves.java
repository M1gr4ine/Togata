package app.togata;

import java.util.*;

final class FilmShelves {
    final List<Film> captions=new ArrayList<>(),sound=new ArrayList<>();

    FilmShelves(Collection<Film> catalog){
        Set<String> captionKeys=new HashSet<>(),soundKeys=new HashSet<>();
        for(Film f:catalog){
            if(f.titleKey.isEmpty()||f.year<=0)continue;
            if(!f.subtitles.isEmpty()&&captionKeys.add(f.key()))captions.add(f);
            if((f.id.startsWith("commons:")||f.modern||f.station())&&f.hasSound()&&soundKeys.add(f.key()))
                sound.add(f);
        }
    }
}
