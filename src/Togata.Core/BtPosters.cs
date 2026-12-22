using System.Text.RegularExpressions;

namespace Togata.Core;

// Local lookup, built once per catalogue snapshot. Listing IDs are the only
// input to the fixed poster service address.
public sealed class BtPosters
{
    private readonly BtRouteMatch.LibraryIndex _films;

    public BtPosters(IEnumerable<Film> films) =>
        _films = new(films.Where(f => f.Poster.Length > 0));

    public string? LibraryPoster(BtTitle title) => _films.Find(title)?.Poster;

    public static string? ServicePoster(BtTitle title) => title.UniqueImdb() is { } id
        ? $"https://images.metahub.space/poster/medium/{id}/img" : null;

    public static bool IsServicePoster(string url) => url.Length<=80 &&
        Regex.IsMatch(url,@"\Ahttps://images\.metahub\.space/poster/medium/tt[0-9]{7,10}/img\z",
            RegexOptions.CultureInvariant);
}
