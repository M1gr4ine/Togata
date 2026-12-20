using System.Globalization;
using System.Text.RegularExpressions;
using MonoTorrent;
using MonoTorrent.BEncoding;

namespace Togata.Torrent;

/// <summary>Checks an already scanned metadata document before any payload starts.</summary>
internal static class BtManifest
{
    private const int MaxMetadata=8*1024*1024, MaxFiles=2048, MaxNodes=8192, MaxDepth=32;
    private const long MaxFileSize=4L*1024*1024*1024*1024, MaxTotalSize=16L*1024*1024*1024*1024;
    private static readonly HashSet<string> Extensions=new(StringComparer.OrdinalIgnoreCase)
    {
        ".mkv",".mp4",".m4v",".webm",".avi",".mov",".ts",".m2ts",
        ".srt",".vtt",".ass",".ssa",".sub",".idx",".sup",
        ".txt",".nfo",".jpg",".jpeg",".png",".webp",".bmp",".gif",
        ".flac",".mka",".aac",".ac3",".dts",".wav",".opus",".mp3",
        ".sfv",".md5",".sha1",".sha256"
    };
    private static readonly HashSet<string> PublicTrackers=new(StringComparer.OrdinalIgnoreCase)
    {
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce"
    };
    private static readonly Regex Dangerous=new(
        @"(?i)(?:^|[.\s])(?:exe|com|scr|dll|sys|drv|ocx|cpl|pif|application|gadget|command|msi|msp|msix|appx|bat|cmd|ps1|psm1|psd1|vbs|vbe|js|jse|wsf|wsh|hta|lnk|url|desktop|sh|bash|ksh|zsh|py|pyw|pl|rb|php|jar|class|apk|ipa|dmg|iso|img|vhd|vhdx|zip|rar|7z|tar|gz|bz2|xz|cab|reg|inf|scf|docm|xlsm|pptm|torrent)(?=\.|$)",
        RegexOptions.CultureInvariant,TimeSpan.FromMilliseconds(100));
    // A site label followed by a release year is not a .com file suffix.
    // Never exempt terminal or disguised double extensions such as .com.mkv.
    private static readonly Regex SiteBeforeYear=new(
        @"(?i)(?:^|[.\s])www\.[a-z0-9-]+\.com(?=\.(?:19|20)[0-9]{2}\.)",
        RegexOptions.CultureInvariant,TimeSpan.FromMilliseconds(100));
    private static readonly Regex Reserved=new(
        @"(?i)^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)",
        RegexOptions.CultureInvariant,TimeSpan.FromMilliseconds(100));

    internal static MonoTorrent.Torrent Inspect(ReadOnlyMemory<byte> metadata,MagnetLink? expected)
    {
        try
        {
            if(metadata.Length is <=0 or >MaxMetadata)throw new BtSafetyException("种子元数据大小异常。");
            ValidateEncoding(metadata.Span);
            var data=BEncodedValue.Decode<BEncodedDictionary>(metadata.Span);
            if(!data.TryGetValue("info",out var rawInfo) || rawInfo is not BEncodedDictionary info)
                throw new BtSafetyException("缺少影片清单。");
            ValidateInfo(info);
            // Load the original bytes so comparisons do not assume that
            // decoding and re-encoding a noncanonical info dictionary is harmless.
            var original=MonoTorrent.Torrent.Load(metadata.Span);
            if(original.IsPrivate)throw new BtSafetyException("不支持私有种子。");
            if(expected!=null && !Matches(expected.InfoHashes,original.InfoHashes))
                throw new BtSafetyException("磁力链接与元数据不匹配。");
            if(original.Files.Count is <=0 or >MaxFiles)throw new BtSafetyException("文件数量超出限制。");
            Segment(original.Name);
            int videos=0;
            foreach(var file in original.Files)
            {
                if(file.Length<0)throw new BtSafetyException("文件大小异常。");
                ValidatePath(file.Path);
                if(file.Length>0 && IsVideo(Path.GetExtension(file.Path)))videos++;
            }
            if(videos==0)throw new BtSafetyException("种子没有受支持的视频文件。");

            // Preserve only the info and the v2 piece layers. All supplied
            // announce, DHT nodes, web seed and unknown extension keys are dropped.
            var clean=new BEncodedDictionary { ["info"]=info };
            if(data.TryGetValue("piece layers",out var layers))clean["piece layers"]=layers;
            if(expected!=null)
            {
                var trackers=expected.AnnounceUrls.Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
                if(trackers.Any(t=>!PublicTrackers.Contains(t)))throw new BtSafetyException("Tracker 不受支持。");
                if(trackers.Length>0)
                {
                    clean["announce"]=new BEncodedString(trackers[0]);
                    var tiers=new BEncodedList();
                    foreach(var tracker in trackers)
                    {
                        var tier=new BEncodedList { new BEncodedString(tracker) };
                        tiers.Add(tier);
                    }
                    clean["announce-list"]=tiers;
                }
            }
            var result=MonoTorrent.Torrent.Load(clean);
            if(!original.InfoHashes.Equals(result.InfoHashes) || result.IsPrivate ||
                expected!=null && !Matches(expected.InfoHashes,result.InfoHashes))
                throw new BtSafetyException("清单校验不一致。");
            return result;
        }
        catch(BtSafetyException){throw;}
        catch(Exception e) when(e is not (OutOfMemoryException or StackOverflowException or AccessViolationException))
        {throw new BtSafetyException("种子清单无法安全解析。");}
    }

