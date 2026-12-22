namespace Togata.Core;

// View-only, scoped to one active station selection. Do not put expiring
// online addresses back into an indexed watchlist or history entry.
public sealed class GradeIndex
{
    private readonly Dictionary<string,Film> _catalog=[];
    private readonly Dictionary<string,(long Until,Film Film)> _recent=[];
    private readonly Dictionary<string,long> _invalid=[];
    // Keep independent expiration times for different targets of the same master.
    private readonly Dictionary<(string Identity,string Provider,string Url,int Target),MovieSource> _samples=[];
    private readonly Func<long> _clock;

    public long Revision { get; private set; }

    // A retained page is valid only until the next route or sample expires.
    public long NextExpiry()
    {
        var now=_clock();
        long deadline=long.MaxValue;
        void Include(long until){if(until>now && until<deadline)deadline=until;}
        foreach(var entry in _recent.Values)
        {
            Include(entry.Until);
            foreach(var source in entry.Film.Sources)Include(source.CheckedUntil);
        }
        foreach(var sample in _samples.Values)Include(sample.CheckedUntil);
        foreach(var until in _invalid.Values)Include(until);
        return deadline;
    }

    public GradeIndex(Func<long>? clock=null) => _clock=clock ?? (()=>Environment.TickCount64);

    public void Reset(IEnumerable<Film> catalog)
    {
        _catalog.Clear();
        foreach (var film in catalog)
            if (!film.Indexed && film.Year>=1880) _catalog.TryAdd(film.Identity,film);
        Clear();
    }

    public void Clear()
    {
        Revision++;
        _recent.Clear();
        _invalid.Clear();
        _samples.Clear();
    }

    public void Forget(string url)
    {
        Revision++;
        if (_invalid.Count>=256) _invalid.Remove(_invalid.MinBy(x=>x.Value).Key);
        _invalid[url]=_clock()+55_000;
        foreach(var key in _samples.Keys.Where(k=>k.Url==url).ToArray()) _samples.Remove(key);
        foreach(var key in _recent.Where(p=>p.Value.Film.Sources.Any(s=>s.Url==url)).Select(p=>p.Key).ToArray())
        {
            var entry=_recent[key];
            var left=entry.Film.Sources.Where(s=>s.Url!=url).ToArray();
            if(left.Length==0) _recent.Remove(key);
            else _recent[key]=(entry.Until,entry.Film with {Sources=left});
        }
    }

    public void Remember(Film movie)
    {
        if (movie.Indexed || movie.Identity.Length==0) return;
        Revision++;
        var now=_clock();
        var routes=movie.Sources.Where(s=>s.KnownSize && s.Url.Length>0 &&
            (s.Verified || movie.Origin==Origin.Personal) && Catalog.SameCut(movie.DurationSeconds,s.DurationSeconds) &&
            IsCurrent(s,now)).ToArray();
        if (routes.Length==0) { _recent.Remove(movie.Identity); return; }
        foreach(var route in routes)
        {
            if (!route.IsHls || !route.Verified || route.CheckedUntil<=now) continue;
            var key=(movie.Identity,route.Provider,route.Url,route.TargetHeight);
            if (_samples.TryGetValue(key,out var old) && old.CheckedUntil>=route.CheckedUntil &&
                old.MasterRevision==route.MasterRevision && old.Width==route.Width && old.Height==route.Height) continue;
            if (_samples.Count>=256 && !_samples.ContainsKey(key))
                _samples.Remove(_samples.MinBy(x=>x.Value.CheckedUntil).Key);
            // A refresh of the master, or a changed size at the same target,
            // invalidates every dependent tier. Never feed derived grades back in.
            if (_samples.Any(pair=>pair.Key.Url==route.Url && pair.Value.CheckedUntil>route.CheckedUntil &&
                pair.Value.MasterRevision!=route.MasterRevision)) continue;
            bool changed=old!=null && (old.Width!=route.Width || old.Height!=route.Height);
            foreach(var previous in _samples.Where(pair=>pair.Key.Url==route.Url &&
                (changed || pair.Value.MasterRevision!=route.MasterRevision)).Select(p=>p.Key).ToArray())
                _samples.Remove(previous);
            if(route.MasterRevision.Length>0) _samples[key]=route with {RelatedTiers=[]};
        }
        if (_recent.Count>=256 && !_recent.ContainsKey(movie.Identity))
            _recent.Remove(_recent.MinBy(p=>p.Value.Until).Key);
        var until=routes.Select(s=>s.CheckedUntil==0 ? now+55_000 : s.CheckedUntil).Max();
        _recent[movie.Identity]=(until,movie with {Sources=routes});
    }

