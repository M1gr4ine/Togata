using System.Text;
using System.Text.RegularExpressions;
using MonoTorrent;
using MonoTorrent.BEncoding;

namespace Togata.Media;

internal sealed record Manifest(Torrent Torrent, string Video)
{
    public const int MaximumBytes = 8 << 20;
    private const int MaxFiles = 2048;
    private const int MaxPathParts = 32;
    private const long MaxFileBytes = 4L << 40;
    private const long MaxTotalBytes = 16L << 40;
    private static readonly string[] AllowedTrackers =
    [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce"
    ];
    private static readonly HashSet<string> MediaExtensions = new(StringComparer.OrdinalIgnoreCase)
    { ".mp4", ".m4v", ".mov", ".mkv", ".webm", ".avi", ".flv", ".ts", ".m2ts" };
    private static readonly HashSet<string> ExtraFolders = new(StringComparer.OrdinalIgnoreCase)
    { "sample", "samples", "trailer", "trailers", "extra", "extras", "featurettes", "预告", "預告", "花絮", "样片", "樣片" };
    private static readonly Regex UnsafeSuffix = new(@"\.(exe|scr|dll|sys|drv|ocx|cpl|pif|msi|msp|msix|appx|bat|cmd|ps1|psm1|psd1|vbs|vbe|js|jse|wsf|wsh|hta|lnk|sh|py|jar|reg|apk|iso|torrent)(\.|$)", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly Regex UnsafeDoubleExtension = new(@"\.(com|url|zip|rar|7z|tar|gz|dmg|img|cab|html|docm|xlsm)$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly Regex WebDomain = new(@"(?:^|[.\s])www\.[a-z0-9-]+\.com$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly Regex Excerpt = new(@"(^|[. _\-\[(])(sample|trailer|teaser|preview|featurette|样片|樣片|预告|預告|花絮)[\])]?$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly Regex Device = new(@"^(CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³]|CONIN\$|CONOUT\$)([.]|$)", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly UTF8Encoding StrictUtf8 = new(false, true);

    public static MagnetLink Magnet(string value, bool directory = false)
    {
        if (value.Length > 8192) throw new InvalidDataException("磁力链接太长。");
        var link = MagnetLink.Parse(value);
        var trackers = directory ? AllowedTrackers.ToList() : link.AnnounceUrls.Intersect(AllowedTrackers, StringComparer.OrdinalIgnoreCase).ToList();
        return new MagnetLink(link.InfoHashes, null, trackers);
    }

    public static Manifest Read(ReadOnlySpan<byte> bytes, MagnetLink? magnet)
    {
        if (bytes.Length is < 1 or > MaximumBytes || bytes[0] != 'd')
            throw new InvalidDataException("种子清单大小或编码异常。");
        int cursor = 0, tokens = 0;
        ValidateEncoding(bytes, ref cursor, ref tokens, 0);
        if (cursor != bytes.Length) throw new InvalidDataException("种子清单末尾有多余内容。");

        var top = BEncodedValue.Decode<BEncodedDictionary>(bytes);
        if (!top.TryGetValue("info", out var raw) || raw is not BEncodedDictionary info)
            throw new InvalidDataException("种子缺少文件清单。");
        var excluded = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        ValidateLayout(info, excluded);

        var original = Torrent.Load(bytes);
        if (original.IsPrivate) throw new InvalidDataException("不支持私有种子。");
        var clean = new BEncodedDictionary { ["info"] = info };
        if (top.TryGetValue("piece layers", out var layers)) clean["piece layers"] = layers;
        if (magnet?.AnnounceUrls is { Count: > 0 } trackers)
        {
            clean["announce"] = new BEncodedString(trackers[0]);
            var tiers = new BEncodedList();
            foreach (string tracker in trackers) tiers.Add(new BEncodedList { new BEncodedString(tracker) });
            clean["announce-list"] = tiers;
        }
        var torrent = Torrent.Load(clean);
        if (!torrent.InfoHashes.Equals(original.InfoHashes) ||
            magnet is not null && !SameIdentity(magnet.InfoHashes, torrent.InfoHashes))
            throw new InvalidDataException("种子与磁力链接标识不一致。");

        Segment(torrent.Name);
        var paths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var folders = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (torrent.Files.Count is < 1 or > MaxFiles) throw new InvalidDataException("种子文件数量异常。");
        var videos = new List<ITorrentFile>();
        foreach (var file in torrent.Files)
        {
            string[] parts = file.Path.Split('/', '\\');
            if (parts.Length > MaxPathParts) throw new InvalidDataException("种子文件路径太深。");
            foreach (string part in parts) Segment(part);
            string path = string.Join('/', parts);
            AddPath(paths, folders, path);
            if (file is not TorrentFile entry || (entry.Attributes & TorrentFileAttributes.Symlink) != 0)
                throw new InvalidDataException("种子含链接或特殊文件。");
            string name = parts[^1];
            string stem = Path.GetFileNameWithoutExtension(name);
            if (file.Length >= 12 && MediaExtensions.Contains(Path.GetExtension(name)) && !excluded.Contains(path) &&
                !UnsafeSuffix.IsMatch(stem) && (!UnsafeDoubleExtension.IsMatch(stem) || WebDomain.IsMatch(stem)) &&
                !Excerpt.IsMatch(stem) && !parts.SkipLast(1).Any(ExtraFolders.Contains)) videos.Add(file);
        }
        if (videos.Count == 0) throw new InvalidDataException("种子没有可播放的正片。");
        var largest = videos.OrderByDescending(file => file.Length).Take(2).ToArray();
        if (largest.Length == 2 && largest[0].Length == largest[1].Length)
            throw new InvalidDataException("多个正片一样大，无法唯一选择。");
        return new(torrent, largest[0].Path);
    }

    private static bool SameIdentity(InfoHashes expected, InfoHashes actual) =>
        (expected.V1 is null || expected.V1.Equals(actual.V1)) &&
        (expected.V2 is null || expected.V2.Equals(actual.V2));

    private static void AddPath(HashSet<string> files, HashSet<string> directories, string path)
    {
        if (!files.Add(path) || directories.Contains(path)) throw new InvalidDataException("种子路径重复或碰撞。");
        for (int i = path.IndexOf('/'); i >= 0; i = path.IndexOf('/', i + 1))
        {
            string parent = path[..i];
            if (files.Contains(parent)) throw new InvalidDataException("种子目录与文件同名。");
            directories.Add(parent);
        }
    }

    private static void ValidateLayout(BEncodedDictionary info, HashSet<string> excluded)
    {
        string name = DecodeText(info["name"]);
        string alternate = info.TryGetValue("name.utf-8", out var unicode) ? DecodeText(unicode) : name;
        Segment(name);
        Segment(alternate);
        long pieceBytes = Number(info, "piece length");
        bool v2 = info.TryGetValue("file tree", out var tree);
        if (pieceBytes is < 1 or > (64 << 20) || v2 && (pieceBytes < 16384 || !System.Numerics.BitOperations.IsPow2(pieceBytes)))
            throw new InvalidDataException("种子分片大小异常。");
        if (info.TryGetValue("private", out var privacy) && privacy is not BEncodedNumber { Number: 0 })
            throw new InvalidDataException("不支持私有种子。");

        long v1Bytes = 0;
        var v1Paths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var alternativePaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var v1Folders = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var alternativeFolders = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (info.TryGetValue("files", out var listing))
        {
            if (listing is not BEncodedList files || files.Count is < 1 or > MaxFiles || info.ContainsKey("length"))
                throw new InvalidDataException("种子文件数量或布局异常。");
            foreach (var item in files)
            {
                var file = RequireDictionary(item);
                string path = DecodePath(file["path"]);
                string preferred = file.TryGetValue("path.utf-8", out var pathUtf8) ? DecodePath(pathUtf8) : path;
                AddPath(v1Paths, v1Folders, path);
                AddPath(alternativePaths, alternativeFolders, preferred);
                v1Bytes += Size(file, excluded, path, preferred);
                if (v1Bytes > MaxTotalBytes) throw new InvalidDataException("种子总容量超限。");
            }
        }
        else if (!v2 || info.ContainsKey("length")) v1Bytes = Size(info, excluded, name, alternate);

        if (v1Bytes > 0 || info.ContainsKey("pieces") || !v2)
        {
            long pieceCount = (v1Bytes + pieceBytes - 1) / pieceBytes;
            if (pieceCount == 0 || !info.TryGetValue("pieces", out var hashes) || hashes is not BEncodedString pieces || pieces.Span.Length != pieceCount * 20)
                throw new InvalidDataException("分片表与文件大小不一致。");
        }
        if (v2)
        {
            if (Number(info, "meta version") != 2) throw new InvalidDataException("BT 文件树版本异常。");
            var paths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var folders = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            long v2Bytes = 0;
            WalkTree(RequireDictionary(tree!), [], paths, folders, excluded, ref v2Bytes);
            if (paths.Count == 0 || v2Bytes == 0) throw new InvalidDataException("BT 文件树为空。");
        }
    }

    private static void WalkTree(BEncodedDictionary tree, List<string> parts, HashSet<string> files,
        HashSet<string> folders, HashSet<string> excluded, ref long total)
    {
        if (parts.Count > MaxPathParts) throw new InvalidDataException("种子文件树太深。");
        foreach (var (key, value) in tree)
        {
            string name = DecodeText(key);
            var child = RequireDictionary(value);
            if (name.Length == 0)
            {
                if (parts.Count == 0 || tree.Count != 1 || files.Count == MaxFiles)
                    throw new InvalidDataException("种子文件树布局异常。");
                string path = string.Join('/', parts);
                AddPath(files, folders, path);
                total += Size(child, excluded, path, path);
                if (total > MaxTotalBytes) throw new InvalidDataException("种子总容量超限。");
            }
            else
            {
                Segment(name);
                parts.Add(name);
                WalkTree(child, parts, files, folders, excluded, ref total);
                parts.RemoveAt(parts.Count - 1);
            }
        }
    }

    private static long Size(BEncodedDictionary file, HashSet<string> excluded, string name, string alternate)
    {
        long length = Number(file, "length");
        string flags = file.TryGetValue("attr", out var raw) ? DecodeText(raw) : "";
        if (length is < 0 or > MaxFileBytes || flags.Contains('l') || file.ContainsKey("symlink path"))
            throw new InvalidDataException("种子含非法大小或链接文件。");
        if (flags.Contains('x') || flags.Contains('p'))
        {
            excluded.Add(name);
            excluded.Add(alternate);
        }
        return length;
    }

    private static long Number(BEncodedDictionary dict, string key) =>
        dict.TryGetValue(key, out var value) && value is BEncodedNumber number ? number.Number :
            throw new InvalidDataException("种子缺少有效的大小字段。");

    private static BEncodedDictionary RequireDictionary(BEncodedValue value) => value as BEncodedDictionary ??
        throw new InvalidDataException("种子文件条目异常。");

    private static string DecodeText(BEncodedValue value) => value is BEncodedString text ? StrictUtf8.GetString(text.Span) :
        throw new InvalidDataException("种子的文件名不是有效字符串。");

    private static string DecodePath(BEncodedValue value)
    {
        if (value is not BEncodedList parts || parts.Count is < 1 or > MaxPathParts)
            throw new InvalidDataException("种子路径布局异常。");
        string[] names = parts.Select(DecodeText).ToArray();
        foreach (string name in names) Segment(name);
        return string.Join('/', names);
    }

    private static void Segment(string name)
    {
        if (name.Length is < 1 or > 240 || name.EndsWith('.') || name.EndsWith(' ') ||
            name.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0 || Device.IsMatch(name))
            throw new InvalidDataException("种子含不安全的 Windows 路径。");
    }

    // Bound structure before handing bytes from untrusted peers to a recursive parser.
    private static void ValidateEncoding(ReadOnlySpan<byte> data, ref int cursor, ref int tokens, int depth)
    {
        if (depth > MaxPathParts + 6 || ++tokens > 200_000 || cursor >= data.Length)
            throw new InvalidDataException("种子编码超出限制。");
        byte marker = data[cursor];
        if (marker is (byte)'d' or (byte)'l')
        {
            cursor++;
            HashSet<string>? keys = marker == 'd' ? new(StringComparer.Ordinal) : null;
            while (cursor < data.Length && data[cursor] != 'e')
            {
                if (keys is not null)
                {
                    var key = ConsumeString(data, ref cursor);
                    if (key.Length > 1024 || !keys.Add(Encoding.Latin1.GetString(key)))
                        throw new InvalidDataException("种子字典键异常或重复。");
                }
                ValidateEncoding(data, ref cursor, ref tokens, depth + 1);
            }
            if (cursor >= data.Length) throw new InvalidDataException("种子编码提前结束。");
            cursor++;
        }
        else if (marker == 'i')
        {
            int start = ++cursor;
            int size = Math.Min(21, data.Length - cursor);
            int length = data.Slice(cursor, size).IndexOf((byte)'e');
            if (length < 1 || !System.Buffers.Text.Utf8Parser.TryParse(data.Slice(start, length), out long _, out int consumed) || consumed != length)
                throw new InvalidDataException("种子的整数编码异常。");
            cursor += length + 1;
        }
        else ConsumeString(data, ref cursor);
    }

    private static ReadOnlySpan<byte> ConsumeString(ReadOnlySpan<byte> data, ref int cursor)
    {
        int colon = data.Slice(cursor, Math.Min(9, data.Length - cursor)).IndexOf((byte)':');
        if (colon < 1 || data[cursor] is < (byte)'0' or > (byte)'9' ||
            !System.Buffers.Text.Utf8Parser.TryParse(data.Slice(cursor, colon), out int size, out int consumed) ||
            colon != consumed || size > data.Length - cursor - colon - 1)
            throw new InvalidDataException("种子的字符串编码异常。");
        cursor += colon + 1;
        var result = data.Slice(cursor, size);
        cursor += size;
        return result;
    }
}