    // Reject unreasonable nesting and token counts before handing untrusted
    // metadata to a recursive bencode parser.
    private static void ValidateEncoding(ReadOnlySpan<byte> data)
    {
        var stack=new List<(bool Dictionary,bool Key)>();
        int i=0,nodes=0;bool root=false;
        while(i<data.Length)
        {
            byte c=data[i];
            if(c==(byte)'e')
            {
                if(stack.Count==0 || stack[^1].Dictionary&&!stack[^1].Key)
                    throw new BtSafetyException("种子编码不完整。");
                stack.RemoveAt(stack.Count-1);i++;
                if(stack.Count==0 && i!=data.Length)throw new BtSafetyException("种子编码有多余内容。");
                continue;
            }
            if(++nodes>200000)throw new BtSafetyException("种子编码超出限制。");
            bool text=c>=(byte)'0' && c<=(byte)'9';
            if(stack.Count==0)
            {
                if(root || c!=(byte)'d')throw new BtSafetyException("种子编码格式异常。");
                root=true;
            }
            else if(stack[^1].Dictionary)
            {
                var frame=stack[^1];
                if(frame.Key && !text)throw new BtSafetyException("种子字典格式异常。");
                stack[^1]=(true,!frame.Key);
            }
            if(c==(byte)'d' || c==(byte)'l')
            {
                if(stack.Count>=MaxDepth+6)throw new BtSafetyException("种子编码嵌套过深。");
                stack.Add((c==(byte)'d',true));i++;
            }
            else if(c==(byte)'i')
            {
                int start=++i;
                if(i<data.Length && data[i]==(byte)'-')i++;
                int digits=i;
                while(i<data.Length && data[i]>=(byte)'0' && data[i]<=(byte)'9' && i-start<=20)i++;
                if(i==digits || i>=data.Length || data[i]!=(byte)'e' || i-start>20)
                    throw new BtSafetyException("种子整数格式异常。");
                i++;
            }
            else if(text)
            {
                long length=0;int digits=0;
                while(i<data.Length && data[i]>=(byte)'0' && data[i]<=(byte)'9')
                {
                    if(++digits>8)throw new BtSafetyException("种子字符串过长。");
                    length=length*10+(data[i++]-'0');
                }
                if(i>=data.Length || data[i++]!=(byte)':' || length>data.Length-i)
                    throw new BtSafetyException("种子字符串不完整。");
                i+=(int)length;
            }
            else throw new BtSafetyException("种子编码格式异常。");
            if(stack.Count==0 && i!=data.Length)throw new BtSafetyException("种子编码有多余内容。");
        }
        if(!root || stack.Count!=0)throw new BtSafetyException("种子编码不完整。");
    }

    private static bool Matches(InfoHashes expected,InfoHashes actual) =>
        (expected.V1!=null || expected.V2!=null) &&
        (expected.V1==null || expected.V1.Equals(actual.V1)) &&
        (expected.V2==null || expected.V2.Equals(actual.V2));

    private static bool IsVideo(string ext)=>ext.ToLowerInvariant() is
        ".mkv" or ".mp4" or ".m4v" or ".webm" or ".avi" or ".mov" or ".ts" or ".m2ts";

    private static void Segment(string name)
    {
        var risk=Dangerous.Match(SiteBeforeYear.Replace(name,m=>m.Value[..^4]));
        if(risk.Success)throw new BtSafetyException("清单包含高风险后缀 "+risk.Value.TrimStart(' ','.').ToLowerInvariant()+"，已停止接收。");
        if(string.IsNullOrEmpty(name) || name.Length>255 || name is "." or ".." ||
            name!=name.Trim() || name.EndsWith('.') || Reserved.IsMatch(name) ||
            name.IndexOfAny(['/', '\\', ':', '<', '>', '"', '|', '?', '*'])>=0)
            throw new BtSafetyException("清单中有不安全的路径或文件名。");
        foreach(char c in name)
            if(char.IsControl(c) || c=='\uFFFD' || char.GetUnicodeCategory(c)==UnicodeCategory.Format)
                throw new BtSafetyException("清单中有不安全的路径或文件名。");
    }

