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
    private static readonly HashSet<string> PublicTrackers=new(StringComparer.OrdinalIgnoreCase)
    {
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce"
    };
    private static readonly Regex Disguised=new(
        @"(?i)\.(?:exe|com|scr|dll|sys|drv|ocx|cpl|pif|application|gadget|command|msi|msp|msix|appx|bat|cmd|ps1|psm1|psd1|vbs|vbe|js|jse|wsf|wsh|hta|lnk|url|desktop|sh|bash|ksh|zsh|py|pyw|pl|rb|php|jar|class|apk|ipa|dmg|iso|img|vhd|vhdx|zip|rar|7z|tar|gz|bz2|xz|cab|reg|inf|scf|docm|xlsm|pptm|torrent)$",
        RegexOptions.CultureInvariant,TimeSpan.FromMilliseconds(100));
    private static readonly Regex DomainEnding=new(
        @"(?i)(?:^|[.\s])www\.[a-z0-9-]+\.com$",
        RegexOptions.CultureInvariant,TimeSpan.FromMilliseconds(100));
    // Reject executable suffixes even if a quality/release tag was inserted
    // before the video extension. Domain-like suffixes stay subject to the
    // adjacent double-extension test instead of matching in ordinary URLs.
    private static readonly Regex ExecutableToken=new(
        @"(?i)\.(?:exe|scr|dll|sys|drv|ocx|cpl|pif|msi|msp|msix|appx|bat|cmd|ps1|psm1|psd1|vbs|vbe|jse|wsf|wsh|hta|lnk)(?=\.|$)",
        RegexOptions.CultureInvariant,TimeSpan.FromMilliseconds(100));
    private static readonly Regex ExcerptName=new(
        @"(?i)(?:^|[.\s_\-\(\[])(?:sample|trailer|teaser|preview|featurette|样片|樣片|预告|預告|花絮)(?:[\)\]])?$",
        RegexOptions.CultureInvariant,TimeSpan.FromMilliseconds(100));
    private static readonly HashSet<string> ExcerptDirs=new(StringComparer.OrdinalIgnoreCase)
        {"sample","samples","trailer","trailers","extras","featurettes","预告","預告","花絮","样片","樣片"};
    private sealed record Approved(string Path);
    private static readonly System.Runtime.CompilerServices.ConditionalWeakTable<MonoTorrent.Torrent,Approved> ApprovedTorrents=new();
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
            var paths=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach(var file in original.Files)
            {
                if(file.Length<0)throw new BtSafetyException("文件大小异常。");
                ValidatePath(file.Path);
                if(!paths.Add(file.Path.Replace('\\','/')))throw new BtSafetyException("清单包含重复路径。");
                if(file is not TorrentFile entry || (entry.Attributes&TorrentFileAttributes.Symlink)!=0)
                    throw new BtSafetyException("清单包含不受支持的文件类型。");
            }
            var executable=ExecutablePaths(info);
            string selected=SelectFeatureCore(original,executable);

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
            string sanitizedSelection=SelectFeatureCore(result,executable);
            if(!PathKey(selected).Equals(PathKey(sanitizedSelection),StringComparison.OrdinalIgnoreCase))
                throw new BtSafetyException("正片选择不一致。");
            ApprovedTorrents.Add(result,new Approved(sanitizedSelection));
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

    internal static string SelectFeature(MonoTorrent.Torrent torrent)
    {
        ArgumentNullException.ThrowIfNull(torrent);
        return ApprovedTorrents.TryGetValue(torrent,out var approved)?approved.Path:
            throw new BtSafetyException("请先校验种子清单。");
    }

    private static string PathKey(string path)=>path.Replace('\\','/');
    private static bool IsExcerpt(string path)
    {
        var parts=PathKey(path).Split('/');
        return parts.SkipLast(1).Any(ExcerptDirs.Contains) ||
            ExcerptName.IsMatch(Path.GetFileNameWithoutExtension(parts[^1]));
    }

    private static string SelectFeatureCore(MonoTorrent.Torrent torrent,HashSet<string> executable)
    {
        var candidates=new List<(string Path,long Length)>();
        foreach(var file in torrent.Files)
        {
            ValidatePath(file.Path);
            if(file is not TorrentFile item || file.Length<=0 ||
                (item.Attributes&(TorrentFileAttributes.Executable|TorrentFileAttributes.Symlink|TorrentFileAttributes.Padding))!=0 ||
                executable.Contains(PathKey(file.Path)) || !IsVideo(Path.GetExtension(file.Path)) || IsExcerpt(file.Path))continue;
            string name=Path.GetFileName(file.Path);
            string stem=Path.GetFileNameWithoutExtension(name);
            if(ExecutableToken.IsMatch(stem))continue;
            var disguised=Disguised.Match(stem);
            if(disguised.Success && !(disguised.Value.Equals(".com",StringComparison.OrdinalIgnoreCase) &&
                DomainEnding.IsMatch(stem)))continue;
            candidates.Add((file.Path,file.Length));
        }
        if(candidates.Count==0)throw new BtSafetyException("种子没有可安全选择的正片视频。");
        var ordered=candidates.OrderByDescending(x=>x.Length).ToArray();
        if(ordered.Length>1 && ordered[0].Length==ordered[1].Length)
            throw new BtSafetyException("存在多个同大小的视频，无法确定正片。");
        return ordered[0].Path;
    }

    // MonoTorrent 3.0.2 does not expose v1's executable attribute on the
    // TorrentFile object. Inspect both path variants in the original metadata.
    private static HashSet<string> ExecutablePaths(BEncodedDictionary info)
    {
        var result=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        static bool Executable(BEncodedDictionary d)=>d.TryGetValue("attr",out var raw) &&
            raw is BEncodedString value && value.Text.Contains('x',StringComparison.Ordinal);
        static string PathFrom(BEncodedValue raw)=>raw is BEncodedList parts
            ? string.Join("/",parts.Select(Text)):throw new BtSafetyException("清单路径格式异常。");
        if(info.TryGetValue("files",out var rawFiles) && rawFiles is BEncodedList files)
        {
            foreach(var value in files)
            {
                if(value is not BEncodedDictionary file || !Executable(file))continue;
                if(file.TryGetValue("path",out var path))result.Add(PathKey(PathFrom(path)));
                if(file.TryGetValue("path.utf-8",out var alt))result.Add(PathKey(PathFrom(alt)));
            }
        }
        else if(!info.ContainsKey("file tree") && Executable(info))
        {
            if(info.TryGetValue("name",out var name))result.Add(PathKey(Text(name)));
            if(info.TryGetValue("name.utf-8",out var alt))result.Add(PathKey(Text(alt)));
        }
        if(info.TryGetValue("file tree",out var rawTree) && rawTree is BEncodedDictionary tree)
            CollectExecutable(tree,[],result);
        return result;
    }

    private static void CollectExecutable(BEncodedDictionary tree,List<string> path,HashSet<string> result)
    {
        foreach(var pair in tree)
        {
            if(pair.Key.Text.Length==0)
            {
                if(pair.Value is BEncodedDictionary file && file.TryGetValue("attr",out var attr) &&
                    attr is BEncodedString text && text.Text.Contains('x',StringComparison.Ordinal))
                    result.Add(PathKey(string.Join("/",path)));
            }
            else if(pair.Value is BEncodedDictionary child)
            {
                path.Add(pair.Key.Text);
                CollectExecutable(child,path,result);
                path.RemoveAt(path.Count-1);
            }
        }
    }

    private static void Segment(string name)
    {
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
        if(!info.TryGetValue("piece length",out var rawPiece) || rawPiece is not BEncodedNumber piece || piece.Number<=0)
            throw new BtSafetyException("缺少有效的分片长度。");
        if(piece.Number>64L*1024*1024)throw new BtSafetyException("单个分片超过 64 MiB 上限。");
        bool multi=info.TryGetValue("files",out var fileData);
        bool v2=info.TryGetValue("file tree",out var tree);
        // BEP 3 permits uneven block tails in every piece. BEP 52 requires a
        // power of two for the Merkle tree, including in hybrid torrents.
        if((v2 || info.ContainsKey("meta version")) &&
            (piece.Number<16*1024 || (piece.Number&(piece.Number-1))!=0))
            throw new BtSafetyException("BT v2 分片长度须为至少 16 KiB 的 2 的幂。");
        long v1Bytes=0;
        if(multi)
        {
            if(fileData is not BEncodedList files || files.Count is <=0 or >MaxFiles)
                throw new BtSafetyException("文件数量超出限制。");
            foreach(var raw in files)
            {
                if(raw is not BEncodedDictionary file || !file.TryGetValue("path",out var path))
                    throw new BtSafetyException("清单路径格式异常。");
                CheckSize(file,ref v1Bytes);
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
        if(!multi && (!v2 || info.ContainsKey("length")))
        {
            CheckSize(info,ref v1Bytes);
            if(info.TryGetValue("name",out var name))ValidatePath(Text(name));
            if(info.TryGetValue("name.utf-8",out var alt))ValidatePath(Text(alt));
        }
        if(!v2 || multi || info.ContainsKey("pieces"))
        {
            long expected=(v1Bytes+piece.Number-1)/piece.Number;
            if(expected==0 || !info.TryGetValue("pieces",out var hashes) ||
                hashes is not BEncodedString list || list.Span.Length!=expected*20)
                throw new BtSafetyException("分片校验表与文件总长度不匹配。");
        }
    }

    private static void CheckSize(BEncodedDictionary file,ref long total)
    {
        if(!file.TryGetValue("length",out var raw) || raw is not BEncodedNumber length ||
            length.Number<0 || length.Number>MaxFileSize || total>MaxTotalSize-length.Number ||
            file.TryGetValue("symlink path",out _) ||
            file.TryGetValue("attr",out var attr) && Text(attr).Contains('l',StringComparison.Ordinal))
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
