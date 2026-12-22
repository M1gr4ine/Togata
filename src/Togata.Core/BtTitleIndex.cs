namespace Togata.Core;

// One snapshot per bundled directory. A title may be listed under several
// translations, and two different releases may share an alias and a year.
public sealed class BtTitleIndex
{
    private readonly Dictionary<int, Lazy<ILookup<string, BtTitle>>> _years;

    public BtTitleIndex(IEnumerable<BtTitle> titles)
    {
        // Opening one film shouldn't normalize every title in the directory.
        _years = titles.GroupBy(t => t.Year).ToDictionary(g => g.Key,
            g => new Lazy<ILookup<string, BtTitle>>(() => ByAlias(g)));
    }

    private static ILookup<string, BtTitle> ByAlias(IEnumerable<BtTitle> titles) =>
        (from title in titles
         from key in title.AliasKeys()
         select (key, title)).ToLookup(row => row.key, row => row.title, StringComparer.Ordinal);

    private IEnumerable<BtTitle> Candidates(int year, string title, string original)
    {
        if (!_years.TryGetValue(year, out var bucket)) return [];
        var candidates = bucket.Value[title];
        if (original.Length == 0 || original == title) return candidates;
        return candidates.Union<BtTitle>(bucket.Value[original], ReferenceEqualityComparer.Instance);
    }

    // Automatic suggestions require all known cuts to agree. Without runtimes
    // the original title must match too, even if the translated names agree.
    public BtTitle? DirectoryTitle(Film film)
    {
        if (film.Origin == Origin.Personal || film.Year is < 1880 or > 2200 ||
            film.DurationSeconds is > 0 and < 3600) return null;

        string original = Display.Key(film.OriginalTitle);
        BtTitle? match = null;
        foreach (var title in Candidates(film.Year, Display.Key(film.Title), original))
        {
            if (!SameEdition(title, film.DurationSeconds, original)) continue;
            if (match != null) return null;
            match = title;
        }
        return match;
    }

    private static bool SameEdition(BtTitle title, int seconds, string original)
    {
        if (title.Listings.Length == 0) return false;
        bool hasDuration = false;
        foreach (var listing in title.Listings)
        {
            if (listing.Year != title.Year) return false;
            if (listing.DurationSeconds <= 0) continue;
            if (listing.DurationSeconds < 3600 ||
                seconds > 0 && Math.Abs((long)seconds - listing.DurationSeconds) > 90) return false;
            hasDuration = true;
        }
        if (seconds > 0 && hasDuration) return true;
        return original.Length > 0 && (Display.Key(title.OriginalTitle) == original ||
            title.Listings.Any(l => Display.Key(l.OriginalTitle) == original));
    }

    // A manual trial may use the broader catalogue runtime tolerance, but
    // the name must occur in an actual listing and the tier is still unverified.
    public BtTitle? UpgradeFor(Film film)
    {
        string name = Display.Key(film.Title), original = Display.Key(film.OriginalTitle);
        bool Matches(string value) => Display.Key(value) is { Length: > 0 } key && (key == name || key == original);

        BtTitle? match = null;
        foreach (var title in Candidates(film.Year, name, original))
        {
            if ((!title.Includes("2160p") && !title.Includes("1440p")) || !Catalog.SameCut(title.Minutes * 60, film.DurationSeconds) ||
                !title.Listings.Any(l => Matches(l.Title) || Matches(l.OriginalTitle))) continue;
            if (match != null) return null;
            match = title;
        }
        return match;
    }
}
