using System.Collections.Concurrent;
using System.Diagnostics;
using System.Threading.Channels;
using Togata.Providers;

namespace Togata.Core;

public sealed record CheckResult(int Width, int Height, double DurationSeconds, int LatencyMs,
    bool Measured=true, int[]? AvailableTiers=null, long Bytes=0, int[]? MeasuredTiers=null, string MasterRevision="",
    string Codec="", int Discontinuities=0, int OpeningKbps=0);

public sealed record SearchUpdate(string Name, Film? Movie = null, bool Completed = false,
    string? Issue = null, int Matched = 0, int Verified = 0);

public sealed class FilmSearch(HttpClient client, Func<string, int, CancellationToken, Task<CheckResult>> checkHls)
{
    public SiteIndex Sites { get; init; } = new();

    private readonly SemaphoreSlim _probeSlots = new(7);
    private readonly SemaphoreSlim _searchSlots = new(5);
    private readonly ConcurrentDictionary<string, (DateTimeOffset Time, IReadOnlyList<ProviderFilm> Films)> _cache = new();
    private readonly SharedRequests<(long Generation,string Key),IReadOnlyList<ProviderFilm>> _lookups = new(TimeSpan.Zero,_=>false);
    private sealed record Measurement(CheckResult Result,long Expires);
    private readonly SharedRequests<(long Generation,string Url,int Target),Measurement?> _probes = new(TimeSpan.Zero,_=>false);
    private readonly object _generationGate = new();
    private long _generation;
    private readonly ConcurrentDictionary<(string Url,int Target), Measurement> _validated = new();

    // Apply the same guard at the edit box, history and provider boundaries.
    public static bool LooksLikeAddress(string input)
    {
        var value=input.Trim().Trim('"','“','”');
        return Path.IsPathRooted(value) || value.Contains('\\') || value.Contains("://") || value.StartsWith('/')
            || value.StartsWith("./") || value.StartsWith("../") || value.StartsWith("~/")
            || value.StartsWith("www.",StringComparison.OrdinalIgnoreCase)
            || value.StartsWith("magnet:",StringComparison.OrdinalIgnoreCase)
            || value.StartsWith("file:",StringComparison.OrdinalIgnoreCase)
            || value.StartsWith("http:",StringComparison.OrdinalIgnoreCase) || value.StartsWith("https:",StringComparison.OrdinalIgnoreCase)
            || value.Contains('?') && value.Contains('=')
            || value.Length>=2 && char.IsAsciiLetter(value[0]) && value[1]==':' && value.Length>2 && value[2]=='/';
    }

    public static bool IsSearchTerm(string text) => text.Length is >0 and <=120 && !text.Any(char.IsControl)
        && !LooksLikeAddress(text) && Display.Key(text).Length>0;

    public static (string Title, int Year) SplitTitle(string input)
    {
        var q=input.Trim();
        var raw=q.TrimEnd(')','）',']','】','年').TrimEnd();
        if (raw.Length>5 && (char.IsWhiteSpace(raw[^5]) || "([（【".Contains(raw[^5]))
            && int.TryParse(raw.AsSpan(raw.Length-4),out int year) && year>=1880 && year<=DateTime.UtcNow.Year+1)
        {
            var title=raw[..^4].TrimEnd().TrimEnd('(','[','（','【').TrimEnd();
            if (title.Length>0) return (title, year);
        }
        return (q,0);
    }

    public static Func<Film,bool> Matcher(string query)
    {
        var (title,year)=SplitTitle(query);
        var q=Display.Key(title);
        var number=q.Any(char.IsDigit);
        return movie=>q.Length>0 && (year==0 || movie.Year==year) &&
            (movie.SearchKey.Contains(q,StringComparison.Ordinal) || number && movie.TitleAndYear.Contains(q,StringComparison.Ordinal));
    }

    // Return title cards before any provider finishes. Prefer richer feature
    // metadata and reserve the first slots for exact matches, even on broad queries.
    public static IEnumerable<Film> LocalCards(string text,IEnumerable<Film> features,IEnumerable<Film> directory)
    {
        if (!IsSearchTerm(text)) return [];
        var matches=Matcher(text);
        var title=Display.Key(SplitTitle(text).Title);
        return features.Concat(directory).Where(matches).DistinctBy(f=>f.Identity)
            .OrderByDescending(f=>Display.Key(f.Title)==title ||
                (f.OriginalTitle.Length>0 && Display.Key(f.OriginalTitle)==title)).Take(30);
    }

