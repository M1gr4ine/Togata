namespace Togata.Core;

public static class Showtime
{
    public static int Left(Film film,Profile profile) => Left(film,profile.Find(film));
    private static int Left(Film film,Progress? progress)
    {
        double duration=progress is { Duration:>0 } ? progress.Duration : film.DurationSeconds;
        return duration<=0 ? 0 : (int)Math.Clamp(Math.Ceiling(duration-(progress?.Resume??0)),1,86400);
    }

    public static Film? Pick(IEnumerable<Film> options,Profile profile,int minutes,ISet<string> recent,Random rng)
    {
        var byId=new Dictionary<string,Progress>();
        var byTitle=new Dictionary<string,Progress>();
        foreach(var progress in profile.History)
        {
            byId.TryAdd(progress.Movie.Id,progress);
            byTitle.TryAdd(progress.Movie.Identity,progress);
        }
        // Reservoir sampling keeps each eligible film equally likely without building a second catalogue.
        Film? pick=null;
        int best=-1,seen=0;
        var skip=new HashSet<string>(recent);
        foreach(var film in options)
        {
            var key=film.Identity;
            if (!skip.Add(key)) continue;
            if (!byId.TryGetValue(film.Id,out var progress)) byTitle.TryGetValue(key,out progress);
            int seconds=Left(film,progress);
            if (minutes>0 && (seconds==0 || seconds>minutes*60L)) continue;
            int score=(progress?.Finished==true?0:2) + (minutes>0 && seconds>=minutes*30L ? 1 : 0);
            if (score<best) continue;
            if (score>best) { seen=0;best=score; }
            if (rng.Next(++seen)==0) pick=film;
        }
        return pick;
    }
}