    private static void ValidatePath(string path)
    {
        if(string.IsNullOrEmpty(path) || path.Length>4096 || Path.IsPathRooted(path))
            throw new BtSafetyException("清单中有不安全的路径。");
        var segments=path.Split(['/', '\\']);
        if(segments.Length>MaxDepth)throw new BtSafetyException("清单目录过深。");
        foreach(string segment in segments)Segment(segment);
        if(!Extensions.Contains(Path.GetExtension(segments[^1])))
            throw new BtSafetyException("清单包含不受支持的文件类型。");
        string root=Path.GetFullPath(Path.Combine(Path.GetTempPath(),"togata-manifest-validation"))+Path.DirectorySeparatorChar;
        string full=Path.GetFullPath(Path.Combine(root,Path.Combine(segments)));
        if(!full.StartsWith(root,StringComparison.OrdinalIgnoreCase))
            throw new BtSafetyException("清单路径越界。");
    }

    private static string Text(BEncodedValue value) =>
        value is BEncodedString str ? str.Text : throw new BtSafetyException("清单路径格式异常。");

    private static void CheckNames(BEncodedDictionary data)
    {
        if(!data.TryGetValue("name",out var name))throw new BtSafetyException("缺少根目录名。");
        Segment(Text(name));
        if(data.TryGetValue("name.utf-8",out var alternative))Segment(Text(alternative));
    }

    private static void CheckFilePath(BEncodedValue raw)
    {
        if(raw is not BEncodedList parts || parts.Count is <=0 or >MaxDepth)
            throw new BtSafetyException("清单路径格式异常。");
        var names=parts.Select(Text).ToArray();
        foreach(string name in names)Segment(name);
        ValidatePath(string.Join("/",names));
    }

    private static void ValidateInfo(BEncodedDictionary info)
    {
        CheckNames(info);
        if(!info.TryGetValue("piece length",out var rawPiece) || rawPiece is not BEncodedNumber piece ||
            piece.Number<=0 || piece.Number>64L*1024*1024 || (piece.Number&(piece.Number-1))!=0)
            throw new BtSafetyException("分片长度异常。");
        bool multi=info.TryGetValue("files",out var fileData);
        bool v2=info.TryGetValue("file tree",out var tree);
        if(multi)
        {
            if(fileData is not BEncodedList files || files.Count is <=0 or >MaxFiles)
                throw new BtSafetyException("文件数量超出限制。");
            long total=0;
            foreach(var raw in files)
            {
                if(raw is not BEncodedDictionary file || !file.TryGetValue("path",out var path))
                    throw new BtSafetyException("清单路径格式异常。");
                CheckSize(file,ref total);
                CheckFilePath(path);
                if(file.TryGetValue("path.utf-8",out var alternative))CheckFilePath(alternative);
            }
        }
        if(v2)
        {
            if(tree is not BEncodedDictionary root)throw new BtSafetyException("文件树格式异常。");
            int nodes=0,files=0;long total=0;
            Walk(root,new List<string>(),ref nodes,ref files,ref total);
            if(files is <=0 or >MaxFiles)throw new BtSafetyException("文件数量超出限制。");
        }
        if(!multi && !v2)
        {
            long total=0;CheckSize(info,ref total);
            if(info.TryGetValue("name",out var name))ValidatePath(Text(name));
            if(info.TryGetValue("name.utf-8",out var alt))ValidatePath(Text(alt));
        }
    }

    private static void CheckSize(BEncodedDictionary file,ref long total)
    {
        if(!file.TryGetValue("length",out var raw) || raw is not BEncodedNumber length ||
            length.Number<0 || length.Number>MaxFileSize || total>MaxTotalSize-length.Number ||
            file.TryGetValue("symlink path",out _) ||
            file.TryGetValue("attr",out var attr) && Text(attr).IndexOfAny(['l','x'])>=0)
            throw new BtSafetyException("文件大小或类型异常。");
        total+=length.Number;
    }

    private static void Walk(BEncodedDictionary tree,List<string> path,ref int nodes,ref int files,ref long total)
    {
        if(path.Count>MaxDepth || ++nodes>MaxNodes)throw new BtSafetyException("文件树超出限制。");
        foreach(var pair in tree)
        {
            string name=pair.Key.Text;
            if(name.Length==0)
            {
                if(path.Count==0 || pair.Value is not BEncodedDictionary leaf)throw new BtSafetyException("文件树格式异常。");
                CheckSize(leaf,ref total);
                ValidatePath(string.Join("/",path));
                if(++files>MaxFiles)throw new BtSafetyException("文件数量超出限制。");
            }
            else
            {
                Segment(name);
                if(pair.Value is not BEncodedDictionary child)throw new BtSafetyException("文件树格式异常。");
                path.Add(name);
                Walk(child,path,ref nodes,ref files,ref total);
                path.RemoveAt(path.Count-1);
            }
        }
    }
}
