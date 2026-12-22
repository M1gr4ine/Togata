namespace Togata.Core;

/// <summary>A session-local shuffle. Recheck the live watchlist on every draw.</summary>
public sealed class WatchlistDraw
{
    private readonly HashSet<string> _seen = [];
    private string? _last;

    public (Film? Film, int Count) Next(Profile profile, int minutes, Func<Film, bool> eligible, Random random)
    {
        bool Fits(Film film)
        {
            if (minutes <= 0) return true;
            int left = Showtime.Left(film, profile);
            return left > 0 && left <= minutes * 60L;
        }

        var pool = profile.Watchlist.DistinctBy(f => f.Identity).Where(Fits).Where(eligible).ToList();
        int count = pool.Count;
        if (count == 0) return (null, 0);

        if (pool.TrueForAll(f => _seen.Contains(f.Identity)))
        {
            _seen.Clear();
            if (count > 1) pool.RemoveAll(f => f.Identity == _last);
        }
        else
        {
            pool.RemoveAll(f => _seen.Contains(f.Identity));
        }

        var next = pool[random.Next(pool.Count)];
        _seen.Add(next.Identity);
        _last = next.Identity;
        return (next, count);
    }
}
