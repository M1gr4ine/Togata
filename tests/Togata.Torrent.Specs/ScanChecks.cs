using System.Net;
using MonoTorrent;
using MonoTorrent.Client;
using Togata.Torrent;

internal static class ScanChecks
{
    internal static async Task Run(Action<bool,string> check)
    {
        ArgumentNullException.ThrowIfNull(check);
        byte[] iso=[0,0,0,16,102,116,121,112,105,115,111,109,0,0,0,0];
        byte[] matroska=[0x1a,0x45,0xdf,0xa3,0x8b,0x42,0x82,0x88,109,97,116,114,111,115,107,97];
        byte[] webm=[0x1a,0x45,0xdf,0xa3,0x87,0x42,0x82,0x84,119,101,98,109];
        byte[] avi=[82,73,70,70,0,0,0,0,65,86,73,32];
        byte[] flv=[70,76,86,1,5,0,0,0,9,0,0,0];
        var ts=new byte[377];ts[0]=ts[188]=ts[376]=0x47;
        var m2ts=new byte[389];m2ts[4]=m2ts[196]=m2ts[388]=0x47;
        foreach(var (name,bytes) in new[]{
            ("sample.mp4",iso),("sample.m4v",iso),("sample.mov",iso),("sample.mkv",matroska),
            ("sample.webm",webm),("sample.avi",avi),("sample.flv",flv),("sample.ts",ts),("sample.m2ts",m2ts)})
        {
            bool passed=true;
            try{BtSafety.CheckHeader(name,bytes);}catch(BtSafetyException){passed=false;}
            check(passed,"accept valid media header "+Path.GetExtension(name));
        }
        byte[] executable=[77,90,0,0,102,116,121,112,105,115,111,109,0,0,0,0];
        foreach(var name in new[]{"x.mp4","x.m4v","x.mov","x.mkv","x.webm","x.avi","x.flv","x.ts","x.m2ts","x.exe"})
        {
            bool refused=false;
            try{BtSafety.CheckHeader(name,executable);}catch(BtSafetyException){refused=true;}
            check(refused,"reject forged executable "+Path.GetExtension(name));
        }
        var forgedM2ts=new byte[389];
        forgedM2ts[0]=77;forgedM2ts[1]=90;
        forgedM2ts[4]=forgedM2ts[196]=forgedM2ts[388]=0x47;
        bool denied=false;
        try{BtSafety.CheckHeader("forged.m2ts",forgedM2ts);}catch(BtSafetyException){denied=true;}
        check(denied,"reject executable preamble with forged transport markers");
        byte[] truncated=[0x1a,0x45,0xdf,0xa3,0x82,0x42,0x82,0x84,119,101,98,109];
        denied=false;
        try{BtSafety.CheckHeader("truncated.webm",truncated);}catch(BtSafetyException){denied=true;}
        check(denied,"reject truncated EBML header without reading beyond its declared boundary");

        if(!OperatingSystem.IsWindows())
        {
            check(true,"skip Windows AMSI and disk writer checks on non-Windows");
            return;
        }
        var baseDir=Path.GetFullPath(Path.Combine("artifacts","bt-scan-spec"));
        var root=Path.GetFullPath(Path.Combine(baseDir,"case-"+Guid.NewGuid().ToString("N")));
        if(!root.StartsWith(baseDir+Path.DirectorySeparatorChar,StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("Invalid isolated test directory.");
        Directory.CreateDirectory(root);
        try
        {
            var seedDir=Path.Combine(root,"seed");
            var destination=Path.Combine(root,"destination");
            Directory.CreateDirectory(seedDir);
            Directory.CreateDirectory(destination);
            var source=Path.Combine(seedDir,"safe.mp4");
            await File.WriteAllBytesAsync(source,iso);
            var metadata=await new TorrentCreator(TorrentType.V1Only).CreateAsync(new TorrentFileSource(source));
            var torrent=MonoTorrent.Torrent.Load(metadata);
            using var scanner=new BtSafety();
            scanner.Scan(iso,iso.Length,"safe.mp4");
            int rejections=0;
            var factories=BtScannedWriter.Attach(Factories.Default,scanner,()=>Interlocked.Increment(ref rejections));
            using var writer=factories.CreatePieceWriter(2);
            var settings=new EngineSettingsBuilder{
                DhtEndPoint=null,AllowLocalPeerDiscovery=false,AllowPortForwarding=false,
                ListenEndPoints=new(),CacheDirectory=Path.Combine(root,"cache"),
                AutoSaveLoadDhtCache=false,AutoSaveLoadFastResume=false,AutoSaveLoadMagnetLinkMetadata=false
            }.ToSettings();
            using var engine=new ClientEngine(settings);
            // The engine is never started. The only file writer targets our isolated directory.
            var manager=await engine.AddStreamingAsync(torrent,destination);
            // Inject a storage fault into the stopped, isolated manager. The
            // UI may first poll the status after startup cleanup has finished.
            var diagnostic=new BtProbeStatus();
            diagnostic.Observe(manager);
            var errorProperty=typeof(TorrentManager).GetProperty(nameof(TorrentManager.Error))!;
            errorProperty.SetValue(manager,new Error(Reason.WriteFailure,new IOException()));
            check(diagnostic.StorageFailed,"live startup recognizes a temporary file failure");
            diagnostic.Snapshot(engine,manager);
            errorProperty.SetValue(manager,null);
            check(diagnostic.StorageFailed,"startup preserves the storage error after manager cleanup");
            var file=manager.Files.Single();
            byte[] good=[1,2,3,4,5];
            await writer.WriteAsync(file,0,good);
            await writer.FlushAsync(file);
            check(rejections==0,"AMSI allows a harmless buffer and writer forwards it");
            await writer.CloseAsync(file);
            await CheckAttachmentIsolation(check,root,engine,scanner,file);
            scanner.Dispose();
            bool blocked=false;
            try{await writer.WriteAsync(file,good.Length,good);}
            catch(BtSafetyException){blocked=true;}
            await writer.FlushAsync(file);
            await writer.CloseAsync(file);
            var saved=await File.ReadAllBytesAsync(file.FullPath);
            check(blocked && rejections==1 && saved.SequenceEqual(good),
                "scanner failure calls rejection exactly once and does not write unscanned bytes");

            int callbacks=0;
            using var throwing=BtScannedWriter.Attach(Factories.Default,scanner,()=>
            {callbacks++;throw new InvalidOperationException("test callback");}).CreatePieceWriter(1);
            blocked=false;
            try{await throwing.WriteAsync(file,good.Length,good);}
            catch(BtSafetyException){blocked=true;}
            check(blocked && callbacks==1 && (await File.ReadAllBytesAsync(file.FullPath)).SequenceEqual(good),
                "callback failure cannot bypass or mask a scanner rejection");
        }
        finally
        {
            // This randomly named directory is constructed and checked above.
            if(Directory.Exists(root) && (File.GetAttributes(root)&FileAttributes.ReparsePoint)==0)
                Directory.Delete(root,true);
        }
    }

    private static async Task CheckAttachmentIsolation(Action<bool,string> check,string root,
        ClientEngine engine,BtSafety scanner,ITorrentManagerFile feature)
    {
        var seed=Path.Combine(root,"attachment-seed");
        var destination=Path.Combine(root,"attachment-destination");
        Directory.CreateDirectory(seed);
        Directory.CreateDirectory(destination);
        var attachments=new List<ITorrentManagerFile>();
        foreach(var name in new[]{"setup.exe","shortcut.url","alternate.mp4"})
        {
            string source=Path.Combine(seed,name);
            await File.WriteAllBytesAsync(source,new byte[20*1024]);
            var metadata=await new TorrentCreator(TorrentType.V1Only).CreateAsync(new TorrentFileSource(source));
            var manager=await engine.AddStreamingAsync(MonoTorrent.Torrent.Load(metadata),destination);
            attachments.Add(manager.Files.Single());
        }
        int rejected=0;
        using var writer=BtScannedWriter.Attach(Factories.Default,scanner,()=>rejected++,f=>ReferenceEquals(f,feature))
            .CreatePieceWriter(2);
        foreach(var attachment in attachments)
        {
            // Write across a page boundary, out of order, leaving an unknown gap.
            await writer.WriteAsync(attachment,16384,new byte[]{3,4});
            await writer.WriteAsync(attachment,16382,new byte[]{1,2});
            byte[] read=new byte[6];
            int count=await writer.ReadAsync(attachment,16382,read);
            check(count==4 && read.Take(4).SequenceEqual(new byte[]{1,2,3,4}),
                "attachment boundary bytes survive out-of-order writes and stop at missing data: "+attachment.Path);
            await writer.CloseAsync(attachment);
            await writer.FlushAsync(attachment);
            check(!await writer.ExistsAsync(attachment),"attachment is never reported as a disk file: "+attachment.Path);
            await writer.MoveAsync(attachment,Path.Combine(destination,"moved-"+Path.GetFileName(attachment.Path)),true);
            Array.Clear(read);
            check(await writer.ReadAsync(attachment,16382,read)==4 && read[3]==4,
                "attachment bytes remain available after close and move: "+attachment.Path);
            check(!File.Exists(attachment.FullPath) && !File.Exists(Path.Combine(destination,"moved-"+Path.GetFileName(attachment.Path))),
                "attachment is neither created nor moved to disk: "+attachment.Path);
        }
        byte[] absent=new byte[1];
        check(await writer.ReadAsync(attachments[0],0,absent)==0 && rejected==0,
            "missing attachment bytes are not fabricated or passed to the scanner");
        bool badOffset=false;
        try{await writer.WriteAsync(attachments[0],attachments[0].Length,new byte[]{1});}
        catch(ArgumentOutOfRangeException){badOffset=true;}
        check(badOffset,"attachment writes past end of file are rejected");
        byte[] featureBytes=[1,2,3,4,5];
        await writer.WriteAsync(feature,0,featureBytes);
        await writer.FlushAsync(feature);
        await writer.CloseAsync(feature);
        check((await File.ReadAllBytesAsync(feature.FullPath)).Take(5).SequenceEqual(featureBytes),
            "selected feature still goes through the scanned disk writer");
    }
}
