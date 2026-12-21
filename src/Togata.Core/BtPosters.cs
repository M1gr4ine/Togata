using System.Text.RegularExpressions;

namespace Togata.Core;

// Local lookup, built once per catalogue snapshot. Listing IDs are the only
// input to the fixed poster service address.
public sealed class BtPosters
{
    private readonly ILookup<(string Name,int Year),Film> _films;

    public BtPosters(IEnumerable<Film> films)
    {
        _films=films.Where(f=>f.Origin!=Origin.Personal && f.Poster.Length>0 && f.Year is >=1880 and <=2200)
            .SelectMany(f=>new[]{f.Title,f.OriginalTitle}.Select(Display.Key)
                .Where(n=>n.Length>0).Distinct().Select(n=>(Name:n,Film:f)))
            .ToLookup(x=>(x.Name,x.Film.Year),x=>x.Film);
    }

    public string? LibraryPoster(BtTitle title)
    {
        var names=new[]{title.Title,title.OriginalTitle}
            .Concat(title.Listings.SelectMany(l=>new[]{l.Title,l.OriginalTitle}))
            .Select(Display.Key).Where(n=>n.Length>0).Distinct();
        var candidates=names.SelectMany(n=>_films[(n,title.Year)]).Distinct().ToArray();
        return BtRouteMatch.LibraryCard(title,candidates)?.Poster;
    }

    public static string? ServicePoster(BtTitle title)
    {
        var ids=title.Listings.Select(l=>l.Imdb).Where(s=>!string.IsNullOrEmpty(s))
            .Distinct(StringComparer.Ordinal).Take(2).ToArray();
        if(ids.Length!=1 || !Regex.IsMatch(ids[0],@"\Att[0-9]{7,10}\z",RegexOptions.CultureInvariant))return null;
        return "https://images.metahub.space/poster/medium/"+ids[0]+"/img";
    }

    public static bool IsServicePoster(string url) => url.Length<=80 &&
        Regex.IsMatch(url,@"\Ahttps://images\.metahub\.space/poster/medium/tt[0-9]{7,10}/img\z",
            RegexOptions.CultureInvariant);
}