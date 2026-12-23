using Togata.Core;

namespace Togata.App;

// Owned by one playback chain. None of these links enter history, automatic
// retries, or other films. A directory refresh must not erase a way back.
internal sealed class BtRouteContext(BtTitle? title, Film? card=null)
{
    internal BtTitle? Title {get;set;}=title;
    internal Film? Card {get;set;}=card;
    internal (MovieSource Source,double Position,double Duration)? PreviousDirect {get;set;}
    private readonly List<(BtOption Option,BtListing? Listing)> rows=[];
    private readonly Dictionary<(string Provider,string Fingerprint),(BtOption Option,BtListing? Listing)> selected=[];

    internal void Retain(BtOption option,BtListing? listing)
    {
        if(BtRouteMatch.Fingerprint(option.Magnet) is {} hash)
            selected[(option.Provider,hash)]=(option,listing);
    }

    internal void Remember(BtOption[] options,BtListing? listing)
    {
        if(listing!=null)rows.RemoveAll(x=>x.Listing==listing);
        rows.AddRange(options.Select(option=>(option,listing)));
    }

    internal void BeginRefresh()=>rows.RemoveAll(row=>row.Listing!=null);

    // A free-text result can name another film. Link it back to the original
    // catalogue only if that provider previously returned this exact release.
    internal BtListing? KnownListing(BtOption option)
    {
        if(BtRouteMatch.Fingerprint(option.Magnet) is not {} key)return null;
        return rows.FirstOrDefault(row=>row.Listing!=null && row.Option.Provider==option.Provider &&
            BtRouteMatch.Fingerprint(row.Option.Magnet)==key).Listing;
    }

    internal bool HasResults(BtListing listing)=>rows.Any(row=>row.Listing==listing);

    internal sealed record Choice(string Provider,string Fingerprint,BtListing? Listing,
        BtOption? Option,BtEdition? Edition)
    {
        internal string Key=>Provider+":"+Fingerprint;
        internal int Grade=>BtListing.Bit(Edition?.Measurement.Quality??Option!.Quality);
    }

    // Match the exact release, not just a grade, provider or movie. Prefer an
    // active measurement over the directory label for that same release.
    internal IEnumerable<Choice> Choices(MovieSource current,IEnumerable<MovieSource> verified)
    {
        string? active=current.BtEdition?.Measurement.Fingerprint ??
            BtRouteMatch.Fingerprint(current.TorrentOption?.Magnet??current.TorrentInput??current.Url);
        var entries=new Dictionary<(string,string),Choice>();
        foreach(var source in verified)
        {
            if(source.BtEdition is not {} edition || edition.Measurement.Fingerprint==active)continue;
            var key=(edition.Listing.Provider,edition.Measurement.Fingerprint);
            entries.TryAdd(key,new(key.Provider,key.Fingerprint,edition.Listing,null,edition));
        }
        var known=rows.Concat(selected.Values);
        foreach(var (option,listing) in BtRouteMatch.Alternatives(current,known,separateProviders:true))
        {
            var key=(option.Provider,Fingerprint:BtRouteMatch.Fingerprint(option.Magnet)!);
            entries.TryAdd(key,new(key.Provider,key.Fingerprint,listing,option,null));
        }
        return entries.Values.OrderByDescending(x=>x.Grade);
    }
}
