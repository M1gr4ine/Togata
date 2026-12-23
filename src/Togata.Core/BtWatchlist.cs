namespace Togata.Core;

// A playing BT URL is a one-session key. Save a movie or a minimal reference
// that must go through the normal confirmation flow when opened again.
public static class BtWatchlist
{
    private const string DirectoryPrefix="bt-film:", MagnetPrefix="bt-magnet:", FilePrefix="bt-file:";

    public static bool IsBookmark(Film movie)=>movie.Indexed &&
        (movie.Id.StartsWith(DirectoryPrefix,StringComparison.Ordinal) ||
         movie.Id.StartsWith(MagnetPrefix,StringComparison.Ordinal) || IsLocalFile(movie));

    public static bool IsLocalFile(Film movie)=>movie.Id.StartsWith(FilePrefix,StringComparison.Ordinal);

    public static string? Magnet(Film movie)
    {
        if(!movie.Id.StartsWith(MagnetPrefix,StringComparison.Ordinal))return null;
        var hash=movie.Id[MagnetPrefix.Length..];
        var input="magnet:?xt=urn:btih:"+hash;
        return BtDirectory.HashMagnet(input)==input?input:null;
    }

    public static Film Card(Film session,Film? original,BtTitle? title,IEnumerable<Film> library)
    {
        if(!session.Id.StartsWith("bt:",StringComparison.Ordinal))return session;
        if(original!=null)return original;
        if(title!=null)
        {
            var matched=BtRouteMatch.LibraryCard(title,library);
            return new Film
            {
                Id=DirectoryPrefix+Links.Hash(title.Listings[0].Url),Origin=Origin.Community,Indexed=true,
                Title=matched?.Title??title.Title,OriginalTitle=title.OriginalTitle,Year=title.Year,
                DurationSeconds=title.DurationSeconds,Region=matched?.Region??title.Region,Genres=matched?.Genres??title.Genres,
                Poster=matched?.Poster is {Length:>0} poster?poster:BtPosters.ServicePoster(title)??"",
                Description=matched?.Description??"",Director=matched?.Director??""
            };
        }
        string input=session.Sources[0].TorrentInput!;
        string id=BtDirectory.HashMagnet(input) is {} magnet
            ? MagnetPrefix+magnet[(magnet.LastIndexOf(':')+1)..]
            : FilePrefix+Links.Hash(input.ToUpperInvariant());
        return new Film {Id=id,Indexed=true,Origin=Origin.Personal,Title=session.Title};
    }
}
