namespace Togata.Core;

public static class BtRouteMatch
{
    // Posters and tags resolve many BT titles against the same library.
    // Keep their candidate sets separate: a tag source need not have artwork.
    internal sealed class LibraryIndex
    {
        private readonly ILookup<(int Year, string Name), Film> _byName;

        public LibraryIndex(IEnumerable<Film> films)
        {
            _byName = (from film in films
                       where film.Origin != Origin.Personal && film.DurationSeconds >= 3600
                       from name in new[] { film.Title, film.OriginalTitle }.Select(Display.Key).Distinct()
                       where name.Length > 0
                       select (film, name)).ToLookup(row => (row.film.Year, row.name), row => row.film);
        }

        public Film? Find(BtTitle title)
        {
            var candidates = title.AliasKeys().SelectMany(key => _byName[(title.Year, key)]).Distinct();
            return ChooseEdition(title, candidates);
        }
    }

    // A one-off playback lookup uses the active stations at the time of the request.
    public static Film? LibraryCard(BtTitle title, IEnumerable<Film> library)
    {
        var names = title.AliasKeys().ToHashSet(StringComparer.Ordinal);
        return ChooseEdition(title, library.Where(f => f.Origin != Origin.Personal &&
            f.Year == title.Year && f.DurationSeconds >= 3600 &&
            (names.Contains(Display.Key(f.Title)) || names.Contains(Display.Key(f.OriginalTitle)))));
    }

    private static Film? ChooseEdition(BtTitle title, IEnumerable<Film> candidates)
    {
        if (title.Year is < 1880 or > 2200 || title.Listings.Any(l => l.Year != title.Year)) return null;
        var durations = title.Listings.Select(l => l.DurationSeconds).Where(s => s > 0).ToArray();
        if (durations.Length == 0 || durations.Any(s => s < 3600)) return null;
        var matches = candidates.Where(f => durations.All(s => Math.Abs((long)f.DurationSeconds - s) <= 90)).ToArray();
        if (matches.Length == 0 || matches.Any(f => f.Identity != matches[0].Identity) ||
            matches.Max(f => f.DurationSeconds) - matches.Min(f => f.DurationSeconds) > 60) return null;
        return matches.OrderByDescending(f => f.Sources.Any(s =>
                s.TorrentInput == null && s.BtEdition == null && Links.Web(s.Url, out _)))
            .ThenBy(f => f.Indexed).First();
    }

    public static IReadOnlyList<(BtOption Option,BtListing? Listing)> Alternatives(MovieSource current,
        IEnumerable<(BtOption Option,BtListing? Listing)> rows,bool separateProviders=false)
    {
        var excluded=new HashSet<string>(StringComparer.Ordinal);
        void Exclude(string? magnet)
        {
            if(magnet!=null && Fingerprint(magnet) is {} fingerprint)excluded.Add(fingerprint);
        }
        Exclude(current.TorrentOption?.Magnet);
        Exclude(current.TorrentInput);
        Exclude(current.Url);
        if(current.BtEdition?.Measurement.Fingerprint is {Length:>0} known)excluded.Add(known);
        int wanted=Grade(current.TorrentOption?.Quality);
        if(wanted==0)wanted=Grade(current.BtEdition?.Measurement.Quality);
        if(wanted==0)wanted=current.Rank;
        int Group(int grade)=>wanted==0?0:grade==wanted?0:grade>0 && grade<wanted?1:grade>wanted?2:3;
        return rows.Select(row=>(row,hash:Fingerprint(row.Option.Magnet),
                grade:Grade(row.Option.Quality.Length>0?row.Option.Quality:row.Listing?.Quality)))
            .Where(x=>x.hash!=null && !excluded.Contains(x.hash))
            .OrderBy(x=>Group(x.grade))
            .ThenByDescending(x=>Group(x.grade)==1?x.grade:0)
            .ThenByDescending(x=>x.row.Option.Seeds??x.row.Listing?.SeedersAtCheck??0)
            .DistinctBy(x=>(x.hash,Provider:separateProviders?x.row.Option.Provider:""))
            .Select(x=>x.row).ToArray();
    }

    private static int Grade(string? quality)=>quality switch
    {"2160p"=>2160,"1440p"=>1440,"1080p"=>1080,"720p"=>720,_=>0};

    // The same v1 info hash can be written as 40 hex or 32 base32 characters.
    // Canonicalize it before applying the existing measurement fingerprint.
    public static string? Fingerprint(string magnet)
    {
        if(BtDirectory.HashMagnet(magnet) is not {} clean)return null;
        string hash=clean[(clean.LastIndexOf(':')+1)..];
        if(hash.Length==32)
        {
            var bytes=new byte[20];
            int bits=0,buffer=0,index=0;
            foreach(char ch in hash)
            {
                int value=ch is >= 'A' and <= 'Z'?ch-'A':ch-'2'+26;
                buffer=(buffer<<5)|value;
                bits+=5;
                if(bits>=8){bits-=8;bytes[index++]=(byte)(buffer>>bits);}
            }
            hash=Convert.ToHexString(bytes);
        }
        return BtMeasurement.FingerprintOf("magnet:?xt=urn:btih:"+hash);
    }
}
