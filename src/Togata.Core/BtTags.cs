using System.Text.Json;

namespace Togata.Core;

public static class BtTags
{
    private sealed record Tags(string Region,string[] Genres);

    private static Dictionary<string,Tags> Read(string path)
    {
        var values=new Dictionary<string,Tags>(StringComparer.Ordinal);
        var duplicates=new HashSet<string>(StringComparer.Ordinal);
        try
        {
            if(!File.Exists(path) || new FileInfo(path).Length>16*1024*1024)return values;
            using var file=File.OpenRead(path);
            using var document=JsonDocument.Parse(file);
            if(document.RootElement.ValueKind!=JsonValueKind.Array)return values;
            foreach(var row in document.RootElement.EnumerateArray())
            {
                if(row.ValueKind!=JsonValueKind.Array || row.GetArrayLength()!=3 ||
                    row[0].ValueKind!=JsonValueKind.String || row[1].ValueKind!=JsonValueKind.String ||
                    row[2].ValueKind!=JsonValueKind.String)continue;
                string id=row[0].GetString()!,region=row[1].GetString()!,genre=row[2].GetString()!;
                if(!BtListing.ValidImdb(id) || region.Length>200 || genre.Length>200)continue;
                var tags=new Tags(region.Trim(),genre.Split('/',StringSplitOptions.TrimEntries|StringSplitOptions.RemoveEmptyEntries));
                if(!values.TryAdd(id,tags))duplicates.Add(id);
            }
            foreach(var id in duplicates)values.Remove(id);
        }
        catch(Exception e) when(e is IOException or UnauthorizedAccessException or JsonException) { values.Clear(); }
        return values;
    }

    // Called on a background worker once. No guessed tags or remote lookups.
    public static BtTitle[] Apply(BtTitle[] titles,IEnumerable<Film> films,string file)
    {
        var index = new BtRouteMatch.LibraryIndex(films);
        var matches = titles.Select(index.Find).ToArray();
        var collisions=matches.Where(f=>f!=null).GroupBy(f=>f!.Identity)
            .Where(g=>g.Count()>1).Select(g=>g.Key).ToHashSet(StringComparer.Ordinal);
        var ids=titles.Select(t => t.UniqueImdb()).ToArray();
        var unique=ids.Where(id=>id!=null).GroupBy(id=>id!,StringComparer.Ordinal)
            .Where(g=>g.Count()==1).Select(g=>g.Key).ToHashSet(StringComparer.Ordinal);
        var stored=Read(file);
        var result=new BtTitle[titles.Length];
        for(int i=0;i<titles.Length;i++)
        {
            var film=matches[i];
            if(film!=null && collisions.Contains(film.Identity))film=null;
            Tags? extra=null;
            if(ids[i] is {} id && unique.Contains(id))stored.TryGetValue(id,out extra);
            result[i]=titles[i] with {
                Region=film!=null && !string.IsNullOrWhiteSpace(film.Region)?film.Region:extra?.Region??"",
                Genres=film!=null && film.Genres.Any(g=>!string.IsNullOrWhiteSpace(g))?film.Genres:extra?.Genres??[]
            };
        }
        return result;
    }
}
