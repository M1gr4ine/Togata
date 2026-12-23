namespace Togata.App;

// The browser and player share the same two shortcuts and persisted keys.
internal static class AppearanceCatalog
{
    internal static string KeyAt(int index) => index switch
    {
        0 => "editorial",
        1 => "editorial-light",
        _ => throw new ArgumentOutOfRangeException(nameof(index))
    };

    internal static string TitleOf(string key) => key=="editorial-light" ? "电影刊物 · 浅色" : "电影刊物 · 深色";
}
