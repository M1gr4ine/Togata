using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using static Togata.Providers.ProviderHttp;

namespace Togata.Providers;

/// <summary>For the user's own authorized MacCMS V10 JSON VOD endpoint.</summary>
public sealed partial class MacCmsProvider
{
    private readonly HttpClient _client;
    private readonly string _endpoint;
    private readonly string _scope;
    private readonly string _mode;
    private readonly Uri _baseUri;
    private static readonly Regex Blocked = new(
        @"付费|付費|收费|收費|试看|試看|会员|會員|点播券|购片|购买|購買|包月|VIP|paywall|premium|(?<![a-z])paid(?![a-z])|限免|成人|伦理|倫理|情色|色情|福利姬|里番|裏番|无码|無碼|三级|三級|十八禁|18\+|AV女优|AV女優|性爱|性愛|写真集|寫真集|(?<![a-z])(?:av|xxx|adult|porn|hentai)(?![a-z])",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly Regex NonMovie = new(
        @"连续剧|連續劇|电视剧|電視劇|剧集|劇集|综艺|綜藝|短剧|短劇|微短剧|韩剧|韓劇|日剧|日劇|美剧|美劇|国产剧|國產劇|台剧|台劇|港剧|港劇|泰剧|泰劇|英剧|英劇|海外剧|欧美剧|日韩剧|動漫劇|动漫剧|番剧|番劇|网剧|網劇|網絡劇|网络剧|漫剧|漫劇|动态漫|動態漫|動漫連載|动漫连载|AI漫|AI短片|有声书|有聲書|广播剧|廣播劇|剧情解读|劇情解讀|影視解說|影视解说|综艺秀|演唱会|真人秀|讲解|講解|速看|混剪|影评|影評|电影剪辑|短视频|连续集|第\s*[一二三四五六七八九十0-9]+\s*季|(?:全|更新至|共)\s*\d+\s*[集期话話]|[Ss]\d{1,2}[Ee]\d+");
    private static readonly Regex TitleSuffix = new(
        @"\s*[\[（(【]?\s*(?:国语版?|國語版?|粤语版?|粵語版?|原声版?|原聲版?|普通话版?|英语版?|日语版?|中字|中文字幕|高清|蓝光|正片|完整版|UHD|HD|BD|1080P|1440P|2160P|2K|4K|(?:19|20)\d\d(?=[\]）)】]))\s*[\]）)】]?\s*$",
        RegexOptions.CultureInvariant | RegexOptions.IgnoreCase, TimeSpan.FromMilliseconds(100));
    private static readonly Regex Episodes = new(
        @"第\s*[0-9一二三四五六七八九十]+\s*[集话話期]|^E(?:P)?\d+|^S\d+E\d+|^(?:上|下)(?:集|部|篇)$|^Part\s*\d+",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly Regex Quality = new(@"(?<!\d)(2160|1440|1080|720|576|540|480|360|240)[pPiI](?!\d)");
    private static readonly Regex ClaimedGrade = new(
        @"(?<!\d)(?:[248]\s*K|(?:4320|2160|1440|1080|720|576|540|480|360|240)[pi])(?!\d)|超高清|高清|蓝光|(?<![a-z])(?:UHD|FHD|HD|BD)(?![a-z])",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly Regex EarlyCopy = new(
        @"抢先版|搶先版|枪版|槍版|枪先版|抢鲜版|TC版|CAM版|TS版|(?<![a-z])(?:HD)?(?:TC|CAM)(?![a-z])",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

    public MacCmsProvider(HttpClient client, string endpoint)
    {
        ArgumentNullException.ThrowIfNull(client);
        if (string.IsNullOrWhiteSpace(endpoint) || !WebUrl(endpoint.Trim(), out var uri))
            throw new ArgumentException("请填写 HTTP 或 HTTPS 格式的开放 JSON 接口。", nameof(endpoint));
        _client = client;
        _baseUri = uri;
        var parts = uri.Query.TrimStart('?').Split('&', StringSplitOptions.RemoveEmptyEntries);
        _mode = parts.Select(part => part.ToLowerInvariant()).FirstOrDefault(p => p.StartsWith("ac=")) switch
        {
            "ac=videolist" => "videolist",
            "ac=list" => "list",
            _ => "detail"
        };
        var keep = parts
            .Where(part => Uri.UnescapeDataString(part.Split('=', 2)[0]).ToLowerInvariant()
                           is not ("ac" or "pg" or "wd" or "ids" or "t"));
        var query = string.Join('&', keep);
        _endpoint = uri.GetLeftPart(UriPartial.Path) + "?" + (query.Length > 0 ? query + "&" : "");
        _scope = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(_endpoint)))[..16];
    }

    public async Task<IReadOnlyList<ProviderFilm>> SearchAsync(string query, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (string.IsNullOrWhiteSpace(query) || query.Length > 120) return [];
        var rows = await ReadRowsAsync("pg=1&wd=" + Uri.EscapeDataString(query.Trim()), false, cancellationToken)
            .ConfigureAwait(false);
        return await ParseRowsAsync(rows,cancellationToken).ConfigureAwait(false);
    }

    public bool HasId(ProviderFilm film,int id) => film.Id==$"maccms:{_scope}:{id}";

    public async Task<IReadOnlyList<ProviderFilm>> LookupAsync(IEnumerable<int> ids,CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        var requested=ids.Where(i=>i>0).Distinct().Take(24)
            .Select(i=>i.ToString(CultureInfo.InvariantCulture)).ToHashSet(StringComparer.Ordinal);
        if(requested.Count==0) return [];
        var rows=await ReadRowsAsync("ids="+string.Join(',',requested),true,token).ConfigureAwait(false);
        return await ParseRowsAsync(rows.Where(r=>requested.Contains(r.Text("vod_id")) &&
            r.Text("vod_play_url").Length>0).ToArray(),token).ConfigureAwait(false);
    }

    private async Task<IReadOnlyList<ProviderFilm>> ParseRowsAsync(JsonElement[] rows,CancellationToken cancellationToken)
    {
        var results = new List<ProviderFilm>();
        var missing = new Dictionary<string, JsonElement>();
        foreach (var item in rows)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var id = item.Text("vod_id");
            if (!NumericId(id) || !Eligible(item)) continue;
            if (item.Text("vod_play_url").Length == 0) missing[id] = item;
            else if (Parse(item) is { } film) results.Add(film);
        }

        if (missing.Count > 0)
        {
            try
            {
                var extra = await ReadRowsAsync("ids=" + string.Join(',', missing.Keys), true, cancellationToken)
                    .ConfigureAwait(false);
                foreach (var item in extra)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    if (missing.TryGetValue(item.Text("vod_id"), out var brief) && Eligible(item)
                        && Parse(item, brief) is { } film) results.Add(film);
                }
            }
            catch (Exception e) when (e is InvalidDataException or HttpRequestException or IOException or OperationCanceledException)
            {
                cancellationToken.ThrowIfCancellationRequested();
                if (results.Count == 0) throw;
                // Keep playable rows when only the supplemental details endpoint fails.
            }
        }
        cancellationToken.ThrowIfCancellationRequested();
        return results.DistinctBy(x => x.Id).ToArray();
    }

