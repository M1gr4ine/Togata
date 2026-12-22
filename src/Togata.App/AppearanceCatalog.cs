namespace Togata.App;

// Shortcut order is stable across the browser and the video surface.
internal static class AppearanceCatalog
{
    private static readonly (string Key, string Title)[] Themes =
    [
        ("editorial","电影刊物"), ("material","Material 3"), ("dusk","暮光放映厅"),
        ("poster","短片海报展"), ("weekend","周末片单")
    ];

    internal static string KeyAt(int index) => Themes[index].Key;
    internal static string TitleOf(string key) =>
        Themes.FirstOrDefault(t=>t.Key==key).Title ?? Themes[0].Title;
}
