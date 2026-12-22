using Togata.Playback;
using Togata.Torrent;

namespace Togata.App;

internal sealed partial class MovieDesk
{
    private readonly Task<BtTitle[]> _btTitles=Task.Run(()=>BtDirectory.Read(App.ContentPath));
    public Task<BtTitle[]> BtTitlesAsync=>_btTitles;
    private Task<BtTitle[]>? _btBrowseTitles;
    // Created only when BT browsing is first opened, off the UI thread.
    internal Task<BtTitle[]> BtBrowseTitlesAsync
    {
        get
        {
            if(_btBrowseTitles!=null)return _btBrowseTitles;
            var films=_features.Concat(Films).Concat(_optional).Concat(DirectoryFilms).Distinct().ToArray();
            return _btBrowseTitles=Task.Run(async ()=>
                BtTags.Apply(await _btTitles.ConfigureAwait(false),films,Path.Combine(App.ContentPath,"stations","bt-tags.json")));
        }
    }
    internal async Task<BtBrowseResults> BrowseBt(BtBrowseFilter filter,CancellationToken token)
    {
        var titles=await BtBrowseTitlesAsync.WaitAsync(token).ConfigureAwait(false);
        return await Task.Run(()=>filter.Search(titles,token),token).ConfigureAwait(false);
    }
    public BtTitle[] BtTitles=>_btTitles.GetAwaiter().GetResult();
    public async Task<BtTitle?> UpgradeFor(Film film)
    {
        var films=await _btTitles.ConfigureAwait(false);
        var names=new[]{Display.Key(film.Title),Display.Key(film.OriginalTitle)}.Where(n=>n.Length!=0).ToHashSet();
        var matches=films.Where(t=>t.Year==film.Year && (t.Grades&12)!=0 &&
            Catalog.SameCut(t.Minutes*60,film.DurationSeconds) && t.Listings.Any(l=>
                names.Contains(Display.Key(l.Title)) || names.Contains(Display.Key(l.OriginalTitle)))).Take(2).ToArray();
        return matches.Length==1?matches[0]:null;
    }
    private static string BtFile=>Path.Combine(App.DataPath,"bt-verified.json");
    private BtMeasurement[] _btMeasurements=[];
    public IReadOnlyList<BtMeasurement> BtMeasurements=>_btMeasurements;
    public BtVerifiedIndex Bt {get;private set;}=new([],[],[],DateTimeOffset.UtcNow);

    private void LoadBtMeasurements()
    {
        var rows=BtMeasurement.Read(BtFile).Concat(BtMeasurement.Read(
            Path.Combine(App.ContentPath,"stations","bt-verified.json"))).ToArray();
        if(rows.Length!=0)SetBtMeasurements(rows,false);
    }

    public void SetBtMeasurements(IEnumerable<BtMeasurement> rows,bool save=true)
    {
        var now=DateTimeOffset.UtcNow;
        var titles=BtTitles;
        var listings=titles.SelectMany(t=>t.Listings).ToLookup(l=>l.Url,StringComparer.Ordinal);
        // Keep valid measurements even if a currently enabled catalogue has
        // ambiguous aliases. Another source selection may resolve the match.
        _btMeasurements=rows.Where(r=>r is {Url:{Length:>0}} &&
            listings[r.Url].Any(l=>r.Valid(l,now))).DistinctBy(r=>(r.Url,r.Fingerprint)).ToArray();
        Bt=new(titles,_btMeasurements,PublicFilms.Concat(_features).Concat(DirectoryFilms),now);
        BrowseRevision++;
        if(!save)return;
        try { BtMeasurement.Save(BtFile,_btMeasurements); }
        catch(Exception e) when(e is IOException or UnauthorizedAccessException)
        {
            App.Log("BT measurements "+e.GetType().Name);
            Message?.Invoke("BT 实测结果仅在本次打开期间生效，未能写入数据目录。");
        }
    }

    public IEnumerable<MovieSource> LibraryEligible(Film film)=>Eligible(film).Concat(Bt.For(film,DateTimeOffset.UtcNow));

    public List<MovieSource> LibrarySources(Film film,QualityMode? grade=null)
    {
        var routes=Sources(film,grade);
        var bt=Bt.For(film,DateTimeOffset.UtcNow).ToArray();
        if(bt.Length==0)return routes;
        var desired=grade??Profile.Quality;
        // Prefer a direct stream at the same quality. Never pass the virtual
        // route to the player's automatic retries or to network warmup.
        return routes.Concat(bt).OrderByDescending(s=>Catalog.SameCut(film.DurationSeconds,s.DurationSeconds))
            .ThenByDescending(s=>desired.Matches(s)).ThenByDescending(s=>s.Rank)
            .ThenBy(s=>s.BtEdition!=null).ToList();
    }
}

internal sealed class BtReleaseChangedException : IOException;

public partial class MainWindow
{
    private IReadOnlyList<Film> VerifiedBtMovies=>_desk.Bt.ActiveFilms(DateTimeOffset.UtcNow);
    private (string Id,BtListing Listing,BtOption Option)? _btViewing;
    private readonly Dictionary<string,BtOption> _btReady=[];