    private static bool NumericId(string id) => id.Length is > 0 and <= 18 && id.All(char.IsAsciiDigit);

    private async Task<JsonElement[]> ReadRowsAsync(string query, bool details, CancellationToken token)
    {
        string[] modes = _mode == "videolist" ? ["videolist", "detail"] : ["detail", "videolist"];
        if (!details) modes = _mode == "list" ? ["list", .. modes] : [.. modes, "list"];
        for (int i = 0; i < modes.Length; i++)
        {
            var canRetry = i < modes.Length - 1;
            try
            {
                using var data = await ReadAsync(_client, _endpoint + "ac=" + modes[i] + "&" + query, token)
                    .ConfigureAwait(false);
                var root = data.RootElement;
                if (root.Text("code") is not ("1" or "200" or "") || root.Field("list").ValueKind != JsonValueKind.Array)
                {
                    var error = root.Text("msg");
                    if (canRetry && !Blocked.IsMatch(error) && Regex.IsMatch(error, @"不支持|未知操作|参数错误|unsupported|invalid action", RegexOptions.IgnoreCase))
                        continue;
                    throw new InvalidDataException("接口未返回 MacCMS V10 的 JSON 影片列表。");
                }
                var rows = root.Field("list").Items().Take(24).ToArray();
                if (details && canRetry && rows.All(row => row.Text("vod_play_url").Length == 0)) continue;
                return rows.Select(x => x.Clone()).ToArray();
            }
            catch (HttpRequestException e) when (canRetry && (int?)e.StatusCode is 400 or 404 or 405 or 422)
            {
                // Unsupported action only. Never retry access-denied responses or rate limits.
            }
        }
        return [];
    }

