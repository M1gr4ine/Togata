using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace Togata.Streaming;

internal sealed record Playlist(Uri[] Parts, string[] Lines, double Duration, long Sequence, int Target,
    double[] Starts)
{
    internal int SegmentAt(double seconds)
    {
        int i = Array.BinarySearch(Starts, seconds);
        return i >= 0 ? i : ~i - 1;
    }

    // Only emit numeric data and locally generated URLs. Never pass through a remote tag.
    internal string Render()
    {
        var text = new StringBuilder("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-PLAYLIST-TYPE:VOD\n");
        text.AppendLine($"#EXT-X-TARGETDURATION:{Target}");
        text.AppendLine($"#EXT-X-MEDIA-SEQUENCE:{Sequence}");
        foreach (string line in Lines) text.AppendLine(line);
        return text.AppendLine("#EXT-X-ENDLIST").ToString();
    }
}

internal sealed record Asset(Playlist List, Sample Prefix, HlsInfo Info, CaptionSource[]? Subtitles = null);
internal sealed record Variant(Uri Url, int Width, int Height, long Bandwidth, string? CaptionGroup = null);

/// A caption ID belongs to the current HlsStream. Network locations are never public.
public sealed record HlsCaption(int Id, string Language, string Name, bool IsCc, bool Forced, bool IsDefault);
internal sealed record CaptionSource(string Group, Uri Url, HlsCaption Info);

internal static class Manifest
{
    private static readonly CultureInfo Inv = CultureInfo.InvariantCulture;
    private static readonly Regex Attributes = new(
        """(?:^|,)([A-Z0-9-]+)=("[^"]*"|[^,"]+)""", RegexOptions.NonBacktracking);

    internal static async Task<Asset> CheckAsync(Origin origin, string url, CancellationToken token)
    {
        long start = Environment.TickCount64;
        var root = await origin.ManifestAsync(Origin.Resolve(url), token).ConfigureAwait(false);
        string[] lines = Lines(root.Text);
        bool master = lines.Any(x => x.StartsWith("#EXT-X-STREAM-INF:", StringComparison.Ordinal));
        List<CaptionSource>? tracks = null;
        Variant[] variants = master ? Variants(root.Url, lines, out tracks) : [new Variant(root.Url, 0, 0, 0)];
        Exception? last = null;
        foreach (var variant in variants.Take(4))
        {
            token.ThrowIfCancellationRequested();
            try
            {
                var media = master ? await origin.ManifestAsync(variant.Url, token).ConfigureAwait(false) : root;
                var list = Parse(media.Url, master ? Lines(media.Text) : lines);
                var prefix = await origin.ProbeAsync(list.Parts[0], token).ConfigureAwait(false);
                var size = Transport.Dimensions(prefix.Data) ?? (variant.Width, variant.Height);
                return new Asset(list, prefix, new HlsInfo(size.Item1, size.Item2, list.Duration,
                    (int)(Environment.TickCount64 - start)), variant.CaptionGroup is not { } group ? null :
                    tracks?.Where(t => t.Group == group).Select((t, i) => t with { Info = t.Info with { Id = i } }).ToArray());
            }
            catch (Exception ex) when (ex is IOException or InvalidDataException or HttpRequestException)
            {
                last = ex;
            }
        }
        throw last ?? new InvalidDataException("未找到可播的 HLS 视频轨。");
    }

    internal static string[] Lines(string text)
    {
        if (text.Count(c => c == '\n') > 20000) throw new InvalidDataException("播放清单行数超限。");
        string[] lines = text.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        if (lines.Length == 0 || lines[0] != "#EXTM3U" || lines.Any(x => x.Length > 8192 || x.Any(char.IsControl)))
            throw new InvalidDataException("无效的 HLS 播放清单。");
        return lines;
    }