    private bool AddBt(BtMeasurement row,BtOption option)
    {
        _desk.SetBtMeasurements(_desk.BtMeasurements.Prepend(row));
        if(!_desk.Bt.Records.Contains(row))return false;
        _btReady[row.Fingerprint]=option;
        UpdateGradeCounts();
        return true;
    }

    internal void ObserveBt(string id,PlayerState state)
    {
        if(_btViewing is not {} view || view.Id!=id)return;
        _btViewing=null;
        if(BtMeasurement.Observe(view.Listing,view.Option,state.Width,state.Height,(int)state.Duration,
            DateTimeOffset.UtcNow) is {} row)AddBt(row,view.Option);
    }

    internal void RevokeBt(MovieSource? route)
    {
        if(route==null)return;
        if(_btViewing?.Id==route.Url)_btViewing=null;
        if(route.BtEdition is {} edition){ForgetBt(edition.Measurement);return;}
        if(route.TorrentOption is not {} option)return;
        var row=_desk.BtMeasurements.FirstOrDefault(r=>r.Matches(option));
        if(row!=null)ForgetBt(row);
    }

    internal void ForgetBt(BtMeasurement row)
    {
        _btReady.Remove(row.Fingerprint);
        _btStartup.Remove(row.Fingerprint);
        _desk.SetBtMeasurements(_desk.BtMeasurements.Where(r=>r.Fingerprint!=row.Fingerprint));
        UpdateGradeCounts();
    }

    // Retain only an in-process link for the exact release that just decoded.
    // A cold start re-resolves the listing and refuses a changed version.
    internal async Task<BtOption> VerifiedOption(BtEdition edition,CancellationToken ct)
    {
        var row=edition.Measurement;
        ct.ThrowIfCancellationRequested();
        if(!row.Valid(edition.Listing,DateTimeOffset.UtcNow))throw new BtReleaseChangedException();
        if(!_btReady.TryGetValue(row.Fingerprint,out var option) || !row.Matches(option))
        {
            var options=await new BtDirectory(_desk.Http).ResolveAsync(row.Url,edition.Listing,ct);
            ct.ThrowIfCancellationRequested();
            option=options.FirstOrDefault(row.Matches)??throw new BtReleaseChangedException();
            _btReady[row.Fingerprint]=option;
        }
        return option;
    }

    internal const string BtNotice="连接公开 P2P 网络和公共 Tracker 后，节点可见你的 IP，也可能上传已收到的分片。请只使用有权分享的内容。";

    private bool TryVerifiedBt(Film movie,MovieSource? selected,QualityMode? once)
    {
        if(selected!=null && selected.BtEdition==null || _desk.Bt.Records.Count==0)return false;
        var grade=once??P.Quality;
        var routes=_desk.LibrarySources(movie,grade);
        var chosen=selected==null?routes.FirstOrDefault():routes.FirstOrDefault(s=>s.BtEdition==selected.BtEdition);
        if(chosen?.BtEdition is not {} edition)return false;
        if(selected==null)
        {
            bool exact=once!=null || P.QualityLocked;
            if(exact && !grade.Matches(chosen))return false;
            if(!exact && grade!=QualityMode.Highest && !grade.Matches(chosen) &&
                (routes.Any(s=>s.BtEdition==null) || _desk.Samples.For(movie).Contains(grade.Target())))return false;
            if(routes.Any(s=>s.BtEdition==null && QualityPolicy.HasGrade(movie,
                QualityPolicy.ShelfGrade(chosen.Quality),[s])))return false;
        }
        void Start(bool remember)
        {
            if(_leaving || App.BackgroundCheck)return;
            if(remember){P.DirectVerifiedBt=true;_desk.Save();}
            var session=edition.PlaybackSession(movie);
            _btViewing=null;
            var title=BtTitles.FirstOrDefault(t=>t.Listings.Contains(edition.Listing));
            Play(session,session.Sources[0],btRoutes:new(title,movie));
        }
        if(P.DirectVerifiedBt){Start(false);return true;}
        AbortMatch();
        ShowDrawer("BT 播放");
        AddHeading(movie.Title+"  ·  "+chosen.Quality);
        DrawerBody.Children.Add(Paragraph(Display.Join(edition.Listing.Provider,
            $"{chosen.Width} × {chosen.Height}",Display.Runtime(chosen.DurationSeconds))));
        DrawerBody.Children.Add(Paragraph(BtNotice));
        DrawerBody.Children.Add(Paragraph("退出时清理临时视频，不写播放历史。允许直接播放后，点击已核验的 BT 版本就会联网。可在「片库 → 核验 BT 片源」关闭。"));
        DrawerBody.Children.Add(ActionButton("仅这一次",()=>Start(false),"Strong"));
        DrawerBody.Children.Add(ActionButton("允许已核验的 BT 版本直接播放",()=>Start(true),"Secondary"));
        DrawerBody.Children.Add(ActionButton("返回影片详情",()=>Details(movie,noMatch:true),"Link"));
        return true;
    }
}