    private static bool Excluded(string text) => Blocked.IsMatch(text) || NonMovie.IsMatch(text) ||
        IsPreview(text) || Episodes.IsMatch(text);

    private static bool Eligible(JsonElement item)
    {
        if (item.Text("vod_name").Length is 0 or > 512 || item.Text("vod_play_url").Length > 131072 ||
            item.Text("vod_play_from").Length > 4096) return false;
        if (item.Text("vod_pwd_play").Length > 0 || item.Text("vod_pwd").Length > 0 ||
            item.Text("vod_status") == "0" || item.Text("vod_lock") == "1") return false;
        if (int.TryParse(item.Text("vod_total"), out var total) && total > 1) return false;
        if (item.Text("vod_points_play") is not ("" or "0") || item.Text("vod_points") is not ("" or "0"))
            return false;
        foreach (var flag in new[] { "vod_is_vip", "vod_vip", "is_vip", "vod_pay", "vod_is_pay", "vod_trysee", "vod_pwd_play", "vod_group_id", "vod_price","is_pay","pay" })
            if (item.Text(flag).ToLowerInvariant() is not ("" or "0" or "false" or "no")) return false;
        var free = item.Field("is_free");
        if (free.ValueKind is JsonValueKind.Array or JsonValueKind.Object ||
            free.ValueText().ToLowerInvariant() is not ("" or "1" or "true" or "yes" or "免费" or "免費"))
            return false;
        foreach (var field in new[] { "vod_name", "vod_sub", "type_name", "vod_class", "vod_remarks", "vod_tag", "vod_version", "vod_state" })
            if (!(field=="vod_name" && item.Text(field) is "爱的成人式" or "预告犯") &&
                (Excluded(item.Text(field)) || EarlyCopy.IsMatch(item.Text(field)))) return false;
        return !Excluded(item.Field("type").Text("type_name"));
    }

