using System.Globalization;
using System.Net;
using System.Text;
using System.Text.RegularExpressions;

namespace Togata.Streaming;

// Rebuild plain-text cues. No source URLs, document headers, style blocks,
// regions, cue IDs, positioning or inline markup pass through to the decoder.
internal static class WebVtt
{
    private const int Limit = 2 * 1024 * 1024;
    private const long Wrap = 1L << 33;
    private static readonly Regex Stamp = new(@"^(?:([0-9]{2,3}):)?([0-5][0-9]):([0-5][0-9])\.([0-9]{3})$",
        RegexOptions.NonBacktracking);
    private static readonly Regex Markup = new(@"<[^>]*>|\{\\[^}]*\}", RegexOptions.NonBacktracking);
    private readonly record struct Cue(long Start, long End, string Text);
    private static InvalidDataException Invalid() => new("字幕格式或时间轴不受支持。");

    internal static async Task<byte[]> LoadAsync(Origin origin, Asset asset, Uri url, CancellationToken token)
    {
        var root = await origin.CaptionAsync(url, Limit, token).ConfigureAwait(false);
        long? pts = Transport.FirstVideoPts(asset.Prefix.Data);
        long duration = (long)Math.Round(asset.List.Duration * 1000);
        var cues = new HashSet<Cue>();
        if (root.Text.StartsWith("#EXTM3U", StringComparison.Ordinal))
        {
            if (root.Bytes > 256 * 1024 || asset.List.Lines.Contains("#EXT-X-DISCONTINUITY")) throw Invalid();
            var parts = Manifest.Parse(root.Url, Manifest.Lines(root.Text), captions: true);
            if (parts.Lines.Contains("#EXT-X-DISCONTINUITY") ||
                Math.Abs(parts.Duration - asset.List.Duration) > Math.Clamp(asset.List.Duration * .01, 2, 10))
                throw Invalid();
            int budget = Limit - root.Bytes;
            for (int i = 0; i < parts.Parts.Length; i++)
            {
                token.ThrowIfCancellationRequested();
                var part = await origin.CaptionAsync(parts.Parts[i], budget, token).ConfigureAwait(false);
                budget -= part.Bytes;
                long from = (long)Math.Round(parts.Starts[i] * 1000);
                long to = i + 1 < parts.Parts.Length ? (long)Math.Round(parts.Starts[i + 1] * 1000) : duration;
                Parse(part.Text, cues, pts, duration, from, to, token);
            }
        }
        else
        {
            // A standalone WebVTT file without a map uses the movie timeline.
            if (asset.List.Lines.Contains("#EXT-X-DISCONTINUITY")) pts = null;
            Parse(root.Text, cues, pts, duration, 0, duration, token, standalone: true);
        }
        if (cues.Count == 0) throw Invalid();
        var output = new StringBuilder("WEBVTT\n\n");
        foreach (var cue in cues.OrderBy(c => c.Start).ThenBy(c => c.End))
        {
            token.ThrowIfCancellationRequested();
            output.Append(Format(cue.Start)).Append(" --> ").Append(Format(cue.End))
                .Append('\n').Append(cue.Text).Append("\n\n");
            if (output.Length > Limit) throw Invalid();
        }
        string result = output.ToString();
        if (Encoding.UTF8.GetByteCount(result) > Limit) throw Invalid();
        return Encoding.UTF8.GetBytes(result);
    }

    private static long Milliseconds(string value)
    {
        var match = Stamp.Match(value);
        if (!match.Success) throw Invalid();
        int Field(int n) => match.Groups[n].Success ? int.Parse(match.Groups[n].Value, CultureInfo.InvariantCulture) : 0;
        return ((Field(1) * 60L + Field(2)) * 60 + Field(3)) * 1000 + Field(4);
    }

    private static string Format(long ms) => FormattableString.Invariant(
        $"{ms / 3600000:00}:{ms / 60000 % 60:00}:{ms / 1000 % 60:00}.{ms % 1000:000}");

