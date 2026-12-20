using MonoTorrent;
using MonoTorrent.BEncoding;
using Togata.Torrent;

internal static class ManifestChecks
{
    private static byte[] Single(string name,bool privateFlag=false)
    {
        var info=new BEncodedDictionary {
            ["name"]=new BEncodedString(name), ["length"]=new BEncodedNumber(20),
            ["piece length"]=new BEncodedNumber(16384), ["pieces"]=new BEncodedString(new byte[20])
        };
        if(privateFlag)info["private"]=new BEncodedNumber(1);
        return new BEncodedDictionary {
            ["info"]=info, ["announce"]=new BEncodedString("https://bad.example/announce"),
            ["url-list"]=new BEncodedString("https://bad.example/media")
        }.Encode();
    }
    private static byte[] Multi(params string[] paths)
    {
        var files=new BEncodedList();
        foreach(string path in paths)
        {
            var parts=new BEncodedList();
            foreach(string part in path.Split('/'))parts.Add(new BEncodedString(part));
            files.Add(new BEncodedDictionary { ["length"]=new BEncodedNumber(20), ["path"]=parts });
        }
        var info=new BEncodedDictionary {
            ["name"]=new BEncodedString("sample"), ["files"]=files,
            ["piece length"]=new BEncodedNumber(16384), ["pieces"]=new BEncodedString(new byte[20])
        };
        return new BEncodedDictionary { ["info"]=info }.Encode();
    }
    private static bool Rejected(byte[] bytes,MagnetLink? expected=null)
    {
        try{BtManifest.Inspect(bytes,expected);return false;}
        catch(BtSafetyException){return true;}
    }
    private static byte[] Mutate(byte[] bytes,Action<BEncodedDictionary> edit)
    {
        var data=BEncodedValue.Decode<BEncodedDictionary>(bytes);
        edit((BEncodedDictionary)data["info"]);
        return data.Encode();
    }
    internal static void Run(Action<bool,string> check)
    {
        var raw=Single("movie.mkv");
        var original=MonoTorrent.Torrent.Load(raw);
        var clean=BtManifest.Inspect(raw,null);
        check(clean.Files.Count==1 && clean.Files[0].Path=="movie.mkv" &&
            clean.AnnounceUrls.SelectMany(t=>t).Any()==false && clean.HttpSeeds.Count==0 &&
            clean.InfoHashes.Equals(original.InfoHashes),"sanitize standalone torrent without changing identity");
        var tracker="udp://tracker.opentrackr.org:1337/announce";
        var allowed=new MagnetLink(original.InfoHashes,"movie",new List<string>{tracker});
        var preserved=BtManifest.Inspect(raw,allowed);
        check(preserved.AnnounceUrls.SelectMany(t=>t).SequenceEqual(new[]{tracker}) &&
            preserved.HttpSeeds.Count==0,"retain only approved magnet trackers");
        check(Rejected(raw,new MagnetLink(original.InfoHashes,"movie",new List<string>{"udp://bad.example:80/announce"})),
            "reject a magnet tracker outside the allowlist");
        check(Rejected(raw,new MagnetLink(MonoTorrent.Torrent.Load(Single("other.mp4")).InfoHashes)),
            "reject metadata from a different magnet");
        check(Rejected(Single("movie.mkv",true)),"reject private torrents");
        foreach(string name in new[]{"movie.mkv.exe","movie.exe.mkv","movie.mp4.lnk","movie.js.mkv",
            "movie.7z.mp4","movie.zip","movie.mkv\u202Etxt","NUL.mkv","movie.mkv ","../movie.mkv","movie:stream.mkv"})
            check(Rejected(Single(name)),"reject unsafe single-file path "+name.Replace('\u202E','?'));
        foreach(string path in new[]{"../../outside.mp4","safe/open.exe","safe/open.js","safe/open.lnk",
            "safe/archive.zip","folder.exe/movie.mkv","safe/movie.exe.srt"})
            check(Rejected(Multi("safe/movie.mkv",path)),"reject unsafe attachment path "+path);
        check(Rejected(Mutate(raw,info=>info["name.utf-8"]=new BEncodedString("payload.exe.mkv"))),
            "validate alternate UTF-8 root name");
        check(Rejected(Mutate(raw,info=>info["length"]=new BEncodedNumber(5L*1024*1024*1024*1024))),
            "reject oversized metadata file length");
        check(Rejected(Mutate(raw,info=>info["piece length"]=new BEncodedNumber(128L*1024*1024))),
            "reject excessive piece length");
        check(Rejected(Mutate(raw,info=>info["symlink path"]=new BEncodedList())),
            "reject symlink metadata");
        check(Rejected(System.Text.Encoding.ASCII.GetBytes("d"+new string('l',100)+"e")),
            "reject deeply nested metadata");
        check(Rejected(System.Text.Encoding.ASCII.GetBytes("d4:infod4:name999999999:")),
            "reject malformed oversized bencode length");
        check(Rejected(Mutate(raw,info=>info["attr"]=new BEncodedString("x"))),
            "reject executable file attributes");
        check(!Rejected(Single("Film.www.example.com.2025.1080p.mkv")) &&
            Rejected(Single("Film.www.example.com.mkv")) && Rejected(Single("Film.mp4.com")) &&
            Rejected(Single("Film.www.example.com.2025.exe.mkv")),
            "distinguish a site before a release year from executable extensions");
        var valid=BtManifest.Inspect(Multi("safe/movie.mkv","safe/subtitles.srt"),null);
        check(valid.Files.Count==2,"allow a passive subtitle beside the movie");
        var leaf=new BEncodedDictionary { ["length"]=new BEncodedNumber(20), ["pieces root"]=new BEncodedString(new byte[32]) };
        var tree=new BEncodedDictionary { ["movie.mkv"]=new BEncodedDictionary { [""]=leaf } };
        var v2info=new BEncodedDictionary { ["name"]=new BEncodedString("sample"), ["meta version"]=new BEncodedNumber(2),
            ["piece length"]=new BEncodedNumber(16384), ["file tree"]=tree };
        var v2data=new BEncodedDictionary { ["info"]=v2info }.Encode();
        check(BtManifest.Inspect(v2data,null).Files.Count==1,"allow a safe v2 file tree");
        tree["hidden.exe"]=new BEncodedDictionary { [""]=leaf };
        check(Rejected(new BEncodedDictionary { ["info"]=v2info }.Encode()),"reject executable inside a v2 file tree");
    }
}
