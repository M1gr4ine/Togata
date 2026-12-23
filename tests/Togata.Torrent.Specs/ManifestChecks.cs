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
        foreach(string path in new[]{"../../outside.mp4","safe/../outside.txt","safe/movie:ads.txt","safe/CON.txt"})
            check(Rejected(Multi("safe/movie.mkv",path)),"reject unsafe attachment path "+path);
        foreach(string path in new[]{"safe/open.exe","safe/open.js","safe/open.lnk","safe/open.url",
            "safe/archive.zip","folder.exe/readme.txt","safe/movie.exe.srt","safe/subtitle.ttf"})
        {
            var withAttachment=BtManifest.Inspect(Multi("safe/movie.mkv",path),null);
            check(withAttachment.Files.Count==2 && BtManifest.SelectFeature(withAttachment).Replace('\\','/')=="safe/movie.mkv",
                "keep irrelevant attachment out of selected feature "+path);
        }
        check(Rejected(Mutate(raw,info=>info["name.utf-8"]=new BEncodedString("payload.exe.mkv"))),
            "reject a disguised video when the library selects its alternate name");
        check(Rejected(Mutate(raw,info=>info["length"]=new BEncodedNumber(5L*1024*1024*1024*1024))),
            "reject oversized metadata file length");
        check(Rejected(Mutate(raw,info=>info["piece length"]=new BEncodedNumber(128L*1024*1024))),
            "reject excessive piece length");
        foreach(int size in new[]{2471936,2236416,2469888})
        {
            var uneven=Mutate(Multi("movie.mkv","note.txt"),info=>
            {
                info["piece length"]=new BEncodedNumber(size);
                ((BEncodedDictionary)((BEncodedList)info["files"])[0])["length"]=new BEncodedNumber(2L*size-7);
                info["pieces"]=new BEncodedString(new byte[3*20]);
            });
            var torrent=BtManifest.Inspect(uneven,new MagnetLink(MonoTorrent.Torrent.Load(uneven).InfoHashes));
            check(torrent.PieceLength==size && torrent.Size==2L*size+13 &&
                BtManifest.SelectFeature(torrent)=="movie.mkv" &&
                TorrentPlayback.ReadyPrefix(size-41,128,size,new ReadOnlyBitField(new[]{true,false,false}))==40,
                $"v1 unaligned {size}-byte pieces across a file boundary");
            check(Rejected(Mutate(uneven,info=>info["pieces"]=new BEncodedString(new byte[40]))) &&
                Rejected(Mutate(uneven,info=>info["pieces"]=new BEncodedString(new byte[61]))),
                "v1 requires one full hash per piece including the short tail");
        }
        check(Rejected(Mutate(raw,info=>info.Remove("piece length"))) &&
            Rejected(Mutate(raw,info=>info["piece length"]=new BEncodedNumber(0))) &&
            Rejected(Mutate(raw,info=>info["piece length"]=new BEncodedNumber(-1))) &&
            Rejected(Mutate(raw,info=>info["piece length"]=new BEncodedString("16384"))) &&
            Rejected(Mutate(raw,info=>info["piece length"]=new BEncodedNumber(1+64L*1024*1024))),
            "reject missing, invalid or oversized piece lengths");
        check(Rejected(Mutate(raw,info=>info["symlink path"]=new BEncodedList())),
            "reject symlink metadata");
        check(Rejected(System.Text.Encoding.ASCII.GetBytes("d"+new string('l',100)+"e")),
            "reject deeply nested metadata");
        check(Rejected(System.Text.Encoding.ASCII.GetBytes("d4:infod4:name999999999:")),
            "reject malformed oversized bencode length");
        check(Rejected(Mutate(raw,info=>info["attr"]=new BEncodedString("x"))),
            "reject executable file attributes");
        check(!Rejected(Single("Film.www.example.com.2025.1080p.mkv")) &&
            !Rejected(Single("Film.www.example.com.mkv")) && Rejected(Single("Film.mp4.com")) &&
            Rejected(Single("Film.www.example.com.2025.exe.mkv")),
            "accept ordinary site domains and reject disguised executable video");
        var valid=BtManifest.Inspect(Multi("safe/movie.mkv","safe/subtitles.srt"),null);
        check(valid.Files.Count==2,"allow a passive subtitle beside the movie");
        var noTrailer=BtManifest.Inspect(Multi("safe/movie.mkv","safe/Sample/preview.mp4",
            "safe/trailer.mkv","safe/danger.exe.mp4"),null);
        check(BtManifest.SelectFeature(noTrailer).Replace('\\','/')=="safe/movie.mkv",
            "exclude samples, trailers and disguised video from feature selection");
        check(Rejected(Multi("safe/sample.mkv","safe/预告.mp4","safe/danger.exe.mp4")),
            "reject torrent when every video is an excerpt or disguised executable");
        check(Rejected(Single("payload.exe.1080p.mkv")) &&
            !Rejected(Multi("safe/movie.mkv","safe/payload.exe.1080p.mkv")),
            "exclude executable token hidden behind a quality tag without rejecting a safe feature");
        check(Rejected(Multi("safe/movie-one.mkv","safe/movie-two.mkv")),
            "reject ambiguous equal-sized feature videos");
        check(!Rejected(Single("Film.example.com.2025.1080p.mkv")) &&
            !Rejected(Multi("www.example.com/movie.mkv","www.example.com/open.url")),
            "ordinary domains in video and directory names are allowed");
        var marked=Mutate(Multi("safe/movie.mkv","safe/readme.exe"),info=>
            ((BEncodedDictionary)((BEncodedList)info["files"])[1])["attr"]=new BEncodedString("x"));
        check(!Rejected(marked),"executable attribute on unselected attachment does not reject a safe video");
        var markedVideo=Mutate(Multi("safe/movie.mkv","safe/other.mp4"),info=>
            ((BEncodedDictionary)((BEncodedList)info["files"])[1])["attr"]=new BEncodedString("x"));
        check(BtManifest.SelectFeature(BtManifest.Inspect(markedVideo,null)).Replace('\\','/')=="safe/movie.mkv",
            "exclude video file marked executable");
        check(!Rejected(Single("Extra.Ordinary.2019.mkv")) &&
            !Rejected(Single("Sample.Movie.2019.mkv")) &&
            !Rejected(Single("预告犯.2015.mkv")),
            "ordinary titles with sample, extra or Chinese preview wording remain playable");
        var symlink=Mutate(Multi("safe/movie.mkv","safe/link.txt"),info=>
            ((BEncodedDictionary)((BEncodedList)info["files"])[1])["attr"]=new BEncodedString("l"));
        check(Rejected(symlink),"reject symlink attributes even on unselected attachments");
        var padding=Mutate(Multi("safe/movie.mkv",".pad/20"),info=>
            ((BEncodedDictionary)((BEncodedList)info["files"])[1])["attr"]=new BEncodedString("p"));
        check(!Rejected(padding),"allow a valid unselected padding file without an extension");
        check(Rejected(Multi("safe/movie.mkv","safe/MOVIE.MKV")),"reject duplicate case-insensitive paths");
        var leaf=new BEncodedDictionary { ["length"]=new BEncodedNumber(20), ["pieces root"]=new BEncodedString(new byte[32]) };
        var tree=new BEncodedDictionary { ["movie.mkv"]=new BEncodedDictionary { [""]=leaf } };
        var v2info=new BEncodedDictionary { ["name"]=new BEncodedString("sample"), ["meta version"]=new BEncodedNumber(2),
            ["piece length"]=new BEncodedNumber(16384), ["file tree"]=tree };
        var v2data=new BEncodedDictionary { ["info"]=v2info }.Encode();
        check(BtManifest.Inspect(v2data,null).Files.Count==1,"allow a safe v2 file tree");
        check(Rejected(Mutate(v2data,info=>info["piece length"]=new BEncodedNumber(2471936))) &&
            Rejected(Mutate(v2data,info=>info["piece length"]=new BEncodedNumber(8192))) &&
            Rejected(Mutate(v2data,info=>
            {
                info["length"]=new BEncodedNumber(20);
                info["pieces"]=new BEncodedString(new byte[20]);
                info["piece length"]=new BEncodedNumber(2236416);
            })), "keep v2 and hybrid Merkle piece requirements");
        tree["hidden.exe"]=new BEncodedDictionary { [""]=leaf };
        var v2withAttachment=BtManifest.Inspect(new BEncodedDictionary { ["info"]=v2info }.Encode(),null);
        check(v2withAttachment.Files.Count==2 && BtManifest.SelectFeature(v2withAttachment)=="movie.mkv",
            "allow unselected executable attachment inside v2 file tree");
    }
}
