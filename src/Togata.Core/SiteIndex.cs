using System.Text.Json;
using System.Text.RegularExpressions;
using Togata.Providers;

namespace Togata.Core;

/// <summary>Local title lookup for sites that publish detail pages but have no search endpoint.</summary>
public sealed class SiteIndex
{
    private sealed record Entry(string Title,int Year,int[] Ids,string? Poster=null,string? Region=null,string[]? Genres=null);
    private sealed record Site(string Url,Entry[] Films);
    private readonly Dictionary<string,ILookup<string,Entry>> _sites = new(StringComparer.Ordinal);
    private static readonly IReadOnlyDictionary<string,string> ArtHosts=new Dictionary<string,string>
    {
        ["suoniapi.com"]="snzypic.vip", ["caiji.shandianzy.vip"]="shandianpic.vip", ["cj.yayazy.net"]="pic.yayazy.info"
    };
    private static readonly Regex Cover=new(@"\A/upload/vod/[0-9]{8}-[0-9]{1,3}/[a-f0-9]{32}\.jpg\z",RegexOptions.CultureInvariant);
    private static readonly Regex Area=new(@"\A[\u3400-\u9fff]{1,12}(?:、[\u3400-\u9fff]{1,12}){0,5}\z",RegexOptions.CultureInvariant);

    private static Entry Card(string url,Entry row)
    {
        var host=ArtHosts.GetValueOrDefault(new Uri(url).IdnHost);
        string prefix=$"https://{host}";
        var valid=host!=null && row.Poster is {Length:<=160} link &&
            link.StartsWith(prefix,StringComparison.Ordinal) && Cover.IsMatch(link[prefix.Length..]);
        return row with
        {
            Poster=valid?row.Poster:"",
            Region=row.Region is { Length:<=80 } region && Area.IsMatch(region)?region:"",
            Genres=(row.Genres??[]).Where(g=>g is {Length:>0 and <=8} && g.All(c=>c is >= '\u3400' and <= '\u9fff'))
                .Distinct().Take(4).ToArray()
        };
    }

    public static bool CoverAllowed(string link,IEnumerable<SourceRule> selected)
    {
        if(!Uri.TryCreate(link,UriKind.Absolute,out var uri) || !ArtHosts.Values.Contains(uri.IdnHost))return true;
        string prefix=$"https://{uri.IdnHost}";
        return link.Length<=160 && link.StartsWith(prefix,StringComparison.Ordinal) && Cover.IsMatch(link[prefix.Length..]) &&
            selected.Any(r=>Uri.TryCreate(r.Url,UriKind.Absolute,out var site) && ArtHosts.GetValueOrDefault(site.IdnHost)==uri.IdnHost);
    }

    public static SiteIndex Load(string content, IEnumerable<SourceRule> rules)
    {
        var path=Path.Combine(content,"site-index.json");
        if (!File.Exists(path) || new FileInfo(path).Length>2_097_152) return new();
        return Parse(File.ReadAllText(path),rules);
    }

    public static SiteIndex Parse(string json,IEnumerable<SourceRule> rules)
    {
        var index=new SiteIndex();
        var known=rules.Select(r=>r.Url).ToHashSet(StringComparer.Ordinal);
        foreach(var site in JsonSerializer.Deserialize<Site[]>(json,Catalog.Json)??[])
        {
            if (site==null || !known.Contains(site.Url) || site.Films is not {Length:>0 and <=20000}) continue;
            var seen=new HashSet<int>();
            if (site.Films.Any(f=>f==null || f.Year is <1880 or >2100 || !FilmSearch.IsSearchTerm(f.Title)
                || f.Ids is not {Length:>0 and <=24} || f.Ids.Any(i=>i<=0 || !seen.Add(i)))) continue;
            index._sites.TryAdd(site.Url,site.Films.Select(f=>Card(site.Url,f)).ToLookup(f=>Display.Key(f.Title),StringComparer.Ordinal));
        }
        return index;
    }

    public int Count(SourceRule rule) => _sites.TryGetValue(rule.Url,out var rows)
        ? rows.Sum(g=>g.Count()) : 0;

