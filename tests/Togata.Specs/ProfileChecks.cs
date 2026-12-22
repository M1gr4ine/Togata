using Togata.Core;

internal static class ProfileChecks
{
    public static void Run(Action<bool, string> check)
    {
        var original = new Film { Id = "a", Title = "远山", Year = 2000, DurationSeconds = 6000 };
        var alias = original with { Id = "b" };
        var remake = original with { Id = "c", Year = 2024 };
        var profile = new Profile { Watchlist = [original] };
        check(profile.IsSaved(alias) && !profile.IsSaved(remake), "watchlist uses title and year across sources");

        profile.Watchlist[0] = remake;
        check(!profile.IsSaved(alias) && profile.IsSaved(remake), "watchlist replacement resets both lookup keys");
        profile.Toggle(remake);
        profile.Toggle(alias);
        check(profile.IsSaved(original) && !profile.IsSaved(remake), "watchlist lookup follows removals and additions");

        var first = new Progress(alias, 60, 6000, DateTimeOffset.UtcNow);
        var second = first with { Movie = remake, Position = 120 };
        var conflicting = remake with { Id = alias.Id };
        profile.History.AddRange([first, second]);
        check(profile.Find(conflicting) == first, "earlier ID wins over a later matching title");
        profile.History.Insert(0, second);
        check(profile.Find(conflicting) == second, "earlier title wins over a later matching ID");
        profile.History.RemoveAll(p => p.Movie == remake);
        check(profile.Find(remake) == null && profile.Find(original) == first, "history removal drops duplicate records");
        profile.History.Clear();
        profile.History.Add(second);
        check(profile.Find(original) == null && profile.Find(remake) == second, "history clear and refill at unchanged count");

        profile.Record(remake, 5900, 6000, false);
        var draw = new WatchlistDraw();
        var random = new Random(17);
        profile.Watchlist = [remake, original];
        check(draw.Next(profile, 2, _ => true, random) == (remake, 1), "only the in-progress title fits");
        profile.Record(remake, 6000, 6000, true);
        check(draw.Next(profile, 2, _ => true, random) == (null, 0), "completed title needs its full runtime again");
        check(draw.Next(profile, 100, f => f == original, random) == (original, 1),
            "a film exactly as long as the time limit remains eligible");
    }
}
