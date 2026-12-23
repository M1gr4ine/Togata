namespace Togata.Core;

public static class QualityPolicy
{
    public static IReadOnlyList<QualityMode> Choices { get; } =
        [QualityMode.Uhd, QualityMode.Qhd, QualityMode.Hd, QualityMode.Economy, QualityMode.Highest];

    public static int Target(this QualityMode mode) => mode switch
    {
        QualityMode.Uhd => 2160, QualityMode.Qhd => 1440,
        QualityMode.Hd => 1080, QualityMode.Economy => 720, _ => 0
    };

    public static string Name(int tier) => tier switch
    {
        4320 => "8K", 2160 => "4K", 1440 => "2K", >0 => tier+"p", _ => ""
    };

    public static string Title(this QualityMode mode) => mode==QualityMode.Highest ? "自动" : Name(mode.Target());
    public static string Hint(this QualityMode mode) => mode switch
    {
        QualityMode.Highest => "优先最高可用画质",
        QualityMode.Qhd => "2K · 1440p",
        QualityMode.Uhd => "4K · 2160p 或 3840 宽银幕",
        _ => mode.Title()
    };

    public static bool Matches(this QualityMode mode, MovieSource source) =>
        mode==QualityMode.Highest || source.KnownSize && source.Rank==mode.Target();

    public static bool CanTry(this QualityMode mode, MovieSource source) =>
        mode.Matches(source) || source.IsHls && source.TargetHeight!=mode.Target() && source.AvailableTiers.Contains(mode.Target());

    // A declaration in a manifest may help us find a variant, never advertise it.
    private static IEnumerable<int> Observed(MovieSource s)
    {
        if (!s.KnownSize) yield break;
        if (s.Rank>0) yield return s.Rank;
        if (s.Verified && s.IsHls)
            foreach (var tier in s.MasterRevision.Length>0?s.MeasuredTiers.Concat(s.RelatedTiers):s.MeasuredTiers) if (tier>0) yield return tier;
    }

    public static string Available(IEnumerable<MovieSource> sources) =>
        string.Join(" / ",sources.SelectMany(Observed).Distinct().OrderDescending().Select(Name));

    private static bool Eligible(Film film, MovieSource s) =>
        (!film.Indexed || s.BtEdition!=null) && s.Url.Length>0 && s.KnownSize && (film.Origin!=Origin.Community || s.Verified) &&
        Catalog.SameCut(film.DurationSeconds,s.DurationSeconds);

    // Callers pass only routes enabled for the current profile. Do not trim the
    // film to the selected grade: the rest of its badges and tracks stay useful.
    public static int[] VerifiedGrades(Film film, IEnumerable<MovieSource> active) =>
        active.Where(s=>Eligible(film,s)).SelectMany(Observed).Distinct().OrderDescending().ToArray();

    private static bool Sampled(MovieSource source,QualityMode mode) =>
        source.Verified && (source.MeasuredTiers.Contains(mode.Target()) || source.MasterRevision.Length>0 && source.RelatedTiers.Contains(mode.Target())) && source.IsHls;

    public static bool HasGrade(Film film, QualityMode? filter, IEnumerable<MovieSource> active) =>
        filter is null or QualityMode.Highest ||
        active.Any(s=>Eligible(film,s) && (filter.Value.Matches(s) || Sampled(s,filter.Value)));

    // An HLS master can have several sampled variants. Prefer an exact route,
    // otherwise reopen that master at the requested tier and check it again.
    public static MovieSource? CheckedRoute(Film film,QualityMode grade,IEnumerable<MovieSource> active)
    {
        MovieSource? master=null;
        foreach(var s in active)
        {
            if (!Eligible(film,s)) continue;
            if (grade.Matches(s)) return s;
            if (master==null && Sampled(s,grade)) master=s;
        }
        return master;
    }

    // A click in a resolution shelf is an explicit, one-film choice. Keep the
    // original Film intact for history, subtitles and subsequent switches.
    public static QualityMode? ShelfGrade(string name) => name switch
    {
        "4K"=>QualityMode.Uhd, "2K"=>QualityMode.Qhd,
        "1080p"=>QualityMode.Hd, "720p"=>QualityMode.Economy, _=>null
    };

