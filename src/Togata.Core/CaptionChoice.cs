using System.Text.RegularExpressions;

namespace Togata.Core;

public static class CaptionChoice
{
    // ISO 639 / BCP 47 language tags and fan-sub labels. Don't match "cc" in
    // "accent" or "chi" in "children". A script marker beats a region hint.
    public static int Rank(string language, string title)
    {
        var text = (Display.Limit(language,64) + " " + Display.Limit(title,512)).ToLowerInvariant();
        var tokens = Regex.Split(text, "[^a-z0-9]+");
        bool Has(params ReadOnlySpan<string> terms)
        {
            foreach (var term in terms)
                if (tokens.Contains(term)) return true;
            return false;
        }
        bool Mentions(params ReadOnlySpan<string> words)
        {
            foreach (var word in words)
                if (text.Contains(word, StringComparison.Ordinal)) return true;
            return false;
        }

        bool chinese = Has("zh","zho","chi","cmn","yue","chinese","mandarin","cantonese","cn")
            || Mentions("中文","华语","華語","国语","國語","粤语","粵語","中英","英中","中字","汉语","漢語");
        bool simple = Has("hans","chs","zhs","zhcn","zhhans","gb2312","gbk") || chinese && Has("simplified")
            || Mentions("简体","簡體","简中","簡中","中简","中簡","简英","簡英","英简","英簡") || title.Trim()=="简";
        bool traditional = Has("hant","cht","zht","zhtw","zhhk","zhhant","big5") || chinese && Has("traditional")
            || Mentions("繁体","繁體","繁中","中繁","繁英","英繁","正體","正体") || title.Trim()=="繁";
        bool cc = Has("cc","sdh","cc1","cc2","cc3","cc4","eia608","eia708")
            || Mentions("closed caption","closed-caption","closedcaption","eia_608","eia_708","hearing impaired","hearing-impaired","hearing_impaired","听障","聽障","无障碍","無障礙");
        int rank = simple ? 400 : traditional ? 300 :
            chinese && Has("cn","sg") ? 400 :
            chinese && (Has("tw","hk","mo","yue","cantonese","taiwan") || Mentions("香港","台灣","台湾","臺灣","粤语","粵語")) ? 300 :
            chinese ? 350 : cc ? 200 : 0;
        if (rank==0) return 0;
        // A signs-only track should not displace full dialogue captions.
        bool partial = Has("forced","signs") || Mentions("仅标识","強制","强制","仅特效");
        return rank + (cc ? 1 : 0) - (partial ? 175 : 0);
    }

    public static bool English(Subtitle file)
    {
        var hint=Display.Limit(file.Language+" "+file.Label,512);
        if (Rank(file.Language,file.Label)>=300 || Regex.IsMatch(hint,@"(?i)\b(songs?|forced|signs?|commentary)\b|仅特效|歌曲|解说"))
            return false;
        return Regex.IsMatch(hint,@"(?i)(?:^|[^a-z])(?:en|eng|english)(?:$|[^a-z])|英文|英语");
    }

