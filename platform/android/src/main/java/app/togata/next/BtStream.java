package app.togata.next;

import java.io.*;
import java.nio.file.*;
import java.nio.file.attribute.BasicFileAttributes;
import java.util.*;
import java.util.concurrent.*;
import org.libtorrent4j.*;
import org.libtorrent4j.swig.*;

/** One foreground playback. Native objects stay on one worker, including destruction. */
final class BtStream implements Closeable {
    private static final ExecutorService WORKER=Executors.newSingleThreadExecutor(r->{
        Thread t=new Thread(r,"Togata-BT");t.setDaemon(true);return t;
    });
    private static final long RESERVE=256L<<20;
    private final File cache;
    private final String magnet;
    private final int loopbackPort;
    private volatile boolean closed;
    volatile String error="",stats="正在连接 BT 节点";
    private Video video;
    private int requested=-1,available=-1;
    private final CountDownLatch stopped=new CountDownLatch(1);

    BtStream(File cache,String magnet){this(cache,magnet,0);}
    // An explicit local seed disables trackers, DHT, peer discovery and public listeners.
    BtStream(File cache,String magnet,int loopbackPort){
        this.cache=new File(cache,"bt-playback");this.magnet=magnet;this.loopbackPort=loopbackPort;
        WORKER.execute(this::run);
    }
    @Override public synchronized void close(){closed=true;notifyAll();}
    boolean awaitStop(long seconds)throws InterruptedException{return stopped.await(seconds,TimeUnit.SECONDS);}
    private void check()throws IOException{
        if(closed||Thread.currentThread().isInterrupted())throw new InterruptedIOException();
        if(!error.isEmpty())throw new IOException(error);
    }
    private void sleep(long ms)throws InterruptedIOException{
        try{wait(ms);}catch(InterruptedException ex){Thread.currentThread().interrupt();throw new InterruptedIOException();}
    }
    synchronized Video open()throws IOException{
        check();
        while(video==null){sleep(250);check();}
        return video;
    }
    // No sparse hole may be returned to an extractor, even during a tail-index probe.
    synchronized int permit(long position,int count)throws IOException{
        check();
        if(video==null||position<0||position>=video.length||count<=0)
            throw new IOException("BT 读取位置超出范围");
        int piece=video.piece(position);
        if(requested!=piece){requested=piece;notifyAll();}
        while(available!=piece){sleep(200);check();}
        return (int)Math.min(count,Math.min(video.length-position,
            (piece+1L)*video.block-video.offset-position));
    }

