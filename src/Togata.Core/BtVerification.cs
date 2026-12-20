using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Togata.Core;

// A measurement identifies one exact release. No magnet, tracker list or temporary
// loopback address is part of the library, watchlist or saved measurements.
public sealed record BtMeasurement(string Title,string OriginalTitle,int Year,string Imdb,string Provider,
    string Url,string Quality,int Width,int Height,int Seconds,DateTimeOffset CheckedAt,string Fingerprint)
{
    public static string? FingerprintOf(string magnet)
    {
        var clean=BtDirectory.HashMagnet(magnet);
        if(clean==null)return null;
        var hash=clean[(clean.LastIndexOf(':')+1)..];
        if(hash.Length!=40)return null;
        return Convert.ToHexStringLower(SHA256.HashData(Encoding.ASCII.GetBytes(hash)));
    }

    public static BtMeasurement? Observe(BtListing listing,BtOption option,int width,int height,int seconds,DateTimeOffset now)
    {
        if(listing.Provider!=option.Provider || FingerprintOf(option.Magnet) is not {} fingerprint)return null;
        var row=new BtMeasurement(listing.Title,listing.OriginalTitle,listing.Year,listing.Imdb,listing.Provider,
            listing.Url,option.Quality,width,height,seconds,now,fingerprint);
        return row.Valid(listing,now)?row:null;
    }

    public bool Fresh(DateTimeOffset now)=>CheckedAt<=now && CheckedAt>now.AddDays(-30);
    public bool Valid(BtListing listing,DateTimeOffset now)=>
        Fresh(now) && Width is >=320 and <=16384 && Height is >=240 and <=8640 &&
        Seconds is >=3600 and <=36000 && Quality==VideoQuality.Tier(Width,Height)+"p" &&
        BtListing.Bit(Quality)>0 && listing.Has(Quality) && Title==listing.Title && OriginalTitle==listing.OriginalTitle &&
        Year==listing.Year && Imdb==listing.Imdb && Url==listing.Url && Provider==listing.Provider &&
        BtDirectory.Host(Url)==Provider && Catalog.SameCut(Seconds,listing.DurationSeconds) &&
        Fingerprint is {Length:64} && Fingerprint.All(char.IsAsciiHexDigitLower);

    public bool Matches(BtOption option)=>Provider==option.Provider && Quality==option.Quality &&
        Fingerprint==FingerprintOf(option.Magnet);

    public static BtMeasurement[] Read(string file)
    {
        try
        {
            if(!File.Exists(file) || new FileInfo(file).Length>16*1024*1024)return [];
            return (JsonSerializer.Deserialize<BtMeasurement[]>(File.ReadAllBytes(file),Catalog.Json)??[])
                .OfType<BtMeasurement>().Where(r=>!string.IsNullOrWhiteSpace(r.Url)).ToArray();
        }
        catch(Exception e) when(e is JsonException or IOException or UnauthorizedAccessException){return [];}
    }

    public static void Save(string file,IEnumerable<BtMeasurement> rows)
    {
        string temp=file+"."+Guid.NewGuid().ToString("N")+".tmp";
        try
        {
            File.WriteAllBytes(temp,JsonSerializer.SerializeToUtf8Bytes(rows,Catalog.Json));
            File.Move(temp,file,true);
        }
        finally { if(File.Exists(temp))File.Delete(temp); }
    }
}

public sealed record BtEdition(BtListing Listing,BtMeasurement Measurement)
{
    public MovieSource Route=>new(){Url="bt-verified:"+Measurement.Fingerprint,Label="BT · "+Listing.Provider,
        Provider="BT",Width=Measurement.Width,Height=Measurement.Height,DurationSeconds=Measurement.Seconds,
        Verified=true,Measured=true,BtEdition=this};

    public Film PlaybackSession(Film movie)
    {
        // The overlay belongs to a directory, but the approved playback is a
        // temporary personal stream, independent of the HTTP station selector.
        string id="bt:"+Guid.NewGuid().ToString("N");
        var source=Route with {Provider="",Url=id,TorrentInput=id};
        return movie with {Id=id,Indexed=false,Origin=Origin.Personal,Sources=[source],
            Subtitles=Catalog.MatchingTimeline(movie.DurationSeconds,source.DurationSeconds)?movie.Subtitles:[]};
    }
}

public sealed record BtProbeTarget(BtTitle Film,string Quality,bool Upgrade)
{
    public IEnumerable<BtListing> Listings=>Film.Listings.Where(l=>l.Has(Quality))
        .OrderByDescending(l=>l.SeedersAtCheck??0);
    public string Key=>Film.Listings[0].Url+"|"+Quality;
}

// The library consults this overlay only when presenting choices. It never
// passes an unresolved BT route to HTTP prefetch, failover or automatic search.
public sealed class BtVerifiedIndex
{
    private readonly Dictionary<(string,int),List<(Film Film,BtEdition Edition)>> byName=[];
    private static IEnumerable<string> Names(string title,string original)=>
        new[]{Display.Key(title),Display.Key(original)}.Where(x=>x.Length>0).Distinct();

    // A catalogue duration can be rounded to the nearest minute. Wider gaps
    // are insufficient evidence to attach a verified release to that card.
    private static bool Fits(Film film,int seconds)=>film.Origin!=Origin.Personal &&
        film.DurationSeconds>=3600 && seconds>=3600 &&
        Math.Abs((long)film.DurationSeconds-seconds)<=90;

    public IReadOnlyList<Film> Films {get;}
    public IReadOnlyList<BtMeasurement> Records {get;}
    public IReadOnlyList<Film> ActiveFilms(DateTimeOffset now)=>Films.Where(f=>For(f,now).Any()).ToArray();