    public static MovieSource? ShelfRoute(Film film,QualityMode grade,IEnumerable<MovieSource> candidates) =>
        film.Origin==Origin.Personal ? null : CheckedRoute(film,grade,candidates);

    // An alternative is a labelled action in the details panel. Returning it
    // here never authorizes the automatic player to downgrade a locked choice.
    public static MovieSource? ManualAlternative(Profile profile,Film film,IReadOnlyList<MovieSource> ranked)
    {
        if (!profile.QualityLocked || film.Indexed || film.Origin==Origin.Personal) return null;
        var edition=ranked.Where(s=>s.KnownSize && Catalog.SameCut(film.DurationSeconds,s.DurationSeconds));
        return edition.Any(s=>profile.Quality.Matches(s) || Sampled(s,profile.Quality)) ? null : edition.FirstOrDefault();
    }

    public static bool SameRendition(int previous, int candidate) => previous<=0 ||
        (candidate>0 && Math.Abs((long)candidate-previous)<=Math.Clamp(previous/1000,3,12));

    // Rewind only when opening a saved position. Explicit timestamps (frames,
    // seeks and in-session switches) already describe the exact requested time.
    public static double OpenPosition(Progress? history,int filmSeconds,int routeSeconds,
        bool fromStart=false,double? startAt=null,double? markDuration=null)
    {
        if(fromStart)return 0;
        double previous=(startAt.HasValue?markDuration:history?.Duration)??0;
        double position=ResumeAt(startAt??history?.Resume??0,previous>0?previous:filmSeconds,routeSeconds);
        return startAt.HasValue?position:Math.Max(0,position-5);
    }

    public static double ResumeAt(double position,double seenDuration,int nextDuration)
    {
        if(!double.IsFinite(position) || position<=0) return 0;
        if(nextDuration<=0)return position;
        return position<nextDuration && (seenDuration<=0 || SameRendition((int)Math.Min(int.MaxValue,Math.Round(seenDuration)),nextDuration))
            ? position : 0;
    }

    public static Film MergeDuringPlayback(Film current,Film incoming)
    {
        // Discovery may still be probing for a previous quality selection.
        // Keep this session's checked version of every existing HLS master.
        if (incoming.Indexed || current.Identity!=incoming.Identity) return current;
        var known=current.Sources.Select(s=>s.Url).ToHashSet(StringComparer.Ordinal);
        var add=incoming.Sources.Where(s=>known.Add(s.Url)).ToArray();
        return add.Length==0 ? current : current with {Sources=[..current.Sources,..add]};
    }

    // Only compare bitrate between equivalent encodings. Avoid a non-transitive
    // comparer across mixed codecs, unknown bitrates and local files.
    internal static MovieSource[] Rank(IEnumerable<MovieSource> sources, QualityMode mode, Func<string,int>? warm)
    {
        var result=sources.OrderByDescending(s=>mode.Matches(s))
            .ThenByDescending(s=>s.Local).ThenByDescending(s=>s.KnownSize)
            .ThenByDescending(s=>s.Rank).ThenBy(s=>s.FrequentResets).ThenByDescending(s=>(long)s.Width*s.Height)
            .ThenByDescending(s=>s.Verified).ThenByDescending(s=>warm?.Invoke(s.Url)??0)
            .ThenBy(s=>s.StartupMs>0 ? s.StartupMs : int.MaxValue).ToArray();
        if (result.Length<2) return result;
        var groups=result.Select((s,i)=>(s,i)).Where(x=>!x.s.Local && x.s.Codec.Length!=0 && x.s.Megabits>0)
            .GroupBy(x=>(x.s.Width,x.s.Height,x.s.Codec,x.s.BitDepth,x.s.Verified,x.s.KnownSize,x.s.FrequentResets,warm:Math.Min(0,warm?.Invoke(x.s.Url)??0)));
        foreach (var group in groups)
        {
            var sorted=group.OrderByDescending(x=>x.s.Megabits).GetEnumerator();
            using (sorted)
                foreach (var slot in group) if (sorted.MoveNext()) result[slot.i]=sorted.Current.s;
        }
        return result;
    }
}