    static final class Video {
        final File file;
        final long offset,length;
        final int block,last;
        Video(File file,long offset,long length,int block){
            this.file=file;this.offset=offset;this.length=length;this.block=block;
            last=piece(length-1);
        }
        int piece(long position){return (int)((offset+position)/block);}
        int end(int first){return Math.min(last,first+Math.min(64,Math.max(3,(16<<20)/block))-1);}
    }
    static Video select(File folder,FileStorage files)throws IOException{
        if(files.numFiles()<1||files.numFiles()>2048||files.numPieces()>500000||
                files.numPieces()<1||files.pieceLength()<16384||files.pieceLength()>(32<<20)||
                files.totalSize()<1||(files.totalSize()-1)/files.pieceLength()+1!=files.numPieces())
            throw new IOException("BT 文件清单超出限制");
        folder=folder.getCanonicalFile();
        Video best=null;
        boolean tie=false;
        Set<String> seen=new HashSet<>();
        for(int i=0;i<files.numFiles();i++){
            String path=files.filePath(i);
            long size=files.fileSize(i),offset=files.fileOffset(i),total=files.totalSize();
            if(size<0||offset<0||offset>total||size>total-offset)
                throw new IOException("BT 文件范围无效");
            File file=new File(folder,path).getCanonicalFile();
            if(files.fileAbsolutePath(i)||files.fileFlags(i).and_(FileStorage.FLAG_SYMLINK.or_(FileStorage.FLAG_EXECUTABLE)).non_zero()
                ||!file.toPath().startsWith(folder.toPath())||file.equals(folder)||path.length()>1024
                ||path.matches("(?s).*[\\p{Cntrl}:].*")||Arrays.asList(path.split("[/\\\\]")).contains(".."))
                throw new IOException("BT 包含不安全的文件路径或属性");
            if(files.padFileAt(i))continue;
            String name=file.getName().toLowerCase(Locale.ROOT);
            if(!seen.add(file.getPath().toLowerCase(Locale.ROOT))||
                name.matches(".*\\.(apk|apks|exe|com|bat|msi|cmd|lnk|scr|ps1|sh|jar|js|vbs|dll|so|dex|html?)$"))
                throw new IOException("BT 包含可执行附件或重复文件");
            if(!name.matches(".*\\.(mp4|m4v|mkv|webm|mov)$")||size<12)continue;
            if(best==null||size>best.length){
                best=new Video(file,files.fileOffset(i),size,files.pieceLength());tie=false;
            }else if(size==best.length)tie=true;
        }
        if(best==null||tie)throw new IOException("未找到唯一的主视频，可改用外部客户端");
        return best;
    }
    static SettingsPack settings(boolean local){
        SettingsPack p=new SettingsPack().connectionsLimit(90).stopTrackerTimeout(1);
        // Completing the read-ahead window must not disconnect the peers needed for a later seek.
        p.setBoolean(settings_pack.bool_types.close_redundant_connections.swigValue(),false);
        p.setInteger(settings_pack.int_types.min_reconnect_time.swigValue(),3);
        p.setInteger(settings_pack.int_types.disk_write_mode.swigValue(),
            settings_pack.mmap_write_mode_t.always_pwrite.swigValue());
        p.setEnableDht(!local);p.setEnableLsd(false);p.setMaxMetadataSize(8<<20);
        p.setBoolean(settings_pack.bool_types.enable_upnp.swigValue(),false);
        p.setBoolean(settings_pack.bool_types.enable_natpmp.swigValue(),false);
        p.setBoolean(settings_pack.bool_types.ssrf_mitigation.swigValue(),true);
        p.listenInterfaces(local?"127.0.0.1:0":"0.0.0.0:0,[::]:0");
        if(!local)p.setDhtBootstrapNodes("router.bittorrent.com:6881,router.utorrent.com:6881,dht.libtorrent.org:25401");
        return p;
    }
    private void run(){
        session engine=null;
        try{
            check();
            clear(cache.toPath());
            if(!cache.mkdirs())throw new IOException("无法创建 BT 缓存");
            File folder=cache.getCanonicalFile();
            boolean local=loopbackPort!=0;
            engine=new session(new SessionParams(settings(local)).swig());
            AddTorrentParams params=AddTorrentParams.parseMagnetUri(magnet);
            params.setSavePath(folder.getPath());
            // Metadata only until the entire manifest has been inspected and priorities installed.
            params.setFlags(params.getFlags().and_(TorrentFlags.AUTO_MANAGED.or_(TorrentFlags.PAUSED).inv())
                .or_(TorrentFlags.UPLOAD_MODE));
            if(local){
                params.setTrackers(Collections.emptyList());
                params.setFlags(params.getFlags().or_(TorrentFlags.DISABLE_PEX).or_(TorrentFlags.DISABLE_DHT));
                params.peers(Collections.singletonList(new TcpEndpoint("127.0.0.1",loopbackPort)));
            }
            error_code ec=new error_code();
            TorrentHandle h=new TorrentHandle(engine.add_torrent(params.swig(),ec));
            if(ec.value()!=0||!h.isValid())throw new IOException("无法启动 BT 任务");
            pump(h,folder);
        }catch(IOException|RuntimeException|LinkageError e){
            synchronized(this){
                if(!closed)error=e.getClass()==IOException.class&&e.getMessage()!=null?e.getMessage():"BT 引擎启动或读取失败";
                notifyAll();
            }
        }finally{
            try{
                try{if(engine!=null)engine.delete();}
                finally{clear(cache.toPath());}
            }catch(IOException|RuntimeException|LinkageError ignored){
                // A later session also removes abandoned cache files before accepting metadata.
            }finally{stopped.countDown();}
        }
    }
    private static void clear(Path dir)throws IOException{
        if(!Files.exists(dir,LinkOption.NOFOLLOW_LINKS))return;
        Files.walkFileTree(dir,new SimpleFileVisitor<Path>(){
            @Override public FileVisitResult visitFile(Path path,BasicFileAttributes attrs)throws IOException{
                Files.delete(path);return FileVisitResult.CONTINUE;
            }
            @Override public FileVisitResult postVisitDirectory(Path path,IOException failure)throws IOException{
                if(failure!=null)throw failure;
                Files.delete(path);return FileVisitResult.CONTINUE;
            }
        });
    }
    private static long now(){return System.nanoTime()/1000000;}
    // havePiece can precede visibility of the write through a separate file descriptor.
    // Check the bytes on disk, including adjacent files and virtual padding at boundaries.
    private final byte[] scratch=new byte[65536];
    private boolean visible(TorrentInfo info,File folder,int piece)throws IOException{
        java.security.MessageDigest digest;
        try{digest=java.security.MessageDigest.getInstance("SHA-1");}
        catch(java.security.NoSuchAlgorithmException impossible){throw new IOException(impossible);}
        FileStorage files=info.files();
        for(FileSlice slice:info.mapBlock(piece,0,info.pieceSize(piece))){
            boolean pad=files.padFileAt(slice.fileIndex());
            if(pad)Arrays.fill(scratch,(byte)0);
            try(RandomAccessFile in=pad?null:new RandomAccessFile(new File(folder,files.filePath(slice.fileIndex())),"r")){
                if(!pad)in.seek(slice.offset());
                for(long left=slice.size();left>0;){
                    check();
                    int n=(int)Math.min(left,scratch.length);
                    if(!pad)in.readFully(scratch,0,n);
                    digest.update(scratch,0,n);left-=n;
                }
            }catch(FileNotFoundException|EOFException pending){return false;}
        }
        return Sha1Hash.fromBytes(digest.digest()).equals(info.hashForPiece(piece));
    }
    private void pump(TorrentHandle h,File folder)throws IOException{
        long deadline=now()+90000,refresh=0;
        int first=-1,end=-1;
        TorrentInfo info=null;
        BitSet verified=new BitSet();
        while(!closed){
            long time=now();
            if(time>=refresh){
                TorrentStatus status=h.status(true);
                if(status.errorCode().getValue()!=0)throw new IOException("BT 传输或写入失败");
                if(folder.getUsableSpace()<RESERVE)throw new IOException("可用空间不足，已停止 BT");
                if(video==null&&status.hasMetadata()&&status.state()!=TorrentStatus.State.CHECKING_FILES
                        &&status.state()!=TorrentStatus.State.CHECKING_RESUME_DATA){
                    info=h.torrentFile();
                    if(info==null||!info.hasV1())throw new IOException("BT 元数据不支持");
                    Video main=select(folder,info.files());
                    Priority[] priorities=new Priority[info.numPieces()];
                    Arrays.fill(priorities,Priority.IGNORE);
                    priorities[main.piece(0)]=Priority.TOP_PRIORITY;
                    h.prioritizePieces(priorities);
                    synchronized(this){video=main;requested=main.piece(0);notifyAll();}
                }
                stats=String.format(Locale.ROOT,"%s · %d 节点 · %.2f MiB/s",
                    video==null?"读取 BT 文件清单":"BT",status.numPeers(),status.downloadPayloadRate()/1048576.0);
                refresh=time+(video==null?250:750);
            }
            int next;
            synchronized(this){next=requested;}
            if(next>=0&&next!=first){
                int limit=video.end(next);
                // Install the new range first to avoid a transient "finished" torrent on seeks.
                for(int i=next;i<=limit;i++){
                    if(i<first||i>end||i==next)h.piecePriority(i,i==next?Priority.TOP_PRIORITY:Priority.DEFAULT);
                    if(i-next<4&&!h.havePiece(i))h.setPieceDeadline(i,(i-next)*450);
                }
                for(int i=first;i>=0&&i<=end;i++)if(i<next||i>limit){
                    h.resetPieceDeadline(i);
                    if(!h.havePiece(i))h.piecePriority(i,Priority.IGNORE);
                }
                if(first<0)h.unsetFlags(TorrentFlags.UPLOAD_MODE);
                first=next;end=limit;deadline=time+60000;
            }
            if(first>=0&&available!=first&&h.havePiece(first)){
                if(verified.get(first)||visible(info,folder,first)){
                    verified.set(first);
                    synchronized(this){available=first;notifyAll();}
                }else h.flushCache();
            }
            if(time>=deadline){
                if(first<0)throw new IOException("BT 文件清单获取超时，请换源");
                if(available!=first)throw new IOException("BT 分片等待超时，请换源");
            }
            synchronized(this){if(!closed&&requested==first)sleep(first<0?150:available==first?500:55);}
        }
    }
}