    // Only explicit language metadata or a label that is itself a language
    // descriptor qualifies for automatic translation. A filename, movie title
    // or an incidental two-letter word must not be treated as a language tag.
    public static bool ApiLanguage(Subtitle file)
    {
        string language=Display.Limit(file.Language,64).Trim();
        string label=Display.Limit(file.Label,512).Trim();
        string hint=language+" "+label;
        if (Rank(language,label)>=300 || Regex.IsMatch(hint,
            @"(?i)\b(songs?|forced|signs?|commentary|lyrics?)\b|仅特效|僅特效|仅标识|僅標識|歌曲|歌词|歌詞|解说|解說|解説|中日|日中|中韩|韓中|韩中|中韓|中法|法中|中德|德中|中俄|俄中|中西|西中|(?:简|簡|繁)[日韩韓法德俄西英]|[日韩韓法德俄西英](?:简|簡|繁)"))
            return false;
        const string codes=@"(?:en|eng|ja|jp|jpn|ko|kor|fr|fra|fre|de|deu|ger|es|spa|ru|rus|it|ita|pt|por|ar|ara|hi|hin|th|tha|vi|vie|id|ind|nl|nld|dut|pl|pol|tr|tur|uk|ukr)";
        if (Regex.IsMatch(language,@"(?i)^"+codes+@"(?:[-_][a-z0-9]{2,8})*$"))return true;
        foreach(string part in label.Split('·',StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
        {
            // Optional track descriptors can surround an explicit language,
            // but arbitrary film names cannot supply language-code matches.
            string clean=Regex.Replace(part,@"(?i)\b(?:closed[ -]?captions?|subtitles?|captions?|subs?|cc|sdh|srt|vtt)\b|字幕|听障|聽障", " ").Trim();
            clean=clean.Trim(' ','[',']','(',')','（','）','-', '_', '.', ':');
            if (Regex.IsMatch(clean,@"(?i)^"+codes+@"(?:[-_][a-z0-9]{2,8})*$") ||
                Regex.IsMatch(clean,@"(?i)^(?:english|japanese|korean|french|français|german|deutsch|spanish|español|russian|русский|italian|italiano|portuguese|português|arabic|hindi|thai|vietnamese|indonesian|dutch|polish|turkish|ukrainian|英文|英语|英語|日文|日语|日語|日本語|韩文|韩语|韓文|韓語|한국어|法文|法语|法語|德文|德语|德語|西班牙文|西班牙语|西班牙語|俄文|俄语|俄語|意大利文|意大利语|葡萄牙文|葡萄牙语|阿拉伯文|阿拉伯语|泰文|泰语|越南文|越南语)$"))
                return true;
        }
        return false;
    }

    // A URL in an import, user playlist or old watch entry is never itself a
    // reason to request it. Require a record from the shipped catalogue as well.
    public static bool Trusted(Film? film,Subtitle file,IEnumerable<Film> catalog)
    {
        if (film is not { Origin:Origin.Classics or Origin.Studio } || !Links.Web(file.Url,out var u) ||
            u.Scheme!="https" || !u.IsDefaultPort || u.Fragment.Length!=0) return false;
        var record=catalog.FirstOrDefault(f=>f.Id==film.Id && f.Origin==film.Origin);
        if(record==null || !record.Subtitles.Contains(file) || !film.Sources.Any(s=>record.Sources.Any(r=>r.Url==s.Url)))return false;
        if(record.Id=="recent:world-dominion")
            return record.Sources.Any(s=>Catalog.OfficialDominion(s.Url)) &&
                Catalog.StationPath(file.Url,"dominionmovement.com","/downloads/subtitles/",out _) &&
                u.Segments.Length==4 && u.Segments[^1] is "Dominion.Chinese.srt" or "Dominion.Chinese_traditional.srt" or "Dominion.English.srt";
        if(record.Id.StartsWith("commons:",StringComparison.Ordinal) || record.Id.StartsWith("recent:world-",StringComparison.Ordinal))
        {
            if (u.Host!="commons.wikimedia.org" || u.AbsolutePath!="/w/api.php")return false;
            var query=new Dictionary<string,string>();
            foreach(var item in u.Query.TrimStart('?').Split('&'))
            {
                var pair=item.Split('=',2);
                if(pair.Length!=2 || pair[0] is not ("title" or "action" or "trackformat" or "lang" or "origin") ||
                    !query.TryAdd(pair[0],Uri.UnescapeDataString(pair[1])))return false;
            }
            return query.GetValueOrDefault("action")=="timedtext" && query.GetValueOrDefault("trackformat")=="vtt" &&
                query.GetValueOrDefault("lang")==file.Language && query.GetValueOrDefault("origin","*")=="*" &&
                record.Sources.Any(r=>Links.Web(r.Url,out var uri) && uri.Host=="upload.wikimedia.org" &&
                    query.GetValueOrDefault("title")=="File:"+Uri.UnescapeDataString(uri.Segments[^1]));
        }
        if (Path.GetExtension(u.AbsolutePath).ToLowerInvariant() is not (".srt" or ".vtt"))return false;
        if (Catalog.Station(record)==Catalog.Documentaries || record.Id.StartsWith("recent:docs-",StringComparison.Ordinal))
            return Catalog.StationPath(file.Url,"images-assets.nasa.gov","/video/",out _) && u.Segments.Length==4 &&
                record.Sources.Any(r=>Catalog.StationPath(r.Url,u.Host,"/video/",out var video) &&
                    video.Segments.Length==4 && u.Segments[2]==video.Segments[2]);
        if (Catalog.Station(record)==Catalog.World || record.Id.StartsWith("recent:ia-",StringComparison.Ordinal))
            return Catalog.StationPath(file.Url,"archive.org","/download/",out _) && u.Segments.Length is >=4 and <=6 &&
                record.Sources.Any(r=>Catalog.StationPath(r.Url,u.Host,"/download/",out var video) &&
                    video.Segments.Length is >=4 and <=6 && u.Segments[2]==video.Segments[2]);
        if (u.Host=="archive.org" && u.Segments.Length==4 && u.Segments[1]=="download/" && u.Query.Length==0)
            return record.Sources.Any(r=>Links.Web(r.Url,out var uri) && uri.Host==u.Host &&
                uri.Segments.Length>=4 && uri.Segments[1]==u.Segments[1] && uri.Segments[2]==u.Segments[2]);
        return u.Host is "assets.science.nasa.gov" or "www.eso.org" or "www.valkaama.com";
    }

    private const string SameName = "同名字幕";
    public static int FileRank(Subtitle file) =>
        file.Label.StartsWith(SameName+" · ",StringComparison.Ordinal) ? 100 : Rank(file.Language,file.Label);

    // Called on a worker only for a movie explicitly opened from a local disk.
    // Check path components from the root to avoid following a link to a share.
    public static IReadOnlyList<Subtitle> FindSidecars(string movie, CancellationToken token,bool includeForeign=false)
    {
        token.ThrowIfCancellationRequested();
        if (!IsDrivePath(movie) || !Links.IsMovieFile(movie) || movie.IndexOfAny(['*','?'])>=0) return [];
        string path = Path.GetFullPath(movie);
        string root = Path.GetPathRoot(path)!;
        if (new DriveInfo(root).DriveType is not (DriveType.Fixed or DriveType.Removable or DriveType.Ram or DriveType.CDRom))
            return [];
        string current = root;
        foreach (var part in path[root.Length..].Split(Path.DirectorySeparatorChar))
        {
            token.ThrowIfCancellationRequested();
            current = Path.Combine(current,part);
            if ((File.GetAttributes(current) & FileAttributes.ReparsePoint)!=0) return [];
        }
        var stem = Path.GetFileNameWithoutExtension(path);
        if (stem.Length==0) return [];
        var options = new EnumerationOptions
        {
            RecurseSubdirectories = false, MatchType = MatchType.Simple,
            AttributesToSkip = FileAttributes.ReparsePoint | FileAttributes.Offline
        };
        var matches = new List<Subtitle>();
        foreach (var candidate in Directory.EnumerateFiles(Path.GetDirectoryName(path)!,stem+".*",options))
        {
            token.ThrowIfCancellationRequested();
            string extension = Path.GetExtension(candidate).ToLowerInvariant();
            if (extension is not (".srt" or ".vtt" or ".ass" or ".ssa")) continue;
            string name = Path.GetFileNameWithoutExtension(candidate);
            string label;
            if (name.Equals(stem,StringComparison.OrdinalIgnoreCase)) label = SameName;
            else
            {
                if (!name.StartsWith(stem+".",StringComparison.OrdinalIgnoreCase)) continue;
                string tag = name[(stem.Length+1)..].ToLowerInvariant().Replace('_','-');
                if (!SidecarTag(tag,includeForeign)) continue;
                var nameHint = Rank("",tag) switch
                {
                    400 or 401 => "简体中文",
                    350 or 351 => "中文",
                    300 or 301 => "繁体中文",
                    _ => ""
                };
                label = nameHint.Length==0 || tag==nameHint ? tag : nameHint+" · "+tag;
            }
            matches.Add(new Subtitle(label+" · "+extension[1..].ToUpperInvariant(),candidate));
        }
        return matches.OrderByDescending(FileRank).ThenBy(s=>s.Label,StringComparer.Ordinal).ToArray();
    }

    public static bool IsDrivePath(string path) => path.Length>=3 && char.IsAsciiLetter(path[0])
        && path[1]==':' && path[2] is '\\' or '/' && !path.AsSpan(2).Contains(':') && !path.Any(char.IsControl);

    private static bool SidecarTag(string tag,bool includeForeign)
    {
        if (tag.Length is 0 or >32) return false;
        var parts=tag.Split('.');
        if (parts.Length>3) return false;
        foreach (var part in parts)
            if (part is not ("zh" or "zh-cn" or "zh-sg" or "zh-hk" or "zh-tw" or "zh-mo" or "zh-hans"
                or "zh-hant" or "zh-hans-cn" or "zh-hant-tw" or "zh-hant-hk" or "zhcn" or "zhtw"
                or "cn" or "chs" or "cht" or "zhs" or "zht" or "chi" or "zho" or "cmn" or "yue"
                or "chinese" or "简中" or "簡中" or "繁中" or "简体" or "繁体" or "簡體" or "繁體"
                or "中文" or "简体中文" or "繁体中文" or "簡體中文" or "繁體中文" or "中英" or "简英" or "繁英"
                or "en" or "eng" or "en-us" or "en-gb" or "cc" or "sdh" or "forced") &&
                !(includeForeign && ApiLanguage(new Subtitle(part,"",part)))) return false;
        return true;
    }
}
