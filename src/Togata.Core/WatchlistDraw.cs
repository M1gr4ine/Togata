namespace Togata.Core;

/// <summary>A session-local shuffle. Recheck the live watchlist on every draw.</summary>
public sealed class WatchlistDraw
{
    private readonly HashSet<string> _seen = [];
    private string? _last;

    public (Film? Film,int Count) Next(Profile profile,int minutes,Func<Film,bool> eligible,Random random)
    {
        bool Fits(Film f)
        {
            if(minutes<=0)return true;
            var left=Showtime.Left(f,profile);
            return left>0 && left<=minutes*60L;
        }
        var pool=profile.Watchlist.DistinctBy(f=>f.Identity).Where(Fits).Where(eligible).ToArray();
        if(pool.Length==0)return (null,0);

        var fresh=pool.Where(f=>!_seen.Contains(f.Identity)).ToArray();
        if(fresh.Length==0)
        {
            _seen.Clear();
            fresh=pool.Length==1?pool:pool.Where(f=>f.Identity!=_last).ToArray();
        }
        var next=fresh[random.Next(fresh.Length)];
        _seen.Add(next.Identity);
        _last=next.Identity;
        return (next,pool.Length);
    }
}
