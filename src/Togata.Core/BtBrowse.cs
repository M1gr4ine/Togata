namespace Togata.Core;

public enum BtOrder { Recommended, Newest, Oldest, Title, Shortest, Longest }

public sealed record BtBrowseFilter(string Query="",string? Quality=null,bool Russian=false,
    bool Upgrades=false,bool Recent=false,BtOrder Order=BtOrder.Recommended,
    string Genre="全部类型",string Region="不限地区",string Period="不限年代")
{
    public bool Allows(BtTitle? film,string grade)=>(Quality==null || grade==Quality) &&
        (!Upgrades || film==null || film.Upgrade(grade,Russian));

    public bool Includes(BtTitle film,BtListing listing)=>
        (!Russian || listing.Provider is "Rutor" or "NNM-Club") &&
        listing.Has(Quality) && (!Upgrades || BtListing.Tiers.Any(g=>listing.Has(g) && Allows(film,g)));

    private bool MatchesMetadata(BtTitle title) =>
        (!Recent || title.Year>=2021) &&
        (Genre=="全部类型" || title.Genres.Any(g=>g.Contains(Genre,StringComparison.Ordinal))) &&
        (Region is "不限地区" or "全部" || !string.IsNullOrWhiteSpace(title.Region) && CinemaIndex.InRegion(title.Region,Region)) &&
        CinemaIndex.InPeriod(title.Year,Period);

    public bool Matches(BtTitle title) => MatchesMetadata(title) && title.Matches(Query) &&
        (Upgrades?title.Upgrade(Quality,Russian):title.Includes(Quality,Russian));

    // Each tier count ignores just the selected tier, so switching takes one click.
    public BtBrowseResults Search(IEnumerable<BtTitle> titles,CancellationToken token=default)
    {
        var match=BtTitle.Matcher(Query);
        var counts=BtListing.Tiers.Prepend("").ToDictionary(g=>g,_=>0);
        var results=new List<BtBrowseItem>();
        int upgrades=0;
        foreach(var film in titles)
        {
            token.ThrowIfCancellationRequested();
            if(!MatchesMetadata(film) || !match(film))continue;
            if(film.Upgrade(Quality,Russian))upgrades++;
            bool Has(string? tier)=>Upgrades?film.Upgrade(tier,Russian):film.Includes(tier,Russian);
            if(!Has(null))continue;
            counts[""]++;
            foreach(string grade in BtListing.Tiers)
                if(Has(grade))counts[grade]++;
            if(Has(Quality))results.Add(new(film,this));
        }
        IEnumerable<BtBrowseItem> ordered=Order switch
        {
            BtOrder.Newest=>results.OrderByDescending(i=>i.Film.Year),
            BtOrder.Oldest=>results.OrderBy(i=>i.Film.Year),
            BtOrder.Title=>results.OrderBy(i=>i.Film.Title,StringComparer.CurrentCultureIgnoreCase),
            BtOrder.Shortest=>results.OrderBy(i=>i.Film.DurationSeconds<=0?int.MaxValue:i.Film.DurationSeconds),
            BtOrder.Longest=>results.OrderByDescending(i=>i.Film.DurationSeconds),
            _=>results
        };
        return new(ordered.ToArray(),counts,upgrades);
    }
}

public sealed record BtBrowseResults(BtBrowseItem[] Items,IReadOnlyDictionary<string,int> Counts,int Upgrades);

// WPF evaluates these properties only on visible rows.
public sealed record BtBrowseItem(BtTitle Film,BtBrowseFilter Filter)
{
    public string Subtitle=>Display.Join(Film.OriginalTitle==Film.Title?null:Film.OriginalTitle,
        Film.UpgradeFrom>0?$"原片 {Film.UpgradeFrom}p":null);
    public string Duration=>Film.Minutes>0?$"{Film.Minutes} 分":"—";
    public string Providers=>string.Join(" / ",Film.Listings.Where(l=>Filter.Includes(Film,l))
        .Select(l=>l.Provider).Distinct());
    public bool HighResolution=>Filter.Allows(Film,"2160p") && Film.Includes("2160p",Filter.Russian) ||
        Filter.Allows(Film,"1440p") && Film.Includes("1440p",Filter.Russian);
    private IEnumerable<string> Labels=>BtListing.Tiers.Where(g=>Filter.Allows(Film,g)
        && Film.Includes(g,Filter.Russian)).Select(BtListing.Label);
    public string Grades=>string.Join("   ",Labels);
    public string TopGrade=>"标称 "+(Labels.FirstOrDefault()??"待测");
    public string Metadata=>Display.Join(Film.Year.ToString(),Film.Minutes>0?Duration:null,Providers);
    public string Description=>Display.Join(Film.Title,Subtitle,Film.Year.ToString(),Duration,"标称 "+Grades,Providers);
}