    public async IAsyncEnumerable<SearchUpdate> SearchAsync(string text, IReadOnlyList<SourceRule> rules,
        bool archive, [System.Runtime.CompilerServices.EnumeratorCancellation] CancellationToken token = default,
        Film? exactFilm = null, int targetHeight=0)
    {
        string q = text.Trim();
        if (!IsSearchTerm(q)) yield break;
        using var work = CancellationTokenSource.CreateLinkedTokenSource(token);
        var events = Channel.CreateUnbounded<SearchUpdate>(new(){SingleReader = true});
        var jobs = rules.DistinctBy(x => x.Id).Take(40).Select(rule => Run(rule, q, events.Writer, work.Token,exactFilm,targetHeight)).ToList();
        if (archive) jobs.Add(Run(null, q, events.Writer, work.Token,exactFilm,targetHeight));
        async Task CompleteAsync()
        {
            try { await Task.WhenAll(jobs).ConfigureAwait(false); events.Writer.TryComplete(); }
            catch (Exception e) { events.Writer.TryComplete(e); }
        }
        _ = CompleteAsync();
        try
        {
            await foreach (var e in events.Reader.ReadAllAsync(token).ConfigureAwait(false)) yield return e;
        }
        finally { await work.CancelAsync().ConfigureAwait(false); }
    }