    public IEnumerable<Film> Recent()
    {
        var now=_clock();
        return _recent.Values.Where(x=>x.Until>now).OrderByDescending(x=>x.Until).Select(x=>Current(x.Film));
    }

    private bool IsCurrent(MovieSource source,long now) => source.CheckedUntil==0 ||
        source.CheckedUntil>now && source.CheckedUntil>_invalid.GetValueOrDefault(source.Url);

    private MovieSource WithSamples(string identity,MovieSource route,long now)
    {
        if (route.MasterRevision.Length==0 || !route.Verified || route.CheckedUntil<=now) return route;
        var extra=new HashSet<int>();
        foreach(var mode in QualityPolicy.Choices)
        {
            if (mode.Target()==route.TargetHeight || !_samples.TryGetValue(
                (identity,route.Provider,route.Url,mode.Target()),out var prior) ||
                prior.CheckedUntil<=now || prior.MasterRevision!=route.MasterRevision ||
                !QualityPolicy.SameRendition(route.DurationSeconds,prior.DurationSeconds) ||
                route.DurationSeconds<=0) continue;
            extra.Add(prior.Rank);
            extra.UnionWith(prior.MeasuredTiers);
        }
        extra.Remove(route.Rank);
        extra.ExceptWith(route.MeasuredTiers);
        return extra.SetEquals(route.RelatedTiers) ? route : route with {RelatedTiers=extra.OrderDescending().ToArray()};
    }

    // Snapshot expiry applies to cached directory cards AND directly returned
    // search results. Retain unaffected tracks and never mutate a playing film.
    public Film Current(Film row)
    {
        var now=_clock();
        if (row.Sources.Length==0) return row;
        List<MovieSource>? changed=null;
        for(int i=0;i<row.Sources.Length;i++)
        {
            var s=row.Sources[i];
            var current=!IsCurrent(s,now)?null:s.MasterRevision.Length==0?s:WithSamples(row.Identity,s,now);
            if(changed==null && ReferenceEquals(s,current)) continue;
            changed??=[..row.Sources.Take(i)];
            if(current!=null) changed.Add(current);
        }
        if(changed==null) return row;
        return changed.Count==0 && row.Origin==Origin.Community ? Profile.ForLibrary(row) : row with {Sources=changed.ToArray()};
    }

    private static bool MatchesRow(Film row, Film checkedFilm) =>
        (row.Id.Length>0 && row.Id==checkedFilm.Id || row.DurationSeconds>0 && checkedFilm.DurationSeconds>0) &&
        Catalog.SameCut(row.DurationSeconds,checkedFilm.DurationSeconds);

    public Film Resolve(Film row)
    {
        // Unrelated remakes, other cuts and different personal URLs must never
        // donate their grades. Fresh search results already carry their routes.
        row=Current(row);
        if (!row.Indexed && row.Origin!=Origin.Personal) return row;
        Film? match=null;
        if (_recent.TryGetValue(row.Identity,out var hit) && hit.Until>_clock() &&
            MatchesRow(row,hit.Film)) match=Current(hit.Film);
        if (row.Origin==Origin.Personal)
        {
            if (match is not { Origin:Origin.Personal } || match.Id!=row.Id) return row;
            return row with {Sources=row.Sources.Select(s=>match.Sources.FirstOrDefault(r=>r.Url==s.Url)??s).ToArray()};
        }
        if (match?.Origin==Origin.Personal) match=null;
        if (_catalog.TryGetValue(row.Identity,out var known) && MatchesRow(row,known))
            match=match==null ? known : Catalog.Merge([known,match]).First();
        if (match==null) return row;
        return match with {
            Poster=row.Poster.Length>0?row.Poster:match.Poster,
            Backdrop=row.Backdrop.Length>0?row.Backdrop:match.Backdrop,
            DurationSeconds=row.DurationSeconds>0?row.DurationSeconds:match.DurationSeconds
        };
    }
}