    public BtVerifiedIndex(IEnumerable<BtTitle> titles,IEnumerable<BtMeasurement> rows,
        IEnumerable<Film> library,DateTimeOffset now)
    {
        var cards=new List<Film>();
        var accepted=new List<BtMeasurement>();
        Films=cards;
        Records=accepted;
        var lookup=rows.Where(r=>r.Fresh(now)).OrderByDescending(r=>r.CheckedAt).ToLookup(r=>r.Url);
        if(lookup.Count==0)return;
        var films=library.Where(f=>f.Origin!=Origin.Personal && f.DurationSeconds>=3600)
            .SelectMany(f=>Names(f.Title,f.OriginalTitle).Select(name=>(name,film:f)))
            .ToLookup(x=>(x.name,x.film.Year),x=>x.film);
        var seen=new HashSet<string>();
        var identities=new HashSet<string>();
        foreach(var title in titles)
        {
            foreach(var item in title.Listings)
            foreach(var row in lookup[item.Url])
            {
                if(!row.Valid(item,now) || title.Minutes>0 && !Catalog.SameCut(title.Minutes*60,row.Seconds) ||
                    !seen.Add(row.Fingerprint))continue;
                var names=title.Listings.SelectMany(l=>Names(l.Title,l.OriginalTitle)).Distinct().ToArray();
                var candidates=names.SelectMany(n=>films[(n,row.Year)]).ToArray();
                var possible=candidates.Where(f=>Fits(f,row.Seconds))
                    .DistinctBy(f=>(f.Id,f.DurationSeconds)).ToArray();
                var matching=possible.DistinctBy(f=>f.Identity).ToArray();
                if(matching.Length>1)continue; // never guess between ambiguous aliases
                bool conflicting=possible.Length>1 &&
                    possible.Max(f=>f.DurationSeconds)-possible.Min(f=>f.DurationSeconds)>60;
                var card=(!conflicting?matching.FirstOrDefault():null)??new Film{Id="bt-film:"+Links.Hash(item.Url),Indexed=true,
                    Origin=Origin.Community,Title=candidates.Length>0?title.Title+" · BT 不同片长":title.Title,
                    OriginalTitle=title.OriginalTitle,
                    Year=row.Year,DurationSeconds=row.Seconds};
                if(identities.Add(card.Identity))cards.Add(card);
                accepted.Add(row);
                var edition=new BtEdition(item,row);
                foreach(string key in names.Concat(Names(card.Title,card.OriginalTitle)).Distinct())
                {
                    if(!byName.TryGetValue((key,row.Year),out var bucket))byName[(key,row.Year)]=bucket=[];
                    bucket.Add((card,edition));
                }
            }
        }
    }

    public IEnumerable<MovieSource> For(Film film,DateTimeOffset now)
    {
        if(byName.Count==0 || film.Origin==Origin.Personal || film.DurationSeconds<3600)yield break;
        var seen=new HashSet<string>();
        foreach(var name in Names(film.Title,film.OriginalTitle))
        {
            if(!byName.TryGetValue((name,film.Year),out var bucket))continue;
            foreach(var (card,edition) in bucket)
            {
                var row=edition.Measurement;
                if(card.Identity==film.Identity && Fits(film,row.Seconds) && row.Fresh(now) &&
                   seen.Add(row.Fingerprint))yield return edition.Route;
            }
        }
    }

    // Only public catalogue metadata contributes to upgrade matching. History,
    // imported files and personal search terms never become batch requests.
    public static IEnumerable<BtProbeTarget> Plan(IEnumerable<BtTitle> titles,
        IEnumerable<(Film Film,int Tier)> grades,IEnumerable<BtMeasurement> verified)
    {
        var known=grades.Where(x=>x.Film.Origin!=Origin.Personal && x.Film.DurationSeconds>=3600 && x.Tier>0)
            .SelectMany(x=>Names(x.Film.Title,x.Film.OriginalTitle).Select(n=>(name:n,x.Film,x.Tier)))
            .ToLookup(x=>(x.name,x.Film.Year));
        var measured=verified.ToLookup(r=>r.Url,r=>VideoQuality.Tier(r.Width,r.Height));
        var queue=new List<BtProbeTarget>();
        foreach(var film in titles)
        {
            if(film.Minutes is >0 and <60)continue;
            var tiers=film.Listings.SelectMany(l=>Names(l.Title,l.OriginalTitle)).Distinct()
                .SelectMany(n=>known[(n,film.Year)]).Where(x=>Catalog.SameCut(x.Film.DurationSeconds,film.Minutes*60))
                .Select(x=>x.Tier).Concat(film.Listings.SelectMany(l=>measured[l.Url])).ToHashSet();
            if(film.UpgradeFrom>0)tiers.Add(film.UpgradeFrom);
            int highest=tiers.DefaultIfEmpty().Max();
            foreach(var quality in BtListing.Tiers)
            {
                if(!film.Includes(quality))continue;
                int tier=int.Parse(quality[..^1]);
                if(tiers.Contains(tier) || tier<=1080 && highest>=tier)continue;
                queue.Add(new(film,quality,highest is >0 and <=1080 && tier>=1440));
            }
        }
        return queue.OrderByDescending(x=>x.Upgrade)
            .ThenByDescending(x=>x.Quality is "2160p" or "1440p")
            .ThenByDescending(x=>x.Film.Year>=2021)
            .ThenByDescending(x=>x.Quality=="1440p")
            .ThenByDescending(x=>x.Film.Listings.Max(l=>l.SeedersAtCheck??0));
    }
}
