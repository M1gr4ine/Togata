namespace Togata.Core;

public static class BtRouteMatch
{
    // Only proposes a directory title. The resolved versions remain unverified
    // until explicitly selected and checked during playback.
    public static BtTitle? DirectoryTitle(Film film,IEnumerable<BtTitle> titles)
    {
        if(film.Origin==Origin.Personal || film.Year is <1880 or >2200 ||
           film.DurationSeconds is >0 and <3600)return null;
        var names=new[]{film.Title,film.OriginalTitle}.Select(Display.Key)
            .Where(n=>n.Length>0).ToHashSet(StringComparer.Ordinal);
        string original=Display.Key(film.OriginalTitle);
        if(names.Count==0)return null;
        var matches=titles.Where(t=>
        {
            if(t.Year!=film.Year || t.Listings.Length==0 || t.Listings.Any(l=>l.Year!=t.Year))return false;
            var aliases=new[]{t.Title,t.OriginalTitle}
                .Concat(t.Listings.SelectMany(l=>new[]{l.Title,l.OriginalTitle}))
                .Select(Display.Key).Where(n=>n.Length>0);
            if(!aliases.Any(names.Contains))return false;
            var durations=t.Listings.Select(l=>l.DurationSeconds).Where(s=>s>0).ToArray();
            if(durations.Any(s=>s<3600))return false;
            if(film.DurationSeconds>0 && durations.Length>0)
                return durations.All(s=>Math.Abs((long)film.DurationSeconds-s)<=90);
            // Without runtimes, require agreement on the original name to
            // avoid attaching a translation-only match to an unknown cut.
            return original.Length>0 && t.Listings.Select(l=>Display.Key(l.OriginalTitle))
                .Append(Display.Key(t.OriginalTitle)).Any(n=>n.Length>0 && n==original);
        }).Take(2).ToArray();
        return matches.Length==1?matches[0]:null;
    }

    public static Film? LibraryCard(BtTitle title,IEnumerable<Film> library)
    {
        if(title.Year is <1880 or >2200 || title.Listings.Length==0 ||
           title.Listings.Any(l=>l.Year!=title.Year))return null;
        var durations=title.Listings.Select(l=>l.DurationSeconds).Where(s=>s>0).ToArray();
        if(durations.Length==0 || durations.Any(s=>s<3600))return null;
        var names=new[]{title.Title,title.OriginalTitle}
            .Concat(title.Listings.SelectMany(l=>new[]{l.Title,l.OriginalTitle}))
            .Where(n=>!string.IsNullOrWhiteSpace(n)).Select(Display.Key)
            .Where(n=>n.Length>0).ToHashSet(StringComparer.Ordinal);
        if(names.Count==0)return null;
        var matches=library.Where(f=>f.Origin!=Origin.Personal && f.Year==title.Year && f.DurationSeconds>=3600 &&
                durations.All(s=>Math.Abs((long)f.DurationSeconds-s)<=90))
            .Where(f=>names.Contains(Display.Key(f.Title)) || names.Contains(Display.Key(f.OriginalTitle)))
            .ToArray();
        if(matches.Length==0 || matches.Select(f=>f.Identity).Distinct(StringComparer.Ordinal).Skip(1).Any() ||
           matches.Max(f=>f.DurationSeconds)-matches.Min(f=>f.DurationSeconds)>60)return null;
        return matches.OrderByDescending(f=>f.Sources.Any(s=>s.TorrentInput==null && s.BtEdition==null && Links.Web(s.Url,out _)))
            .ThenBy(f=>f.Indexed).First();
    }

    public static IReadOnlyList<(BtOption Option,BtListing? Listing)> Alternatives(MovieSource current,
        IEnumerable<(BtOption Option,BtListing? Listing)> rows)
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
            .DistinctBy(x=>x.hash,StringComparer.Ordinal)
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