    private static Variant[] Variants(Uri basis, string[] lines, out List<CaptionSource>? tracks)
    {
        tracks = null;
        int declarations = 0;
        var choices = new List<Variant>();
        for (int i = 1; i < lines.Length; i++)
        {
            var line = lines[i];
            if (Ignore(line)) continue;
            if (line.StartsWith("#EXT-X-MEDIA:", StringComparison.Ordinal))
            {
                if (++declarations > 128) throw new InvalidDataException("轨道声明过多。");
                if (Rendition(basis, line[13..]) is { } track)
                {
                    tracks ??= [];
                    if (!tracks.Any(x => x.Group == track.Group && (x.Info.Name == track.Info.Name || x.Url == track.Url)))
                        tracks.Add(track);
                }
                continue;
            }
            if (!line.StartsWith("#EXT-X-STREAM-INF:", StringComparison.Ordinal)
                || ++i >= lines.Length || lines[i].StartsWith('#') || choices.Count >= 32)
                throw new InvalidDataException("主清单含不支持的引用或加密轨道。");
            var url = Origin.Resolve(lines[i], basis);
            int w = 0, h = 0;
            long bandwidth = 0;
            bool external = false;
            string? group = null;
            foreach (Match match in Attributes.Matches(line[18..]))
            {
                string key = match.Groups[1].Value, value = match.Groups[2].Value;
                if (key == "RESOLUTION")
                {
                    var dims = value.Split('x');
                    if (dims.Length != 2 || !int.TryParse(dims[0], out w) || !int.TryParse(dims[1], out h)
                        || w is < 1 or > 16384 || h is < 1 or > 16384)
                        throw new InvalidDataException("无效的分辨率。");
                }
                else if (key == "BANDWIDTH") long.TryParse(value, out bandwidth);
                else if (key == "SUBTITLES") group = Quoted(value);
                else if (key is "AUDIO" or "VIDEO" or "URI") external = true;
            }
            if (!external) choices.Add(new Variant(url, w, h, bandwidth, group));
        }
        return choices.OrderByDescending(c => c.Width * c.Height).ThenByDescending(c => c.Bandwidth).ToArray();
    }

    private static string? Quoted(string? field) =>
        field is { Length: >= 3 } && field[0] == '"' && field[^1] == '"' ? field[1..^1] : null;

    private static CaptionSource? Rendition(Uri basis, string line)
    {
        var attrs = new Dictionary<string, string>(StringComparer.Ordinal);
        int at = 0;
        foreach (Match match in Attributes.Matches(line))
        {
            if (match.Index != at || !attrs.TryAdd(match.Groups[1].Value, match.Groups[2].Value))
                throw new InvalidDataException("轨道声明残缺或重复。");
            at += match.Length;
        }
        if (at != line.Length || !attrs.TryGetValue("TYPE", out var type) || type is not ("SUBTITLES" or "CLOSED-CAPTIONS"))
            throw new InvalidDataException("不支持独立音频或视频轨。");
        string? Value(string key) => Quoted(attrs.GetValueOrDefault(key));
        string? group = Value("GROUP-ID"), name = Value("NAME");
        if (type == "CLOSED-CAPTIONS")
        {
            // In-band 608/708 is carried by the original TS. Forward no tag or URI.
            if (group == null || name == null || attrs.Keys.Any(k => k is not ("TYPE" or "GROUP-ID" or "NAME"
                or "INSTREAM-ID" or "LANGUAGE" or "ASSOC-LANGUAGE" or "DEFAULT" or "AUTOSELECT" or "CHARACTERISTICS")) ||
                !Regex.IsMatch(Value("INSTREAM-ID") ?? "", @"^(?:CC[1-4]|SERVICE(?:[1-9]|[1-5][0-9]|6[0-3]))$",
                    RegexOptions.NonBacktracking))
                throw new InvalidDataException("内嵌 CC 声明不合法。");
            return null;
        }

        // An unusable optional subtitle declaration must never become a network
        // request, nor should it remove an otherwise playable video rendition.
        string language = Value("LANGUAGE") ?? "";
        if (group is not { Length: <= 128 } || string.IsNullOrWhiteSpace(name) || name.Length > 128 || name.Contains("://") ||
            name.Any(c => c is '<' or '>' or '{' or '}' or '\\' || char.GetUnicodeCategory(c) is
                UnicodeCategory.Format or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator) ||
            language.Length > 48 || language.Any(c => !char.IsAsciiLetterOrDigit(c) && c is not ('-' or '_')) ||
            attrs.Keys.Any(k => k is not ("TYPE" or "GROUP-ID" or "NAME" or "URI" or "LANGUAGE"
                or "ASSOC-LANGUAGE" or "DEFAULT" or "AUTOSELECT" or "FORCED" or "CHARACTERISTICS")) ||
            attrs.Any(pair => (pair.Key is "DEFAULT" or "AUTOSELECT" or "FORCED") && pair.Value is not ("YES" or "NO")) ||
            Value("URI") is not { } uri) return null;
        Uri url;
        try { url = Origin.Resolve(uri, basis); }
        catch (Exception e) when (e is InvalidDataException or FormatException or ArgumentException) { return null; }
        bool cc = Value("CHARACTERISTICS")?.Split(',').Any(x => x.Trim() is
            "public.accessibility.describes-music-and-sound" or "public.accessibility.transcribes-spoken-dialog") == true ||
            Regex.IsMatch(name, @"(?:^|[^a-z0-9])(?:cc|sdh)(?:[^a-z0-9]|$)|听障|聽障|closed captions?|hearing impaired",
                RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.NonBacktracking);
        return new CaptionSource(group, url, new HlsCaption(-1, language, name.Trim(), cc,
            attrs.GetValueOrDefault("FORCED") == "YES", attrs.GetValueOrDefault("DEFAULT") == "YES"));
    }

