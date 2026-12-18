using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;
using static Togata.Providers.ProviderHttp;

namespace Togata.Providers;

/// <summary>Searches Internet Archive's Feature Films collection. No API key or credentials.</summary>
public sealed class OpenFilmProvider(HttpClient client)
{
    // These are search terms, not a local catalogue. A hit still needs public item and file metadata.
    private sealed record Alias(string English, int Year, params string[] Chinese);
    private static readonly Alias[] Aliases =
    [
        new("Street Angel", 1937, "马路天使", "馬路天使"),
        new("Princess Iron Fan", 1941, "铁扇公主", "鐵扇公主"),
        new("Spring in a Small Town", 1948, "小城之春"),
        new("Song at Midnight", 1937, "夜半歌声", "夜半歌聲"),
        new("The White-Haired Girl", 1950, "白毛女"),
        new("Crossroads", 1937, "十字街头", "十字街頭"),
        new("The Big Road", 1934, "大路"),
        new("This Life of Mine", 1950, "我这一辈子", "我這一輩子"),
        new("Song of the Fishermen", 1934, "渔光曲", "漁光曲"),
        new("Love and Duty", 1931, "恋爱与义务", "戀愛與義務"),
        new("Red Heroine", 1929, "红侠", "紅俠"),
        new("Night of the Living Dead", 1968, "活死人之夜", "活死人之夜1968"),
        new("Sherlock Jr", 1924, "福尔摩斯二世", "福爾摩斯二世", "小福尔摩斯"),
        new("The General", 1926, "将军号", "將軍號", "将军号火车"),
        new("His Girl Friday", 1940, "女友礼拜五", "女友禮拜五", "女友星期五"),
        new("Nosferatu", 1922, "诺斯费拉图", "諾斯費拉圖", "吸血鬼诺斯费拉图"),
        new("The Cabinet of Dr Caligari", 1920, "卡里加里博士的小屋", "卡里加里博士", "卡里加里博士的房间"),
        new("The Last Man on Earth", 1964, "地球最后一人", "地球上最后一个人"),
        new("House on Haunted Hill", 1959, "猛鬼屋", "鬼屋之夜"),
        new("Carnival of Souls", 1962, "灵魂狂欢节", "靈魂狂歡節"),
        new("The Little Shop of Horrors", 1960, "恐怖小店"),
        new("The Phantom of the Opera", 1925, "歌剧魅影", "歌劇魅影", "歌剧院魅影"),
        new("The Gold Rush", 1925, "淘金记", "淘金記"),
        new("The Kid", 1921, "寻子遇仙记", "尋子遇仙記"),
        new("The Lodger", 1927, "房客"),
        new("The 39 Steps", 1935, "三十九级台阶", "三十九级梯"),
        new("The Lady Vanishes", 1938, "贵妇失踪记", "失踪的女人"),
        new("Charade", 1963, "谜中谜", "謎中謎"),
        new("Detour", 1945, "绕道", "迂回"),
        new("D O A", 1950, "死亡漩涡"),
        new("The Stranger", 1946, "陌生人", "纳粹追凶"),
        new("Steamboat Bill Jr", 1928, "船长二世", "小比尔号汽船"),
        new("Safety Last", 1923, "安全至下", "最后安全"),
        new("The Lost World", 1925, "失落的世界"),
        new("The Most Dangerous Game", 1932, "最危险的游戏"),
        new("The Thief of Bagdad", 1924, "巴格达窃贼", "月宫宝盒"),
        new("Plan 9 from Outer Space", 1959, "外太空计划9", "外太空九号计划"),
        new("The Man Who Knew Too Much", 1934, "擒凶记", "知道太多的人"),
        new("A Star Is Born", 1937, "一个明星的诞生", "明星诞生"),
        new("The Brain That Wouldn't Die", 1962, "不死之脑"),
        new("The Birth of a Nation", 1915, "一个国家的诞生"),
        new("Battleship Potemkin", 1925, "战舰波将金号", "战舰波将金")
    ];