    private static long Map(string header)
    {
        long? local = null, mpeg = null;
        foreach (string field in header.Split(','))
        {
            if (field.StartsWith("LOCAL:", StringComparison.Ordinal) && local == null)
                local = Milliseconds(field[6..]);
            else if (field.StartsWith("MPEGTS:", StringComparison.Ordinal) && mpeg == null &&
                long.TryParse(field.AsSpan(7), NumberStyles.None, CultureInfo.InvariantCulture, out long value) &&
                value is >= 0 and < Wrap) mpeg = value;
            else throw Invalid();
        }
        return (mpeg - local * 90) ?? throw Invalid();
    }

    private static void Parse(string text, HashSet<Cue> cues, long? pts, long duration, long from, long to,
        CancellationToken token, bool standalone = false)
    {
        text = text.ReplaceLineEndings("\n");
        if (text.Count(c => c == '\n') > 60000 || text.Contains('\0')) throw Invalid();
        string[] lines = text.Split('\n', StringSplitOptions.TrimEntries);
        if (lines.Any(l => l.Length > 4096) || !(lines[0] == "WEBVTT" ||
            lines[0].StartsWith("WEBVTT ", StringComparison.Ordinal) || lines[0].StartsWith("WEBVTT\t", StringComparison.Ordinal)))
            throw Invalid();

        int i = 1;
        long? map = null;
        const string prefix = "X-TIMESTAMP-MAP=";
        for (; i < lines.Length && lines[i].Length > 0; i++)
        {
            if (map != null || !lines[i].StartsWith(prefix, StringComparison.Ordinal)) throw Invalid();
            map = Map(lines[i][prefix.Length..]);
        }
        // RFC 8216 §3.5: a WebVTT segment without a map maps zero to PES zero.
        bool transportTime = !standalone || map != null;
        long offset = transportTime ? (map ?? 0) - (pts ?? throw Invalid()) : 0;
        while (i < lines.Length)
        {
            token.ThrowIfCancellationRequested();
            if (lines[i].Length == 0) { i++; continue; }
            int first = i;
            while (i < lines.Length && lines[i].Length > 0) i++;
            string line = lines[first];
            if (line is "NOTE" or "STYLE" or "REGION" || line.StartsWith("NOTE ", StringComparison.Ordinal) ||
                line.StartsWith("NOTE\t", StringComparison.Ordinal)) continue;
            if (!line.Contains("-->", StringComparison.Ordinal)) first++;
            if (first + 1 >= i) throw Invalid();
            string[] fields = lines[first].Split([' ', '\t'], 4, StringSplitOptions.RemoveEmptyEntries);
            if (fields.Length < 3 || fields[1] != "-->") throw Invalid();
            long raw = Milliseconds(fields[0]), length = Milliseconds(fields[2]) - raw;
            if (length <= 0 || length > duration + 1000) throw Invalid();
            // Choose the 33-bit PTS epoch nearest this segment. A cue carried
            // across a boundary keeps its full duration and is emitted once.
            long ticks = raw * 90 + offset;
            if (transportTime)
            {
                long anchor = to - from > Wrap / 180 ? raw : from;
                ticks -= (long)Math.Round((ticks - anchor * 90) / (double)Wrap) * Wrap;
            }
            long start = (long)Math.Round(ticks / 90d), end = start + length;
            if (start >= to + 100 || end <= from - 100 || start < -1000 || end > duration + 1000) throw Invalid();
            if (end <= 0 || start >= duration) continue;
            var body = new StringBuilder();
            for (int j = first + 1; j < i; j++)
            {
                // Decode before removing markup, including encoded ASS overrides.
                string clean = Markup.Replace(WebUtility.HtmlDecode(lines[j]), "").Trim();
                if (clean.Length == 0) continue;
                if (body.Length > 0) body.Append('\n');
                foreach (char c in clean)
                    body.Append(c switch
                    {
                        '<' => '＜', '>' => '＞', '{' => '｛', '}' => '｝', '\\' => '＼', '&' => '＆',
                        _ when char.IsControl(c) || char.GetUnicodeCategory(c) is UnicodeCategory.Format
                            or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator => ' ',
                        _ => c
                    });
                if (body.Length > 4096) throw Invalid();
            }
            if (body.Length > 0) cues.Add(new Cue(Math.Max(0, start), Math.Min(end, duration), body.ToString()));
            if (cues.Count > 20000) throw Invalid();
        }
    }
}