    private static bool Ignore(string line) => line.StartsWith('#') && !line.StartsWith("#EXT", StringComparison.Ordinal)
        || line == "#EXT-X-INDEPENDENT-SEGMENTS" || line.StartsWith("#EXT-X-VERSION:", StringComparison.Ordinal);

    internal static Playlist Parse(Uri basis, string[] lines, bool captions = false)
    {
        int maxSeconds = captions ? 86400 : 180;
        int maxParts = captions ? 64 : 6000;
        var parts = new List<Uri>();
        var starts = new List<double>();
        var output = new List<string>();
        long sequence = 0, urlBudget = 0;
        int declared = 0;
        double duration = 0, longest = 0, pending = 0;
        bool closed = false;
        foreach (string line in lines.Skip(1))
        {
            if (Ignore(line)) continue;
            if (closed) throw new InvalidDataException("清单结束后含有数据。");
            if (!line.StartsWith('#'))
            {
                if (pending <= 0 || parts.Count >= maxParts) throw new InvalidDataException("分片缺少时长或数量超限。");
                var uri = Origin.Resolve(line, basis);
                if ((urlBudget += uri.AbsoluteUri.Length) > 1024 * 1024) throw new InvalidDataException("分片链接总长超限。");
                output.Add($"#EXTINF:{pending.ToString("0.#########", Inv)},");
                output.Add($"{parts.Count}.ts");
                parts.Add(uri);
                starts.Add(duration);
                duration += pending;
                longest = Math.Max(longest, pending);
                pending = 0;
                continue;
            }
            if (line == "#EXT-X-PLAYLIST-TYPE:VOD") continue;
            // An explicit reset declares clear segments. No URI or other attributes are accepted.
            if (line == "#EXT-X-KEY:METHOD=NONE") continue;
            if (line == "#EXT-X-ENDLIST") { closed = true; continue; }
            if (line == "#EXT-X-DISCONTINUITY") { output.Add(line); continue; }
            if (line.StartsWith("#EXT-X-PROGRAM-DATE-TIME:", StringComparison.Ordinal)) continue;
            int colon = line.IndexOf(':');
            var value = line[(colon + 1)..];
            switch (colon < 0 ? line : line[..colon])
            {
                case "#EXT-X-TARGETDURATION" when int.TryParse(value, out declared) && declared > 0 && declared <= maxSeconds:
                    break;
                case "#EXT-X-MEDIA-SEQUENCE" when long.TryParse(value, out sequence) && sequence is >= 0 and < 1L << 52:
                    break;
                case "#EXTINF" when pending == 0 && double.TryParse(value.Split(',', 2)[0],
                        NumberStyles.AllowDecimalPoint, Inv, out pending) && pending >= 0.001 && pending <= maxSeconds:
                    break;
                default:
                    throw new InvalidDataException("仅支持未加密、独立 TS 分片的点播清单。");
            }
        }
        if (!closed || pending != 0 || parts.Count == 0 || duration > 86400)
            throw new InvalidDataException("清单并非完整的有限时长点播。");
        return new Playlist(parts.ToArray(), output.ToArray(), duration, sequence,
            Math.Max(declared, (int)Math.Ceiling(longest)), starts.ToArray());
    }
}