    private async Task Run(SourceRule? rule, string query, ChannelWriter<SearchUpdate> output, CancellationToken cancel,Film? exactFilm,int targetHeight)
    {
        string name = rule?.Name ?? "互联网档案馆";
        string id = rule?.Id ?? Catalog.ArchiveSearch;
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancel);
        timeout.CancelAfter(TimeSpan.FromSeconds(17));
        var token = timeout.Token;
        int matched = 0, valid = 0;
        string? issue = null;
        try
        {
            var (title,year) = SplitTitle(query);
            var expectedYear=exactFilm?.Year is >0 ? exactFilm.Year : year;
            var matches=Matcher(query);
            var exactIndex=exactFilm!=null && rule!=null && Sites.IsIndexed(rule);
            async Task<Film[]> Lookup(string term, CancellationToken lookupToken, bool original=false)
            {
                var cacheKey = id + (exactIndex ? ":exact:" : ":") + expectedYear + ":" + term;
                // Keep catalogue misses across alias checks. Free searches retry immediately.
                bool reuseMiss=exactFilm!=null;
                if (!_cache.TryGetValue(cacheKey, out var cached) || (!reuseMiss && cached.Films.Count==0) ||
                    DateTimeOffset.UtcNow - cached.Time > TimeSpan.FromMinutes(3))
                {
                    long generation=Volatile.Read(ref _generation);
                    var result=await _lookups.Get((generation,cacheKey),async sharedToken=>
                    {
                        await _searchSlots.WaitAsync(sharedToken).ConfigureAwait(false);
                        try
                        {
                            // A completed request can have populated the cache while this task waited for a slot.
                            if (generation==Volatile.Read(ref _generation) && _cache.TryGetValue(cacheKey,out var ready) &&
                                (reuseMiss || ready.Films.Count>0) && DateTimeOffset.UtcNow-ready.Time<=TimeSpan.FromMinutes(3)) return ready.Films;
                            IReadOnlyList<ProviderFilm> found = rule == null
                                ? await new OpenFilmProvider(client).SearchAsync(term, sharedToken).ConfigureAwait(false)
                                : await Sites.SearchAsync(client,rule,term,expectedYear,sharedToken,exactIndex).ConfigureAwait(false);
                            sharedToken.ThrowIfCancellationRequested();
                            lock(_generationGate)
                            {
                                if(generation==_generation && (found.Count>0 || reuseMiss))
                                {
                                    if (_cache.Count >= 64) _cache.Clear();
                                    _cache[cacheKey]=(DateTimeOffset.UtcNow,found);
                                }
                            }
                            return found;
                        }
                        finally { _searchSlots.Release(); }
                    },lookupToken).ConfigureAwait(false);
                    cached=(DateTimeOffset.UtcNow,result);
                }
                var key=Display.Key(term);
                return cached.Films.Select(item => Film.FromProvider(item,
                    rule == null ? Origin.Classics : Origin.Community, id, name))
                    .Where(f=>rule==null || f.DurationSeconds<=0 || f.DurationSeconds>=rule.MinimumSeconds)
                    .Where(f => f.Sources.Length!=0 && (exactFilm!=null ? CinemaIndex.SameTitle(f,exactFilm) :
                        (year==0 || f.Year==year) && (rule==null || matches(f))))
                    .Where(f=>!original || Display.Key(f.Title)==key && Catalog.SameCut(exactFilm!.DurationSeconds,f.DurationSeconds))
                    .OrderByDescending(f => Display.Key(f.Title) == key)
                    .ThenByDescending(f => f.Year).Take(7).ToArray();
            }
            var movies=await Lookup(title,token).ConfigureAwait(false);
            // Retry a clean miss once per site, inside the original deadline. Never use free-form
            // provider subtitles, a search-box string or a partial directory match as a second query.
            bool retry=movies.Length==0 && rule!=null && exactFilm!=null && query==exactFilm.Title && CanRetryOriginal(exactFilm);
            if (retry)
            {
                using var budget=CancellationTokenSource.CreateLinkedTokenSource(token);
                budget.CancelAfter(TimeSpan.FromSeconds(4));
                movies=await Lookup(exactFilm!.OriginalTitle.Trim(),budget.Token,true).ConfigureAwait(false);
            }
            matched = movies.Length;
            // Test each provider's closest match first. A single noisy catalogue cannot
            // consume every slot before the other providers have even replied.
            async Task Inspect(Film movie,int index)
            {
                token.ThrowIfCancellationRequested();
                if (index>0 && movie.Sources.Take(4).Any(s=>Cached(s,targetHeight)==null))
                    await Task.Delay(280 * index,token).ConfigureAwait(false);
                async Task Validate(MovieSource src, int i)
                {
                    if (i > 0 && Cached(src,targetHeight)==null) await Task.Delay(350 * i, token).ConfigureAwait(false);
                    var playable = await ProbeAsync(movie, src, token,targetHeight).ConfigureAwait(false);
                    if (playable == null || rule!=null && playable.DurationSeconds>0 && playable.DurationSeconds<rule.MinimumSeconds ||
                        retry && exactFilm!.DurationSeconds>0 &&
                        (playable.DurationSeconds<=0 || !Catalog.SameCut(exactFilm.DurationSeconds,playable.DurationSeconds))) return;
                    Interlocked.Increment(ref valid);
                    output.TryWrite(new(name, playable));
                }
                await Task.WhenAll(movie.Sources.Take(4).Select(Validate)).ConfigureAwait(false);
            }
            await Task.WhenAll(movies.Select(Inspect)).ConfigureAwait(false);
            if (matched > 0 && valid == 0) issue = "没有通过播放检查的线路";
        }
        catch (OperationCanceledException) when (cancel.IsCancellationRequested) { return; }
        catch (OperationCanceledException) { issue = "查询超时"; }
        catch (HttpRequestException) { issue = "暂时连接不上"; }
        catch (Exception ex) when (ex is InvalidDataException or IOException or FormatException or ArgumentException
                                   or System.Text.RegularExpressions.RegexMatchTimeoutException or System.Text.Json.JsonException)
        { issue = "返回格式不兼容"; }
        if (!cancel.IsCancellationRequested) output.TryWrite(new(name, null, true, issue, matched, valid));
    }

    private static (string Url,int Target) CacheKey(MovieSource src,int target) => (src.Url,src.IsHls ? target : 0);
    private Measurement? Cached(MovieSource src,int target) =>
        _validated.TryGetValue(CacheKey(src,target), out var record) && record.Expires>Environment.TickCount64 ? record : null;

    public async Task<Film?> CheckCandidateAsync(Film movie,MovieSource source,CancellationToken token,int targetHeight=0)
    {
        if (!Links.IsPublicWeb(source.Url) || !movie.Sources.Contains(source)) return null;
        return await ProbeAsync(movie with {Indexed=false},source,token,targetHeight).ConfigureAwait(false);
    }

    private static bool CanRetryOriginal(Film seed)
    {
        var title=seed.OriginalTitle;
        return seed.Indexed && seed.Id.StartsWith("feature:",StringComparison.Ordinal) &&
            seed.Year>=1880 && seed.Year<=DateTime.UtcNow.Year+1 && IsSearchTerm(title) &&
            title.All(c=>char.IsLetterOrDigit(c) || " -'’!?,·".Contains(c)) &&
            Display.Key(title).Length>=2 && Display.Key(title)!=Display.Key(seed.Title) &&
            !title.Contains("localhost",StringComparison.OrdinalIgnoreCase);
    }

    // A catalogue page can already carry a direct route. Check those in parallel with
    // independent indexes, without asking that same provider for the same film again.
    public async IAsyncEnumerable<Film> ResolveAsync(Film seed,IReadOnlyList<SourceRule> rules,
        [System.Runtime.CompilerServices.EnumeratorCancellation] CancellationToken token=default,int targetHeight=0)
    {
        if (!seed.Indexed || rules.Count==0) yield break;
        using var source=CancellationTokenSource.CreateLinkedTokenSource(token);
        var ct=source.Token;
        var candidates=Channel.CreateUnbounded<Film>(new(){SingleReader=true});
        var known=seed.Sources.Where(x=>rules.Any(r=>r.Id==x.Provider)).DistinctBy(x=>x.Url).Take(5).ToList();
        var remaining=rules.Where(r=>known.All(x=>x.Provider!=r.Id)).ToArray();
        async Task Direct(MovieSource s)
        {
            var f=await CheckCandidateAsync(seed,s,ct,targetHeight).ConfigureAwait(false);
            if (f!=null && (f.DurationSeconds<=0 || f.DurationSeconds>=rules.First(r=>r.Id==s.Provider).MinimumSeconds))
                candidates.Writer.TryWrite(f);
        }
        async Task Search(IEnumerable<SourceRule> providers,string title)
        {
            var list=providers.ToArray();
            if (list.Length==0) return;
            await foreach(var update in SearchAsync(title,list,false,ct,seed,targetHeight).ConfigureAwait(false))
                if (update.Movie!=null) candidates.Writer.TryWrite(update.Movie);
        }
        async Task Feed()
        {
            try
            {
                await Task.WhenAll(known.Select(Direct).Append(Search(remaining,seed.Title))).ConfigureAwait(false);
                candidates.Writer.TryComplete();
            }
            catch(Exception e) { candidates.Writer.TryComplete(e); }
        }
        _=Feed();
        var films=new List<Film>();
        try
        {
            await foreach(var movie in candidates.Reader.ReadAllAsync(ct).ConfigureAwait(false))
            {
                if (movie.Sources.Any(s=>films.Any(f=>f.Sources.Any(x=>x.Url==s.Url)))) continue;
                films.Add(movie);
                yield return CinemaIndex.Enrich(seed,films);
            }
            if (known.Count>0 && !films.SelectMany(f=>f.Sources).Any(s=>
                Catalog.SameCut(seed.DurationSeconds,s.DurationSeconds) &&
                (targetHeight==0 || s.KnownSize && s.Rank==targetHeight)))
            {
                var failed=rules.Where(r=>known.Any(s=>s.Provider==r.Id)).ToArray();
                await foreach(var update in SearchAsync(seed.Title,failed,false,ct,seed,targetHeight).ConfigureAwait(false))
                    if (update.Movie!=null && update.Movie.Sources.Any(s=>!films.Any(f=>f.Sources.Any(x=>x.Url==s.Url))))
                    { films.Add(update.Movie); yield return CinemaIndex.Enrich(seed,films); }
            }
        }
        finally { await source.CancelAsync().ConfigureAwait(false); }
    }

    private async Task<Film?> ProbeAsync(Film movie, MovieSource source, CancellationToken token, int targetHeight)
    {
        token.ThrowIfCancellationRequested();
        if (movie.Origin == Origin.Community && movie.DurationSeconds is > 0 and < 1200) return null;
        long generation=Volatile.Read(ref _generation);
        try
        {
            var key=CacheKey(source,targetHeight);
            var measurement=Cached(source,targetHeight) ??
                await _probes.Get((generation,key.Url,key.Target),
                    ct=>ReadProbeAsync(source,targetHeight,generation,ct),token).ConfigureAwait(false);
            token.ThrowIfCancellationRequested();
            if(measurement==null)return null;
            var check=measurement.Result;
            int runtime=check.DurationSeconds>0 ? checked((int)Math.Round(check.DurationSeconds)) : movie.DurationSeconds;
            var validated = source with
            {
                Width = check.Width, Height = check.Height, Verified = true, StartupMs = check.LatencyMs,
                Codec=check.Codec.Length>0 ? check.Codec : source.Codec,
                Discontinuities=check.Discontinuities, OpeningKbps=check.OpeningKbps,
                CheckedUntil=measurement.Expires, Measured=check.Measured, MasterRevision=check.MasterRevision, AvailableTiers=check.AvailableTiers?.ToArray()??[], MeasuredTiers=check.MeasuredTiers?.ToArray()??[],
                TargetHeight=source.IsHls?targetHeight:0, Bytes=check.Bytes>0?check.Bytes:source.Bytes,
                DurationSeconds=runtime
            };
            return movie with { Sources=[validated], DurationSeconds=runtime };
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
        catch (Exception e) when (e is HttpRequestException or IOException or InvalidDataException or OperationCanceledException
                                   or FormatException or NotSupportedException or ArgumentException or OverflowException)
        { return null; }
    }

    // Share only the media measurement, never a caller's Film or source metadata.
    private async Task<Measurement?> ReadProbeAsync(MovieSource source,int targetHeight,long generation,CancellationToken token)
    {
        await _probeSlots.WaitAsync(token).ConfigureAwait(false);
        try
        {
            if(generation==Volatile.Read(ref _generation) && Cached(source,targetHeight) is { } ready)return ready;
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
            deadline.CancelAfter(TimeSpan.FromSeconds(9));
            CheckResult check;
            if (source.IsHls)
            {
                if (!source.Url.StartsWith("https://", StringComparison.OrdinalIgnoreCase)) return null;
                check=await checkHls(source.Url, targetHeight, deadline.Token).ConfigureAwait(false);
                if(check.DurationSeconds<1200)return null;
            }
            else
            {
                if (!source.Url.StartsWith("https://", StringComparison.OrdinalIgnoreCase)) return null;
                var stamp = Stopwatch.StartNew();
                using var response = await Network.OpenAsync(client, new(source.Url), deadline.Token, 4095).ConfigureAwait(false);
                await using var stream = await response.Content.ReadAsStreamAsync(deadline.Token).ConfigureAwait(false);
                byte[] head = new byte[4096];
                int got = await stream.ReadAtLeastAsync(head, head.Length, false, deadline.Token).ConfigureAwait(false);
                if (got<48 || !HasVideoHeader(head.AsSpan(0,got))) return null;
                var length = response.Content.Headers.ContentRange?.Length ?? response.Content.Headers.ContentLength;
                if (length is < 512000) return null;
                var size=await Mp4Probe.DimensionsAsync(client,response.RequestMessage?.RequestUri ?? new Uri(source.Url),
                    head.AsMemory(0,got),length,deadline.Token,response.Headers.ETag).ConfigureAwait(false);
                check=new(size?.Width??0, size?.Height??0, 0,
                    (int)stamp.ElapsedMilliseconds, size!=null, Bytes:length??0);
            }
            token.ThrowIfCancellationRequested();
            // Reject invalid measured durations before caching, just as before sharing.
            if(check.DurationSeconds>0) _=checked((int)Math.Round(check.DurationSeconds));
            var result=new Measurement(check,Environment.TickCount64+55_000);
            lock(_generationGate)
            {
                if(generation==_generation)
                {
                    if (_validated.Count>=256) _validated.Clear();
                    _validated[CacheKey(source,targetHeight)]=result;
                }
            }
            return result;
        }
        finally { _probeSlots.Release(); }
    }

    public static bool HasVideoHeader(ReadOnlySpan<byte> b) => b.Length >= 12 &&
        (b[4..8].SequenceEqual("ftyp"u8) && !b[8..12].StartsWith("M4A"u8) && !b[8..12].StartsWith("M4B"u8) &&
         !b[8..12].StartsWith("M4P"u8) || b.StartsWith((ReadOnlySpan<byte>)[0x1a, 0x45, 0xdf, 0xa3]) ||
         b.StartsWith("OggS"u8) || b.StartsWith("RIFF"u8) && b[8..12].SequenceEqual("AVI "u8));

    public void Forget(string url)
    {
        lock(_generationGate)
        {
            _generation++;
            foreach(var key in _validated.Keys) if(key.Url==url) _validated.TryRemove(key,out _);
            foreach (var entry in _cache)
                if (entry.Value.Films.Any(f=>f.Sources.Any(s=>s.Url==url))) _cache.TryRemove(entry.Key,out _);
        }
    }
    public void Reset()
    {
        lock(_generationGate)
        {
            _generation++;
            _cache.Clear();
            _validated.Clear();
        }
    }
}