    private static readonly Regex Tokens = new(@"[^\p{L}\p{N}]+", RegexOptions.NonBacktracking);
    private static readonly Regex SafeId = new(@"^[A-Za-z0-9_-][A-Za-z0-9._-]{0,99}$");
    private static readonly Regex Part = new(@"(?:\b(?:part|disc|cd)|[_-](?:part|disc|cd))[\s_.-]*\d+|\d+of\d+",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static string Normalize(string value) => Tokens.Replace(value, " ").Trim().ToLowerInvariant();

    private static bool OpenLicense(string url) => WebUrl(url, out var uri) &&
        uri.IsDefaultPort && uri.Host is "creativecommons.org" or "www.creativecommons.org"
        && uri.Query.Length == 0 && uri.AbsolutePath.TrimEnd('/') is
            "/publicdomain/mark/1.0" or "/publicdomain/zero/1.0" or "/licenses/publicdomain";

    private static bool OpenLicense(JsonElement item)
    {
        var license = item.Field("licenseurl");
        return license.ValueKind == JsonValueKind.Array
            ? license.GetArrayLength() > 0 && license.Items().All(x => OpenLicense(x.ValueText()))
            : OpenLicense(license.ValueText());
    }

    private static bool Restricted(JsonElement obj) =>
        new[] { "private", "access-restricted-item", "is_dark", "is_restricted", "dark", "restricted" }
            .Any(name => obj.Text(name).ToLowerInvariant() is not ("" or "false" or "0" or "no"));

    public async Task<IReadOnlyList<ProviderFilm>> SearchAsync(string query, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (string.IsNullOrWhiteSpace(query) || query.Length > 120) return [];
        var term = Normalize(query);
        if (term.Length == 0) return [];
        var alias = Aliases.FirstOrDefault(x => x.Chinese.Contains(term) || Normalize(x.English) == term);
        var title = Normalize(alias?.English ?? term);
        var search = "collection:feature_films AND mediatype:movies AND title:(\"" + title +
            "\") AND licenseurl:(*publicdomain*) AND NOT access-restricted-item:true";
        var url = "https://archive.org/advancedsearch.php?q=" + Uri.EscapeDataString(search) +
            "&fl[]=identifier&fl[]=title&fl[]=year&fl[]=licenseurl&sort[]=downloads%20desc&rows=24&output=json";
        using var data = await ReadAsync(client, url, cancellationToken).ConfigureAwait(false);
        var docs = data.RootElement.Field("response").Field("docs");
        if (docs.ValueKind != JsonValueKind.Array) throw new InvalidDataException("开放电影搜索响应无效。");
        var choices = docs.Items()
            .Where(x => SafeId.IsMatch(x.Text("identifier")) && OpenLicense(x) &&
                        !IsPreview(x.Text("title")) && !Restricted(x))
            .Select(x => (Id: x.Text("identifier"), Title: Normalize(x.Text("title")), Year: YearOf(x.Text("year"))))
            .Where(x => alias is null || (x.Title.Contains(title, StringComparison.Ordinal) &&
                        (x.Year == 0 || Math.Abs(x.Year - alias.Year) <= 1)))
            .OrderByDescending(x => x.Title == title || (x.Year != 0 && x.Title == $"{title} {x.Year}"))
            .ThenByDescending(x => x.Title.StartsWith(title + " ", StringComparison.Ordinal))
            .DistinctBy(x => x.Id).Take(5).ToArray();

        // A broken item does not suppress the other copies. Never turn a cancelled search into empty results.
        var results = await Task.WhenAll(choices.Select(async candidate =>
        {
            try
            {
                using var item = await ReadAsync(client, "https://archive.org/metadata/" + candidate.Id,
                    cancellationToken).ConfigureAwait(false);
                return (Film: Parse(item.RootElement, candidate.Id, candidate.Year, alias), Error: (Exception?)null);
            }
            catch (Exception e) when (e is HttpRequestException or InvalidDataException or IOException or OperationCanceledException)
            {
                cancellationToken.ThrowIfCancellationRequested();
                return (Film: (ProviderFilm?)null, Error: (Exception?)e);
            }
        })).ConfigureAwait(false);
        cancellationToken.ThrowIfCancellationRequested();
        if (results.Length > 0 && results.All(x => x.Error != null))
            throw new HttpRequestException("开放电影的文件清单暂时不可用。", results[0].Error);
        return results.Select(x => x.Film).OfType<ProviderFilm>()
            .OrderByDescending(x => x.Sources[0].Height).ToArray();
    }

    private static ProviderFilm? Parse(JsonElement item, string id, int year, Alias? alias)
    {
        var meta = item.Field("metadata");
        var title = Clean(meta.Text("title"));
        if (meta.Text("identifier") != id || meta.Text("mediatype") != "movies" ||
            !OpenLicense(meta) || Restricted(item) || Restricted(meta) ||
            title.Length == 0 || IsPreview(title) || IsPreview(id) ||
            meta.Text("collection") != "feature_films" &&
            !meta.Field("collection").Items().Any(c => c.ValueText() == "feature_films")) return null;

        if (year == 0) year = YearOf(meta.Text("year") + " " + meta.Text("date") + " " + title);
        if (alias != null && (year > 0 && Math.Abs(alias.Year - year) > 1 ||
            !Normalize(title).Contains(Normalize(alias.English), StringComparison.Ordinal))) return null;

        var streams = new List<(ProviderStream Source, int Length)>();
        foreach (var file in item.Field("files").Items())
        {
            var name = file.Text("name");
            if (name.Length is 0 or > 512 || name.Contains('/') || name.Contains('\\') || name.Any(char.IsControl)
                || Restricted(file) || IsPreview(name) || Part.IsMatch(name)
                || !long.TryParse(file.Text("size"), out long size) || size <= 0
                || !double.TryParse(file.Text("length"), NumberStyles.Float, CultureInfo.InvariantCulture, out double duration)
                || !double.IsFinite(duration) || duration is < 2400 or > 28800) continue;
            var url = $"https://archive.org/download/{id}/{Uri.EscapeDataString(name)}";
            if (!MediaUrl(url, out var media)) continue;
            var format = Path.GetExtension(media.AbsolutePath).TrimStart('.').ToUpperInvariant();
            if (format is "M3U8" or "MPD") continue;
            int.TryParse(file.Text("height"), out int height);
            if (height is < 0 or > 16384) height = 0;
            var codec = file.Text("format").ToLowerInvariant() switch
            {
                "h.264" or "h.264 mpeg4" => "H.264",
                "h.265" or "hevc" => "HEVC",
                _ => ""
            };
            streams.Add((new ProviderStream
            {
                Url = url, Label = "Internet Archive · " + format,
                Height = height, Bytes = size, Codec = codec
            }, (int)Math.Round(duration)));
        }
        var sorted = streams.OrderByDescending(x => x.Source.Height)
            .ThenByDescending(x => x.Source.Url.EndsWith(".mp4", StringComparison.OrdinalIgnoreCase))
            .ThenBy(x => x.Source.Bytes).DistinctBy(x => x.Source.Height).Take(6).ToArray();
        if (sorted.Length == 0) return null;
        return new ProviderFilm
        {
            Id = "archive:" + id, Title = alias?.Chinese[0] ?? title, OriginalTitle = title,
            Website = "https://archive.org/details/" + id, Poster = "https://archive.org/services/img/" + id,
            Year = year == 0 ? alias?.Year ?? 0 : year, Director = Clean(meta.Text("director")),
            Description = Clean(meta.Text("description"), 1000),
            DurationSeconds = sorted[0].Length, Sources = sorted.Select(x => x.Source).ToArray()
        };
    }
}