    private ProviderFilm? Parse(JsonElement item, JsonElement brief = default)
    {
        string Get(params string[] keys)
        {
            foreach (var key in keys)
                foreach (var value in new[] {item.Text(key), brief.Text(key)})
                    if (value.ToLowerInvariant() is not ("" or "未知" or "暂无" or "0" or "null" or "n/a")) return value;
            return "";
        }
        var raw = Clean(Get("vod_name"));
        var title = raw;
        for (var i = 0; i < 3; i++)
        {
            var next = TitleSuffix.Replace(title, "").Trim();
            if (next.Length < 2 || next == title) break;
            title = next;
        }
        var sources = Streams(item).DistinctBy(x => x.Url).OrderByDescending(x => x.Height).Take(12).ToArray();
        if (title.Length == 0 || sources.Length == 0) return null;
        var poster = Get("vod_pic", "vod_pic_thumb", "vod_pic_slide");
        if (poster.Length > 0 && Uri.TryCreate(_baseUri, poster, out var absolute)) poster = absolute.AbsoluteUri;
        var genres = Clean(Get("vod_class", "type_name")).Split([',', '，', '/', '、'],
            StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        var year = YearOf(Get("vod_year", "vod_pubdate"));
        if (year == 0) year = YearOf(raw[title.Length..]);
        if (year > 0 && title.Length > 5 && !char.IsDigit(title[^5])
            && title.EndsWith(year.ToString(CultureInfo.InvariantCulture), StringComparison.Ordinal))
            title = title[..^4].TrimEnd();
        return new ProviderFilm
        {
            Id = $"maccms:{_scope}:{item.Text("vod_id")}", Title = title,
            OriginalTitle = Clean(Get("vod_sub", "vod_original_title", "vod_alias")), Director = Clean(Get("vod_director")),
            Year = year, Genres = genres, Region = Clean(Get("vod_area"),60),
            Poster = WebUrl(poster, out var uri) ? uri.AbsoluteUri : "",
            DurationSeconds = Duration(Get("vod_duration")),
            Description = Clean(Get("vod_content", "vod_blurb"), 1000),
            Sources = sources
        };
    }

    private static int Duration(string text)
    {
        if (TimeSpan.TryParseExact(text, [@"h\:mm\:ss", @"hh\:mm\:ss"], CultureInfo.InvariantCulture, out var time))
            return (int)time.TotalSeconds;
        if (int.TryParse(Regex.Match(text, @"^\d{1,3}(?=\s*(?:分钟|分|min|$))").Value, out var minutes))
            return minutes * 60;
        return 0;
    }

    private static IEnumerable<ProviderStream> Streams(JsonElement item)
    {
        var lines = item.Text("vod_play_url").Split("$$$", 25, StringSplitOptions.None);
        var names = item.Text("vod_play_from").Split("$$$", 25, StringSplitOptions.None);
        for (int index = 0; index < Math.Min(lines.Length, 24); index++)
        {
            var name = index < names.Length ? Clean(names[index], 48) : "";
            if (Excluded(name) || EarlyCopy.IsMatch(name)) continue;
            if (name.Length == 0) name = $"线路 {index + 1}";
            var variants = lines[index].Split('#', 17, StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);
            if (variants.Length > 16) continue;
            for (int version=0;version<variants.Length;version++)
            {
                var pair=variants[version];
                if (pair.Length > 8704) continue;
                var split = pair.StartsWith("https://", StringComparison.OrdinalIgnoreCase)
                    || pair.StartsWith("http://", StringComparison.OrdinalIgnoreCase) ? -1 : pair.IndexOf('$');
                var label = split > 0 ? Clean(pair[..split], 48) : "";
                var address = pair[(split + 1)..].Trim();
                if (Excluded(label) || EarlyCopy.IsMatch(label) ||
                    (variants.Length > 1 && label.All(char.IsAsciiDigit)) ||
                    !MediaUrl(address, out var media) || Excluded(Uri.UnescapeDataString(media.AbsolutePath))) continue;
                // Use the site's claim only to order probes. The player shows measured
                // grades separately, including for lines branded "4K" that are 1080p.
                int.TryParse(Quality.Match(name+" "+label).Groups[1].Value, out int height);
                string line=ClaimedGrade.IsMatch(name) || name.Equals("m3u8",StringComparison.OrdinalIgnoreCase)
                    ? $"线路 {index+1}" : name;
                string edition=ClaimedGrade.Replace(label,"").Trim(' ','-','_','·','[',']','【','】','(',')','（','）');
                if (edition.Length==0 && variants.Length>1) edition=$"版本 {version+1}";
                var display = edition.Length > 0 && edition != line ? $"{line} · {edition}" : line;
                yield return new ProviderStream { Url = address, Label = display, Height = height };
            }
        }
    }
}