    // Entries were filtered by Card while parsing the bundled index. Keep the
    // exact URLs, including those not currently selected, for disk-cache eligibility.
    internal IEnumerable<string> ApprovedPosters() => _sites.Values.SelectMany(rows=>rows.SelectMany(group=>group))
        .Select(row=>row.Poster).OfType<string>().Where(url=>url.Length>0);

    internal bool IsIndexed(SourceRule rule) => rule.DirectoryOnly || _sites.ContainsKey(rule.Url);

    // Catalogue records are leads, never playable routes or proof of quality.
    // Take art only from a matching year, so a remake keeps its own cover.
    public IReadOnlyList<Film> Browse(IEnumerable<SourceRule> selected,IEnumerable<Film> features)
    {
        var rows=selected.Where(rule=>_sites.ContainsKey(rule.Url)).DistinctBy(rule=>rule.Url)
            .SelectMany(rule=>_sites[rule.Url].SelectMany(group=>group))
            .GroupBy(row=>(Display.Key(row.Title),row.Year)).ToArray();
        if (rows.Length==0) return [];
        var posters=features.Where(f=>f.Indexed).ToLookup(f=>(Display.Key(f.Title),f.Year));
        return rows.Select(group=>
        {
            var row=group.First();
            var key=Display.Key(row.Title);
            var card=posters[(key,row.Year)].FirstOrDefault();
            return (card??new Film { Id="online:"+Links.Hash(key+row.Year) }) with
            {
                Title=row.Title, Year=row.Year, Origin=Origin.Community, Indexed=true,
                Poster=card?.Poster is {Length:>0} p?p:group.FirstOrDefault(e=>e.Poster?.Length>0)?.Poster??"",
                Region=card?.Region is {Length:>0} region?region:group.FirstOrDefault(e=>e.Region?.Length>0)?.Region??"",
                Genres=card?.Genres is {Length:>0} tags?tags:group.SelectMany(e=>e.Genres??[]).Distinct().Take(4).ToArray(),
                Sources=[], Subtitles=[], Website=""
            };
        }).OrderByDescending(f=>f.Poster.Length>0).ThenByDescending(f=>f.Year)
            .ThenBy(f=>f.Title,StringComparer.Ordinal).ToArray();
    }

    public async Task<IReadOnlyList<ProviderFilm>> SearchAsync(HttpClient client,SourceRule rule,
        string title,int year,CancellationToken token,bool exactOnly=false)
    {
        token.ThrowIfCancellationRequested();
        if(!FilmSearch.IsSearchTerm(title)) return [];
        var provider=new MacCmsProvider(client,rule.Url);
        if (!_sites.TryGetValue(rule.Url,out var rows))
            return rule.DirectoryOnly ? [] : await provider.SearchAsync(title,token).ConfigureAwait(false);

        // Prefer exact matches, then longer titles. Do not broadcast a query to catalogue-only sites.
        var key=Display.Key(title);
        IEnumerable<Entry> matches=rows[key];
        if(!exactOnly && key.EnumerateRunes().Take(2).Count()==2)
            matches=matches.Concat(rows.Where(g=>g.Key!=key && g.Key.Contains(key,StringComparison.Ordinal))
                .OrderBy(g=>g.Key.Length).SelectMany(g=>g));
        var wanted=matches.Where(m=>year==0 || m.Year==year)
            .SelectMany(m=>m.Ids.Select(id=>(id,m.Year,Title:Display.Key(m.Title)))).Take(12).ToArray();
        if(wanted.Length==0) return [];

        var result=await provider.LookupAsync(wanted.Select(w=>w.id),token).ConfigureAwait(false);
        // IDs can be recycled. Never accept an unrelated film even if the server ignores its ids parameter.
        return result.Where(f=>wanted.Any(w=>provider.HasId(f,w.id) && f.Year==w.Year &&
            Display.Key(f.Title)==w.Title)).OrderByDescending(f=>Display.Key(f.Title)==key).ToArray();
    }
}
