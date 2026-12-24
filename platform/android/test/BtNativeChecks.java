package app.togata.next;

import java.io.*;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.*;
import org.libtorrent4j.*;
import org.libtorrent4j.swig.*;

public final class BtNativeChecks {
    static void require(boolean ok,String message){if(!ok)throw new AssertionError(message);}
    static void read(BtStream task,RandomAccessFile src,RandomAccessFile dest,long pos,int size)throws Exception{
        byte[] expected=new byte[size],actual=new byte[size];
        src.seek(pos);src.readFully(expected);dest.seek(pos);
        for(int done=0;done<size;){
            int n=task.permit(pos+done,size-done);
            dest.readFully(actual,done,n);done+=n;
        }
        require(Arrays.equals(expected,actual),"mismatch at "+pos);
        System.out.println("PASS "+size+" bytes at "+pos+" / "+src.length());
    }
    static void manifests(File root)throws Exception{
        int block=2<<20;
        long size=20L<<30;
        FileStorage files=new FileStorage(new file_storage());
        files.addFile("sample/readme.txt",731);
        files.addFile("sample/feature.mkv",size);
        files.pieceLength(block);files.numPieces(10241);
        BtStream.Video video=BtStream.select(root,files);
        require(video.offset==731&&video.length==size&&video.piece(size-1)==10240,"large movie");
        require(video.piece((12L<<30)-731)==6144&&video.end(6144)==6151,"large seek");
        require(video.end(10240)==10240,"last piece");
        files.addFile("sample/duplicate.mp4",size);
        files.numPieces((int)((files.totalSize()-1)/block+1));
        try{BtStream.select(root,files);throw new AssertionError("ambiguous video");}
        catch(IOException expected){require(expected.getMessage().contains("唯一"),"ambiguous");}
        files.addFile("sample/installer.apk",500);
        files.numPieces((int)((files.totalSize()-1)/block+1));
        try{BtStream.select(root,files);throw new AssertionError("executable");}
        catch(IOException expected){require(expected.getMessage().contains("附件"),"attachment");}
        System.out.println("PASS 20 GiB offsets, window limits, ambiguous videos and APK rejection");
    }
    interface Probe {void read(BtStream stream)throws Exception;}
    public static void main(String[] args)throws Exception{
        check(new File(args[0]).getCanonicalFile(),null);
    }
    static void check(File root,Probe probe)throws Exception{
        File cache=new File(root,"bt-playback");
        manifests(root);
        TorrentInfo info=new TorrentInfo(new File(root,"movie.torrent"));
        File seed=new File(root,"seed");
        String magnet="magnet:?xt=urn:btih:"+info.infoHash().toHex();
        session engine=new session(new SessionParams(BtStream.settings(true)).swig());
        try{
            AddTorrentParams params=new AddTorrentParams();
            params.setTorrentInfo(info);params.setSavePath(seed.getPath());
            params.setFlags(params.getFlags().and_(TorrentFlags.PAUSED.or_(TorrentFlags.AUTO_MANAGED).inv()));
            error_code ec=new error_code();
            TorrentHandle h=new TorrentHandle(engine.add_torrent(params.swig(),ec));
            require(ec.value()==0,"cannot seed");
            for(int i=0;i<200&&(!h.status(true).isSeeding()||engine.listen_port()==0);i++)Thread.sleep(50);
            require(h.status(true).isSeeding()&&engine.listen_port()>0,"loopback seeder unavailable");
            BtStream task=new BtStream(root,magnet,engine.listen_port());
            try{
                BtStream.Video video=task.open();
                require(video.offset==731,"multi-file offset");
                try{task.permit(-1,1);throw new AssertionError("negative offset");}catch(IOException expected){}
                try{task.permit(video.length,1);throw new AssertionError("past end");}catch(IOException expected){}
                try{task.permit(0,0);throw new AssertionError("zero count");}catch(IOException expected){}
                if(probe!=null){probe.read(task);return;}
                task.permit(0,1);
                try(RandomAccessFile src=new RandomAccessFile(new File(seed,"movie/film.mp4"),"r");
                    RandomAccessFile dest=new RandomAccessFile(video.file,"r")){
                    read(task,src,dest,0,123456);
                    read(task,src,dest,video.length-174001,174001);
                    Thread.sleep(500);
                    long uploaded=h.status(true).totalPayloadUpload();
                    require(uploaded>0,"unexpected transfer "+uploaded);
                    System.out.println("PASS head and tail with "+uploaded+" bytes uploaded");
                    read(task,src,dest,video.length/2+370,200000);
                    read(task,src,dest,104857,98304);
                    read(task,src,dest,0,Math.toIntExact(video.length));
                }
                java.lang.reflect.Method visible=BtStream.class.getDeclaredMethod(
                    "visible",TorrentInfo.class,File.class,int.class);
                visible.setAccessible(true);
                require((Boolean)visible.invoke(task,info,seed,0),"valid boundary piece rejected");
                try(RandomAccessFile file=new RandomAccessFile(new File(seed,"movie/film.mp4"),"rw")){
                    int first=file.readUnsignedByte();
                    try{
                        file.seek(0);file.write(first^0xff);
                        require(!(Boolean)visible.invoke(task,info,seed,0),"corrupt boundary piece accepted");
                    }finally{file.seek(0);file.write(first);}
                }
                System.out.println("PASS piece integrity, including the preceding file boundary");
            }finally{
                task.close();require(task.awaitStop(8)&&!cache.exists(),"shutdown or cleanup failed");
            }
            BtStream cancel=new BtStream(root,magnet,1);
            try{
                CompletableFuture<Boolean> pending=CompletableFuture.supplyAsync(()->{
                    try{cancel.open();return false;}catch(InterruptedIOException e){return true;}catch(IOException e){return false;}
                });
                Thread.sleep(300);cancel.close();require(pending.get(1,TimeUnit.SECONDS),"cancel failed");
            }finally{cancel.close();require(cancel.awaitStop(8)&&!cache.exists(),"cancel cleanup failed");}
            System.out.println("PASS stop, blocked reader cancellation and cache cleanup");
        }finally{engine.delete();}
    }
}
