namespace Togata.Core;

public static class Showtime
{
    public static int Left(Film film, Profile profile)
    {
        var progress = profile.Find(film);
        double duration = progress is { Duration: > 0 } ? progress.Duration : film.DurationSeconds;
        return duration <= 0 ? 0 : (int)Math.Clamp(Math.Ceiling(duration - (progress?.Resume ?? 0)), 1, 86400);
    }
}
