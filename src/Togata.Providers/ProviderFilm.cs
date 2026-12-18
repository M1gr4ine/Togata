namespace Togata.Providers;

public sealed record ProviderFilm
{
    public string Id { get; init; } = "";
    public string Title { get; init; } = "";
    public string OriginalTitle { get; init; } = "";
    public string Director { get; init; } = "";
    public string Region { get; init; } = "";
    public string Description { get; init; } = "";
    public string Poster { get; init; } = "";
    public string Website { get; init; } = "";
    public int Year { get; init; }
    public int DurationSeconds { get; init; }
    public string[] Genres { get; init; } = [];
    public IReadOnlyList<ProviderStream> Sources { get; init; } = [];
}

public sealed record ProviderStream
{
    public string Url { get; init; } = "";
    public string Label { get; init; } = "";
    public string Codec { get; init; } = "";
    public int Height { get; init; }
    public long Bytes { get; init; }
}
