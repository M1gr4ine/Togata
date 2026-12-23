package app.togata;

import android.net.ConnectivityManager;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.view.Display;
import android.os.SystemClock;
import android.view.SurfaceView;
import androidx.media3.common.*;
import androidx.media3.datasource.*;
import androidx.media3.datasource.okhttp.OkHttpDataSource;
import androidx.media3.exoplayer.*;
import androidx.media3.exoplayer.hls.*;
import androidx.media3.exoplayer.source.*;
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy;
import java.util.*;
import java.util.concurrent.*;
import androidx.media3.common.text.Cue;
import androidx.media3.common.text.CueGroup;

final class Playback implements Player.Listener {
    final MainActivity a;
    final Library lib;
    final PlayIntent intent=new PlayIntent();
    final Scrub scrub=new Scrub();
    Runnable landing;
    final ExecutorService fetch=Executors.newFixedThreadPool(2);
    final OkHttpDataSource.Factory network=new OkHttpDataSource.Factory(Net.client);
    final List<Source> tracks=new ArrayList<>();
    final Set<String> tried=new HashSet<>();
    final Map<String,Boolean> capability=new HashMap<>();
    MediaCodecInfo[] codecs;
    ExoPlayer player;
    String magnet;
    BtStream bt;
    private void stopBt(){
        if(bt!=null){bt.close();bt=null;}
    }
    Film film;
    Source current;
    int serial, subtitle=-2, subId,localTrack=-1;
    boolean active,started,failed,paused,ready,suspended;
    long preparing,requested,checkpoint,firstFrame;
    String note="",reason="";
    Quality quality=Quality.HD;
    boolean strict,manual,checking,showOffer,announced,verifiedSize;
    long upgradeAt,matchUntil;
    int expectedCut;
    boolean framePending,rejected;
    private void shield(boolean on){
        if(active&&a.page!=null)a.page.shield(on);
    }
    Format checkedFormat;
    final Set<Integer> brokenCaptions=new HashSet<>();
    Quality wanted;
    long wantedUntil;
    Future<?> preparingHls;
    Net.Transfer manifestCall;
    List<Captions.Line> captions=Collections.emptyList(),imported=Collections.emptyList();
    final List<Embedded> embedded=new ArrayList<>();
    String embeddedText="",embeddedChoice="",embeddedLabel="";
    int subtitleOffset;
    boolean waitingExternal;
    Net.Transfer sidecar;
    final CaptionTranslator translation=new CaptionTranslator(this);
    private void cancelSidecar(){
        if(sidecar!=null){sidecar.cancel();sidecar=null;++subId;}
    }
    Stream checkedStream;
    String hlsChoice="";
    HlsSession hls;
    boolean hlsFailed;
    List<HlsText.Track> hlsTracks(){return checkedStream==null?Collections.emptyList():checkedStream.text;}
    final class HlsSession{
        final Net.Transfer transfer=new Net.Transfer();
        final HlsText.Track track;final HlsText.Reader reader;
        Future<?> job;HlsText.Chunk chunk;
        HlsSession(HlsText.Track track){
            this.track=track;reader=new HlsText.Reader(track,checkedStream.seconds,checkedStream.origin,transfer::get);
        }
        void cancel(){transfer.cancel();if(job!=null)job.cancel(true);}
        String at(long time){
            if(!started||paused||suspended||failed||time<0)return "";
            if(chunk!=null&&chunk.covers(time))return Captions.at(chunk.text,time);
            if(job==null){
                job=fetch.submit(()->{
                    try{
                        HlsText.Chunk ready=reader.at(time);
                        a.ui.post(()->{if(hls==this){chunk=ready;job=null;}});
                    }catch(Exception error){
                        a.ui.post(()->{
                            if(hls!=this||player==null)return;
                            hlsFailed=true;
                            if(subtitle==-5)subtitle=-2;
                            selectEmbedded(player.getCurrentTracks());
                            a.notice("在线字幕不可用，可改选其他字幕");
                        });
                    }
                });
            }
            return "";
        }
    }
    private void hlsSelect(HlsText.Track selected){
        if(hls!=null&&hls.track==selected)return;
        if(hls!=null)hls.cancel();
        hls=selected==null?null:new HlsSession(selected);
    }
    private void resetTracks(){
        checkedFormat=null;translation.close();
        if(sidecar!=null){cancelSidecar();waitingExternal=localTrack>=0;}
        hlsSelect(null);checkedStream=null;hlsFailed=false;embedded.clear();embeddedLabel=embeddedText="";
    }
    static final class Embedded {
        final Tracks.Group group;final int index,rank;final String label;
        Embedded(Tracks.Group group,int index,int ordinal){
            this.group=group;this.index=index;Format f=group.getTrackFormat(index);
            String desc=Film.join(f.label,f.language,
                (f.roleFlags&C.ROLE_FLAG_CAPTION)!=0||f.sampleMimeType!=null&&f.sampleMimeType.contains("cea-")?"CC":"");
            // An undeclared TS CEA-608 fallback may be exposed without a single actual cue.
            boolean unconfirmed=f.accessibilityChannel==Format.NO_VALUE&&f.label==null&&f.language==null&&
                f.sampleMimeType!=null&&f.sampleMimeType.contains("cea-");
            label=(desc.isEmpty()?"内封字幕":desc)+(unconfirmed?"  ·  待识别":"")+"  #"+ordinal;
            rank=unconfirmed?5:Captions.rank(desc);
        }
    }
    Playback(MainActivity a,Library l){this.a=a;lib=l;}
    boolean metered(){
        ConnectivityManager cm=a.getSystemService(ConnectivityManager.class);
        return cm==null||cm.isActiveNetworkMetered();
    }
    boolean supported(Source s){
        if(s.w<=0||s.h<=0)return true;
        String codecName=s.codec.toUpperCase(Locale.ROOT);
        String mime=codecName.contains("265")||codecName.contains("HEVC")?MimeTypes.VIDEO_H265:
            codecName.contains("VP9")?MimeTypes.VIDEO_VP9:codecName.contains("VP8")?MimeTypes.VIDEO_VP8:
            codecName.contains("AV1")?MimeTypes.VIDEO_AV1:MimeTypes.VIDEO_H264;
        double rate=s.data.optDouble("fps",film.id.equals("big-buck-bunny")&&s.w>=3840&&mime.equals(MimeTypes.VIDEO_H264)?60:24);
        boolean ac3=s.data.optString("audioCodec").equalsIgnoreCase("AC-3");
        boolean pq=s.data.optString("hdr").equalsIgnoreCase("PQ"),deep=pq||s.data.optInt("bitDepth")>8;
        String key=mime+s.w+"x"+s.h+"@"+rate+"-"+deep+pq+ac3;
        if(capability.containsKey(key))return capability.get(key);
        boolean ok=false;
        try{
            if(codecs==null)codecs=new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos();
            if(ac3&&!audioAvailable(MimeTypes.AUDIO_AC3))return false;
            if(pq&&!hdrAvailable())return false;
            for(MediaCodecInfo codec:codecs){
                if(codec.isEncoder())continue;
                if(s.score()>=2160){
                    String name=codec.getName().toLowerCase(Locale.ROOT);
                    boolean software=android.os.Build.VERSION.SDK_INT>=29?!codec.isHardwareAccelerated():
                        name.startsWith("omx.google.")||name.startsWith("c2.android.")||name.contains(".sw.");
                    if(software)continue;
                }
                try{
                    MediaCodecInfo.CodecCapabilities caps=codec.getCapabilitiesForType(mime);
                    if(deep&&!deepColor(mime,caps))continue;
                    MediaCodecInfo.VideoCapabilities vc=caps.getVideoCapabilities();
                    if(vc!=null&&vc.areSizeAndRateSupported(s.w,s.h,rate)){ok=true;break;}
                }catch(IllegalArgumentException ignored){}
            }
        }catch(RuntimeException e){ok=s.score()<2160;}
        capability.put(key,ok);return ok;
    }
    private boolean audioAvailable(String mime){
        for(MediaCodecInfo c:codecs)if(!c.isEncoder())for(String type:c.getSupportedTypes())if(type.equalsIgnoreCase(mime))return true;
        return false;
    }
    private boolean hdrAvailable(){
        Display.HdrCapabilities hdr=a.getWindowManager().getDefaultDisplay().getHdrCapabilities();
        if(hdr!=null)for(int type:hdr.getSupportedHdrTypes())if(type==Display.HdrCapabilities.HDR_TYPE_HDR10)return true;
        return false;
    }
    private boolean deepColor(String mime,MediaCodecInfo.CodecCapabilities caps){
        for(MediaCodecInfo.CodecProfileLevel level:caps.profileLevels){
            int p=level.profile;
            if(MimeTypes.VIDEO_AV1.equals(mime)&&(p==MediaCodecInfo.CodecProfileLevel.AV1ProfileMain10||
                p==MediaCodecInfo.CodecProfileLevel.AV1ProfileMain10HDR10||p==MediaCodecInfo.CodecProfileLevel.AV1ProfileMain10HDR10Plus))return true;
            if(MimeTypes.VIDEO_H265.equals(mime)&&(p==MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10||
                p==MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10||p==MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10Plus))return true;
            if(MimeTypes.VIDEO_VP9.equals(mime)&&(p==MediaCodecInfo.CodecProfileLevel.VP9Profile2||
                p==MediaCodecInfo.CodecProfileLevel.VP9Profile2HDR||p==MediaCodecInfo.CodecProfileLevel.VP9Profile2HDR10Plus))return true;
        }
        return false;
    }
    void warm(Film focus){
        if(active)return;
        if(!lib.prefs.getBoolean("warm",true)||metered()){release();return;}
        select(focus,false,null,null);
    }
    boolean reuseOrPrepare(Film f,Quality once){
        Quality requestedGrade=once==null?lib.quality():once;
        boolean fixed=once==null?lib.fixedQuality():once!=Quality.AUTO;
        // A home preload could be for another grade, even when the film is identical.
        if(film==f&&player!=null&&!failed&&current!=null&&quality==requestedGrade&&strict==fixed
                &&(once==null||once.listed(f,current)))return true;
        release();
        film=f;quality=requestedGrade;strict=fixed;tracks.addAll(f.sources);
        if(once!=null)tracks.removeIf(s->once.matches(s)&&!once.listed(f,s));
        sortTracks();return false;
    }
    // A confirmed magnet is independent of the HTTP catalogue's fixed-grade filter.
    void prepareBt(Film f,String link){
        release();
        film=f;magnet=link;manual=true;quality=Quality.AUTO;strict=false;
        tracks.addAll(f.sources);
    }
    void select(Film f,boolean show,SurfaceView screen,Quality once){
        select(f,show,screen,once,null);
    }
    void select(Film f,boolean show,SurfaceView screen,Quality once,String link){
        boolean reuse=link==null&&reuseOrPrepare(f,once);
        if(link!=null)prepareBt(f,link);
        if(!reuse){
            player=new ExoPlayer.Builder(a)
                .setLoadControl(new DefaultLoadControl.Builder().setBufferDurationsMs(5000,18000,450,1100)
                    .setTargetBufferBytes(16*1024*1024).build())
                .setAudioAttributes(new AudioAttributes.Builder().setUsage(C.USAGE_MEDIA)
                    .setContentType(C.AUDIO_CONTENT_TYPE_MOVIE).build(),true)
                .setHandleAudioBecomingNoisy(true).build();
            player.setSeekParameters(new SeekParameters(1000000L,500000L));
            player.addListener(this);
        }
        active=show;intent.start(show);
        if(show){
            requested=SystemClock.elapsedRealtime();firstFrame=0;
            shield(checking);player.setVideoSurfaceView(screen);
            subtitleOffset=lib.prefs.getInt("subOffset/"+f.key(),0);
            loadSubtitle(lib.prefs.getInt("sub/"+f.key(),-2));
        }
        if(!reuse){
            if(magnet!=null){
                play(tracks.get(0),0);
                return;
            }
            int savedCut=lib.edition(f);
            long resume=lib.position(f);
            Source first=quality.best(tracks,strict,s->canTry(s)&&
                (resume==0||savedCut==0||Source.aligned(length(s),savedCut)));
            if(first==null)first=quality.best(tracks,strict,this::canTry);
            if(first==null&&strict&&once==null)first=unknown();
            if(first==null){
                current=tracks.get(0);checkpoint=resume;unavailable("没有兼容的 "+quality.label+" 线路");
            }else{
                boolean same=savedCut==0||Source.aligned(length(first),savedCut);
                if(!same&&resume>0&&show)a.notice("版本片长不同，从头播放");
                play(first,same?resume:0);
            }
        }else if(show){
            preparing=SystemClock.elapsedRealtime();
            if(!checking)player.play();
        }
    }
    private void sortTracks(){quality.sort(tracks,film.seconds);}
    int length(Source s){return s.duration(s.community()?0:film.seconds);}
    boolean canTry(Source s){
        return (s.offline()||supported(s))&&usable(s)&&(film.sources.isEmpty()||!s.conflicts(film.sources.get(0)));
    }
    boolean compatible(Source s){
        if(current.conflicts(s))return false;
        return sameCut(s)||!started&&position()==0&&(!current.url.equals(s.url)||!s.hls());
    }
    private Source unknown(){
        for(Source s:tracks)if(!tried.contains(s.key())&&s.score()==0&&canTry(s)
            &&(current==null||compatible(s)))return s;
        return null;
    }
    private boolean available(Source s){
        return !tried.contains(s.key())&&canTry(s)&&compatible(s);
    }
    private void unavailable(String why){
        if(active&&a.page!=null)a.page.subtitleMenu.cancelImport();
        ++serial;checkpoint=position();stopBt();cancelHls();resetTracks();clearSeek();
        failed=true;ready=started=checking=framePending=false;shield(true);player.stop();player.clearMediaItems();
        reason=why;note=why;
        matchUntil=SystemClock.elapsedRealtime()+8000;
        showOffer=active;
    }
    private void cancelHls(){
        if(manifestCall!=null)manifestCall.cancel();
        manifestCall=null;
        if(preparingHls!=null)preparingHls.cancel(true);
        preparingHls=null;
    }
    boolean sameCut(Source other){
        if(current==other)return true;
        if(current.conflicts(other))return false;
        return Source.aligned(length(current),length(other));
    }
    void addVerified(Film extra){
        if(magnet!=null||!active||paused||suspended||!a.discovery.enabled()||!film.key().equals(extra.key())
                ||!MovieQuery.validYear(extra.year))return;
        boolean added=false;
        for(Source s:extra.sources){
            if(!s.verified(System.currentTimeMillis())||film.seconds>0&&!Source.sameCut(film.seconds,s.duration(0))
                    ||tracks.stream().anyMatch(s::conflicts))continue;
            int index=-1;
            for(int i=0;i<tracks.size();i++)if(s.key().equals(tracks.get(i).key())){index=i;break;}
            if(index<0)tracks.add(s);
            else if(tracks.get(index).community()&&(tracks.get(index)!=current||failed)){
                if(tracks.get(index)==current)current=s;
                tracks.set(index,s);
            }
            else continue;
            added=true;
        }
        if(added){
            sortTracks();film=film.merge(extra);
            if(wanted!=null||manual)return;
            if(failed&&wantsPlayback()&&showOffer)fallback();
            else if(upgradeAt==0)upgradeAt=SystemClock.elapsedRealtime()+650;
        }
    }
    boolean wantsPlayback(){return intent.wantsPlayback(active,paused,suspended);}
    private boolean usable(Source s){
        return !s.community()||a.discovery.enabled()&&s.verified(System.currentTimeMillis());
    }
    static final class AudioTrack{
        final TrackGroup group;final int index;
        final String label;final boolean active;
        AudioTrack(Tracks.Group g,int i,int order){
            group=g.getMediaTrackGroup();index=i;active=g.isTrackSelected(i);
            Format format=g.getTrackFormat(i);
            String language=format.language;
            if(language==null||language.equals("und"))language="";
            if(!language.isEmpty()){
                Locale lang=Locale.forLanguageTag(language);
                String name=lang.getDisplayName(Locale.SIMPLIFIED_CHINESE);
                if(!name.isEmpty())language=name;
            }
            String codec=format.sampleMimeType==null?"":format.sampleMimeType.replace("audio/","").toUpperCase(Locale.ROOT);
            if(codec.equals("MP4A-LATM"))codec="AAC";
            String desc=Film.join(format.label,language,format.channelCount>0?format.channelCount+" 声道":"",codec);
            label=Film.join("音轨 "+order,desc);
        }
    }
    static List<AudioTrack> audioTracks(Tracks tracks){
        List<AudioTrack> audio=new ArrayList<>();
        for(Tracks.Group g:tracks.getGroups())if(g.getType()==C.TRACK_TYPE_AUDIO){
            for(int i=0;i<g.length;i++)if(g.isTrackSupported(i))audio.add(new AudioTrack(g,i,audio.size()+1));
        }
        return audio;
    }
    boolean manualAudio(){
        if(player==null)return false;
        for(TrackGroup g:player.getTrackSelectionParameters().overrides.keySet())
            if(g.type==C.TRACK_TYPE_AUDIO)return true;
        return false;
    }
    boolean chooseAudio(AudioTrack selected){
        if(player==null||suspended||paused)return false;
        if(selected!=null&&audioTracks(player.getCurrentTracks()).stream().noneMatch(t->
            t.index==selected.index&&t.group.equals(selected.group)))return false;
        TrackSelectionParameters.Builder change=player.getTrackSelectionParameters().buildUpon()
            .clearOverridesOfType(C.TRACK_TYPE_AUDIO).setTrackTypeDisabled(C.TRACK_TYPE_AUDIO,false);
        if(selected!=null)change.setOverrideForType(new TrackSelectionOverride(selected.group,selected.index));
        player.setTrackSelectionParameters(change.build());return true;
    }
    void toggle(){
        if(player==null||paused)return;
        if(failed&&strict){intent.start(true);a.page.sources();return;}
        if(!failed&&!suspended&&player.getPlaybackState()!=Player.STATE_ENDED&&wantsPlayback()){
            intent.pause();player.pause();return;
        }
        if((failed||suspended)&&!usable(current)){
            Film retry=film.bookmark();
            a.closePlayer();a.open(retry);return;
        }
        intent.start(true);preparing=SystemClock.elapsedRealtime();
        if(failed||suspended){
            tried.clear();play(current,position());
        }
        else{
            if(player.getPlaybackState()==Player.STATE_ENDED){clearSeek();player.seekTo(0);}
            if(!checking)player.play();
        }
    }
    void play(Source s,long pos){
        stopBt();clearSeek();cancelHls();
        if(suspended){suspended=false;loadSubtitle(subtitle);}
        if(current!=null&&current!=s){
            player.setTrackSelectionParameters(player.getTrackSelectionParameters().buildUpon().clearOverridesOfType(C.TRACK_TYPE_AUDIO).build());
        }
        expectedCut=current!=null&&current!=s&&sameCut(s)?length(current):
            pos>0&&current==null?lib.edition(film):0;
        int id=++serial;current=s;tried.add(s.key());
        checking=strict||expectedCut>0;showOffer=verifiedSize=rejected=framePending=false;reason="";
        shield(checking);
        resetTracks();
        preparing=SystemClock.elapsedRealtime();checkpoint=pos;started=ready=failed=false;
        note="正在缓冲";player.setPlayWhenReady(false);player.stop();player.clearMediaItems();
        if(magnet!=null){
            bt=new BtStream(a.getCacheDir(),magnet);
            prepare(s,pos,null);
        }else if(s.hls()){
            note="正在检查线路";
            Net.Transfer request=manifestCall=new Net.Transfer();
            preparingHls=fetch.submit(()->{
                try{
                    Stream stream=Stream.open(s,request::get);
                    a.ui.post(()->{
                        if(serial!=id)return;
                        if(length(s)>0&&!Source.sameCut(length(s),stream.seconds)){fallback();return;}
                        if(stream.w>0&&!measure(stream.w,stream.h,stream.seconds))return;
                        prepare(s,checkpoint,stream);
                    });
                }catch(Exception ex){a.ui.post(()->{if(serial==id)fallback();});}
            });
        }else prepare(s,pos,null);
    }
    private void prepare(Source s,long pos,Stream checked){
        MediaItem item=MediaItem.fromUri(s.offline()?"asset:///"+s.url:s.url);
        DefaultLoadErrorHandlingPolicy retry=new DefaultLoadErrorHandlingPolicy(1);
        MediaSource media;
        if(bt!=null){
            BtStream session=bt;
            media=new ProgressiveMediaSource.Factory(()->new BtDataSource(session))
                .setLoadErrorHandlingPolicy(new DefaultLoadErrorHandlingPolicy(0))
                .createMediaSource(item);
        }else if(checked!=null){
            checkedStream=checked;
            HlsDataSourceFactory guard=type->{
                if(type==C.DATA_TYPE_MANIFEST)
                    return new ByteArrayDataSource(uri->checked.playlist(s.url,uri.toString()));
                if(type==C.DATA_TYPE_MEDIA)return network.createDataSource();
                return new ByteArrayDataSource(uri->{throw new java.io.IOException("非明文视频分片");});
            };
            media=new HlsMediaSource.Factory(guard).setLoadErrorHandlingPolicy(retry).createMediaSource(item);
        }else{
            DataSource.Factory data=s.offline()?new DefaultDataSource.Factory(a,network):network;
            media=new ProgressiveMediaSource.Factory(data).setLoadErrorHandlingPolicy(retry).createMediaSource(item);
        }
        player.setTrackSelectionParameters(player.getTrackSelectionParameters().buildUpon()
            .clearOverridesOfType(C.TRACK_TYPE_TEXT).setTrackTypeDisabled(C.TRACK_TYPE_TEXT,true).build());
        note="正在缓冲";player.setMediaSource(media,pos);player.prepare();
        player.setPlayWhenReady(!checking&&wantsPlayback());
    }
    // Re-evaluate the selected track before releasing a fixed-grade playback gate.
    // A late format correction must also invalidate an earlier optimistic estimate.
    boolean measure(int width,int height,int seconds){
        if(rejected||Quality.grade(width,height)==0)return false;
        if(seconds>0&&((expectedCut>0&&!Source.aligned(expectedCut,seconds))
                ||current.community()&&length(current)>0&&!Source.sameCut(length(current),seconds)
                ||checkedStream!=null&&Math.abs(checkedStream.seconds-seconds)>12)){
            return reject("实际片长与原版本不符，已停止切换");
        }
        if(current.w!=width||current.h!=height||seconds>0&&seconds!=length(current)){
            Source updated=current.measured(width,height,seconds);
            int i=tracks.indexOf(current);
            if(i>=0)tracks.set(i,updated);
            current=updated;sortTracks();
            if(!manual)upgradeAt=SystemClock.elapsedRealtime()+650;
        }
        if(strict&&!quality.matches(current)){
            return reject("实际画质为 "+current.quality()+"，未匹配 "+quality.label);
        }
        return true;
    }
    private boolean reject(String why){
        int id=serial;reason=why;
        rejected=checking=true;shield(true);player.setPlayWhenReady(false);
        a.ui.post(()->{if(id==serial)fallback();});return false;
    }
    private void measured(int width,int height){
        if(player==null||failed||suspended||current==null||player.getMediaItemCount()==0)return;
        long ms=player.getDuration();
        int seconds=ms>0&&ms<=86400000?(int)Math.round(ms/1000.0):0;
        if(!measure(width,height,seconds))return;
        verifiedSize=true;
        if(expectedCut>0&&seconds==0)return;
        if(checking){
            checking=false;player.setPlayWhenReady(wantsPlayback());
            if(framePending)acceptFrame();
        }
    }
    @Override public void onVideoSizeChanged(VideoSize size){
        if(active&&a.page!=null)a.page.fitVideo(size);
        measured(size.width,size.height);
    }
    String qualityName(){
        if(failed)return "选源";
        if(checking)return "核验中";
        String value=current.quality();return value.isEmpty()?"选源":value;
    }
    boolean pickQuality(Quality q){
        wanted=null;
        if(tryQuality(q))return true;
        boolean pending=a.discovery.remaining>0||a.tab==3&&a.done<a.online;
        if(!a.foreground||!a.discovery.enabled()||(!pending&&!film.community()))return false;
        wanted=q;wantedUntil=SystemClock.elapsedRealtime()+12000;
        if(!pending)a.discovery.supplement(film.preview(),q);
        a.notice("正在匹配 "+q.label+"，请稍候");
        return true;
    }
    boolean tryQuality(Quality q){
        if(paused||player==null)return false;
        List<Source> ordered=new ArrayList<>(tracks);q.sort(ordered,film.seconds);
        Source selected=q.best(ordered,true,s->(s==current&&!failed&&!suspended||canTry(s))
            &&compatible(s));
        if(selected==null)return false;
        quality=q;strict=q!=Quality.AUTO;manual=false;upgradeAt=0;wanted=null;
        tried.clear();sortTracks();announced=false;
        if(current==selected&&!failed&&!suspended&&!checking&&(!strict||verifiedSize)){
            tried.add(current.key());return true;
        }
        play(selected,position());return true;
    }
    void switchTo(int n){
        if(n<0||n>=tracks.size()||paused||player==null)return;
        Source selected=tracks.get(n);
        if(!usable(selected)&&!(selected==current&&!failed&&!suspended)){
            if(a.discovery.enabled()){
                a.notice("正在重新核验，请稍后再选");
                a.discovery.supplement(film.preview());
            }else a.notice("社区搜索已关闭");
            return;
        }
        if(current.conflicts(selected)){
            a.notice("同一清单片长不一致，无法切换");return;
        }
        manual=true;strict=false;upgradeAt=0;wanted=null;
        if(selected==current&&!failed&&!suspended&&!checking)return;
        boolean same=sameCut(selected);
        if(!same)a.notice("版本时长不同，从头播放");
        tried.clear();play(selected,same?position():0);
    }
    void fallback(){
        if(paused||suspended||player==null)return;
        long pos=position();
        if(manual){
            if(!failed)unavailable(reason.isEmpty()?"所选线路不可用，请重新选择":reason);
            return;
        }
        Source next=quality.best(tracks,strict,this::available);
        if(next==null&&strict&&!started&&pos==0)next=unknown();
        if(next!=null){
            if(active)a.notice("正在切换到 "+Film.join(next.provider(),next.quality()));
            play(next,pos);return;
        }
        if(!failed)unavailable(reason.isEmpty()?(strict?quality.label+" 线路不可用":"暂无可播放线路"):reason);
    }
    long position(){
        // A newly prepared trailer or wrong edition may clamp the player's seek.
        // Keep the last accepted position while the candidate is being checked.
        long actual=player!=null&&ready&&!checking?player.getCurrentPosition():checkpoint;
        return scrub.visible(actual,SystemClock.elapsedRealtime());
    }
    private void clearSeek(){
        if(landing!=null)a.ui.removeCallbacks(landing);
        landing=null;scrub.clear();
    }
    boolean seekable(){
        return magnet==null||player!=null&&player.isCurrentMediaItemSeekable();
    }
    void beginSeek(){translation.seek();clearSeek();}
    void seek(long ms){
        if(!active||player==null||paused||!seekable())return;
        if(landing!=null)a.ui.removeCallbacks(landing);
        preparing=SystemClock.elapsedRealtime();
        translation.seek();checkpoint=Math.max(0,ms);
        int ticket=scrub.request(checkpoint);
        landing=()->{
            long target=scrub.send(ticket,SystemClock.elapsedRealtime());
            if(target<0||player==null||paused||suspended)return;
            if(player.getMediaItemCount()>0){
                preparing=SystemClock.elapsedRealtime();player.seekTo(target);
            }
        };
        a.ui.postDelayed(landing,Scrub.SETTLE_MS);
    }
    void record(){
        if(!active||player==null||!started||suspended)return;
        long pos=position(),d=player.getDuration();
        lib.save(film,d>0&&d-pos<2500?0:pos,length(current));
    }
    void suspend(){
        if(player==null)return;
        stopBt();record();checkpoint=position();clearSeek();cancelHls();++serial;++subId;
        wanted=null;intent.pause();paused=suspended=true;ready=started=failed=false;resetTracks();
        player.pause();player.stop();player.clearMediaItems();
        note="点按播放继续";
    }
    void release(){
        stopBt();magnet=null;intent.pause();record();clearSeek();cancelHls();++serial;++subId;
        wanted=null;manual=checking=showOffer=verifiedSize=announced=rejected=framePending=false;upgradeAt=0;reason="";
        if(player!=null){player.removeListener(this);player.release();player=null;}
        film=null;active=started=ready=failed=paused=suspended=false;current=null;
        tracks.clear();tried.clear();
        captions=imported=Collections.emptyList();resetTracks();embeddedChoice=hlsChoice="";
        subtitle=-2;localTrack=-1;waitingExternal=false;brokenCaptions.clear();
    }
    @Override public void onRenderedFirstFrame(){
        if(!active||paused||suspended||film==null||failed)return;
        VideoSize video=player.getVideoSize();
        if(video.width>0)onVideoSizeChanged(video);
        if(checking){framePending=true;return;}
        acceptFrame();
    }
    private void acceptFrame(){
        if(!active||paused||suspended||film==null||failed||rejected)return;
        framePending=false;shield(false);
        if(!announced&&!manual&&!strict&&!quality.matches(current)&&!current.quality().isEmpty()){
            announced=true;a.notice("优先 "+quality.label+"，当前可用 "+current.quality());
        }
        if(firstFrame==0)firstFrame=Math.max(1,SystemClock.elapsedRealtime()-requested);
        if(!started){lib.watched(film);started=true;selectEmbedded(player.getCurrentTracks());}
        if(waitingExternal&&embeddedLabel.isEmpty()&&hls==null)readSidecar();
    }
    @Override public void onPlaybackStateChanged(int state){
        if(failed||suspended)return;
        if(state==Player.STATE_READY){
            ready=true;
            if(checking&&verifiedSize&&expectedCut>0)measured(current.w,current.h);
            note=checking?"正在核对画质":"";
        }
        if(state==Player.STATE_ENDED){
            record();note="已播完";
            if(bt!=null){stopBt();checkpoint=0;suspended=true;ready=started=false;}
        }
        if(state==Player.STATE_BUFFERING){preparing=SystemClock.elapsedRealtime();note="正在缓冲";}
    }
    @Override public void onPlayWhenReadyChanged(boolean ready,int reason){
        if(!ready)translation.pause();
        if(!ready&&(reason==Player.PLAY_WHEN_READY_CHANGE_REASON_AUDIO_FOCUS_LOSS||
            reason==Player.PLAY_WHEN_READY_CHANGE_REASON_AUDIO_BECOMING_NOISY||
            reason==Player.PLAY_WHEN_READY_CHANGE_REASON_REMOTE))intent.pause();
    }
    @Override public void onPlaybackSuppressionReasonChanged(int reason){
        if(reason==Player.PLAYBACK_SUPPRESSION_REASON_TRANSIENT_AUDIO_FOCUS_LOSS&&player!=null){
            intent.pause();player.pause();
        }
    }
    @Override public void onPlayerError(PlaybackException error){
        if(bt!=null)reason=bt.error.isEmpty()?"BT 读取或解码失败，请重试或换源":bt.error;
        int id=serial;a.ui.post(()->{if(id==serial)fallback();});
    }
    @Override public void onTracksChanged(Tracks t){
        if(t.isEmpty()||failed||suspended||player==null)return;
        for(Tracks.Group g:t.getGroups())if(g.getType()==C.TRACK_TYPE_VIDEO&&g.isSelected()){
            for(int i=0;i<g.length;i++)if(g.isTrackSelected(i)){
                Format selected=g.getTrackFormat(i);
                // A replacement video track can arrive after an audio or stream change.
                // Don't overwrite a decoder correction when the video format is unchanged.
                if(!selected.equals(checkedFormat)){
                    checkedFormat=selected;
                    // Before first output, the decoder can still correct the container dimensions.
                    if(!strict||verifiedSize)measured(selected.width,selected.height);
                }
                break;
            }
        }
        if(!active||suspended)return;
        selectEmbedded(t);
        boolean noAudio=t.containsType(C.TRACK_TYPE_AUDIO)&&!t.isTypeSupported(C.TRACK_TYPE_AUDIO,true);
        boolean noVideo=t.containsType(C.TRACK_TYPE_VIDEO)&&!t.isTypeSupported(C.TRACK_TYPE_VIDEO,true);
        if(noVideo||!t.containsType(C.TRACK_TYPE_VIDEO))reject("这条线路的视频编码不受支持");
        else if(noAudio&&!manual&&tracks.stream().anyMatch(s->(!strict||quality.matches(s))&&available(s)))
            reject("这条线路的音轨不受支持");
        else if(noAudio)note="音轨不受支持，可手动换源";
    }
    void stall(){
        if(player==null||paused||suspended)return;
        long now=SystemClock.elapsedRealtime();
        boolean pending=a.discovery.remaining>0||a.tab==3&&a.done<a.online;
        if(wanted!=null){
            Quality q=wanted;
            if(tryQuality(q)){wanted=null;return;}
            if(!pending||now>=wantedUntil){
                wanted=null;
                a.page.sources("暂未找到可用的 "+q.label+" 同版本线路");
            }
        }
        if(failed){
            if(showOffer){
                if(pending&&now<matchUntil){note="正在匹配 "+quality.label;return;}
                showOffer=false;note=reason;
                if(pending)reason+="，部分线路仍在检查";
                a.page.sources();
            }
            return;
        }
        if(bt!=null){
            if(!bt.error.isEmpty()){unavailable(bt.error);return;}
            if(player.getPlaybackState()==Player.STATE_BUFFERING)note=bt.stats;
            else if(ready&&!seekable())note="此版本无可用定位索引，暂时只能顺序播放";
            return;
        }
        if(!wantsPlayback()||player.getPlaybackState()==Player.STATE_ENDED)return;
        if(wanted==null&&!manual&&upgradeAt!=0&&now>=upgradeAt){
            upgradeAt=0;
            Source next=quality.best(tracks,strict,s->available(s)&&sameCut(s));
            if(quality.upgrade(current,next)){
                tried.remove(current.key());
                a.notice("已匹配 "+next.quality()+"，正在切换");
                play(next,position());return;
            }
        }
        if(player.getPlaybackState()==Player.STATE_BUFFERING||checking||preparingHls!=null&&!ready){
            long waited=now-preparing;
            if(waited>5000)note="线路较慢，可换源";
            if(waited>11000){
                reason="线路响应超时";
                fallback();
            }
        }
    }
    // -2 automatic, -1 off, -3 file, -4 embedded label, -5 HLS WebVTT, nonnegative sidecar index.
    void loadSubtitle(int index){
        translation.close();cancelSidecar();++subId;waitingExternal=false;captions=Collections.emptyList();
        subtitle=index>=film.subtitles.size()?-2:index;
        if(index==-5||index==-2)hlsFailed=false;
        if(subtitle==-2)brokenCaptions.clear();
        else if(subtitle>=0)brokenCaptions.remove(subtitle);
        localTrack=subtitle==-2||subtitle==-4||subtitle==-5?Captions.preferred(film.subtitles,brokenCaptions):subtitle;
        if(subtitle==-3)captions=imported;
        if(localTrack>=0)waitingExternal=true;
        selectEmbedded(player.getCurrentTracks());
        if(waitingExternal&&embeddedLabel.isEmpty()&&hls==null)readSidecar();
    }
    private void readSidecar(){
        if(localTrack<0||localTrack>=film.subtitles.size())return;
        Source track=film.subtitles.get(localTrack);
        String url=track.url;
        boolean bundled=url.startsWith("subtitles/");
        if(!bundled&&!started)return;
        waitingExternal=false;final int id=++subId;
        String movie=bundled?null:SubtitlePolicy.origin(a.catalog,film,url);
        Net.Transfer request=bundled?null:(sidecar=new Net.Transfer());
        fetch.submit(()->{
            try{
                byte[] bytes;
                if(bundled){
                    try(java.io.InputStream in=a.getAssets().open(url)){bytes=Net.read(in,Captions.MAX,false);}
                }else bytes=request.sidecar(movie,url).data;
                List<Captions.Line> parsed=Captions.parse(Captions.decode(bytes,track));
                a.ui.post(()->{if(subId==id){sidecar=null;captions=parsed;}});
            }catch(Exception ex){
                a.ui.post(()->{if(subId==id&&player!=null){
                    sidecar=null;translation.close();brokenCaptions.add(localTrack);subtitle=-2;
                    localTrack=Captions.preferred(film.subtitles,brokenCaptions);
                    waitingExternal=localTrack>=0;selectEmbedded(player.getCurrentTracks());
                    boolean alternative=localTrack>=0||hls!=null||!embeddedLabel.isEmpty();
                    a.notice(alternative?"字幕不可用，已改选 "+subtitleName():"字幕读取失败，可导入本地字幕");
                }});
            }
        });
    }
    private void selectEmbedded(Tracks tracks){
        embedded.clear();Embedded best=null;
        int score=99;
        if(localTrack>=0){
            Source s=film.subtitles.get(localTrack);score=Captions.rank(s.label+" "+s.data.optString("language"));
        }
        boolean choose=subtitle==-2||subtitle==-4||subtitle==-5;
        HlsText.Track web=null;
        if(choose&&!hlsFailed)for(HlsText.Track t:hlsTracks()){
            int rank=subtitle==-5&&t.label.equals(hlsChoice)?-1:t.rank;
            if(rank<score){web=t;score=rank;}
        }
        for(Tracks.Group group:tracks.getGroups())if(group.getType()==C.TRACK_TYPE_TEXT){
            for(int i=0;i<group.length;i++)if(group.isTrackSupported(i)){
                Embedded t=new Embedded(group,i,embedded.size()+1);embedded.add(t);
                int rank=subtitle==-4&&t.label.equals(embeddedChoice)?-1:t.rank;
                if(choose&&rank<score){best=t;score=rank;web=null;}
            }
        }
        hlsSelect(web);
        String label=best==null?"":best.label;
        if(!embeddedLabel.equals(label)){embeddedText="";embeddedLabel=label;}
        TrackSelectionParameters before=player.getTrackSelectionParameters();
        // Never force an unused renderer to download or decode subtitles.
        TrackSelectionParameters.Builder builder=before.buildUpon().clearOverridesOfType(C.TRACK_TYPE_TEXT)
            .setTrackTypeDisabled(C.TRACK_TYPE_TEXT,best==null||!started)
            .setPreferredTextLanguages("zh-Hans","zh-CN","zh-Hant","zh","en");
        if(best!=null)builder.setOverrideForType(new TrackSelectionOverride(best.group.getMediaTrackGroup(),best.index));
        TrackSelectionParameters after=builder.build();
        if(!before.equals(after))player.setTrackSelectionParameters(after);
        else if(best!=null)onCues(player.getCurrentCues());
        if(best==null&&hls==null&&waitingExternal&&started)readSidecar();
    }
    @Override public void onCues(CueGroup cues){
        if(!active||embeddedLabel.isEmpty())return;
        StringJoiner text=new StringJoiner("\n");
        for(Cue cue:cues.cues)if(cue.text!=null&&cue.text.length()>0)text.add(cue.text);
        embeddedText=text.toString();
    }
    String subtitleName(){
        if(hls!=null)return hls.track.label;
        if(!embeddedLabel.isEmpty())return embeddedLabel;
        if(subtitle==-3)return "本地字幕";
        if(localTrack>=0)return film.subtitles.get(localTrack).label;
        return subtitle==-1?"字幕关":"字幕";
    }
    boolean nativeChinese(){
        for(int i=0;i<film.subtitles.size();i++){
            Source t=film.subtitles.get(i);
            if(!brokenCaptions.contains(i)&&Captions.rank(t.label+" "+t.data.optString("language"))<2)return true;
        }
        return embedded.stream().anyMatch(t->t.rank<2)||!hlsFailed&&hlsTracks().stream().anyMatch(t->t.rank<2);
    }
    String language(){
        if(hls!=null)return SubtitlePolicy.language(hls.track.lang,hls.track.name);
        if(!embeddedLabel.isEmpty()){
            for(Embedded t:embedded)if(t.label.equals(embeddedLabel)){
                String code=t.group.getTrackFormat(t.index).language;
                return SubtitlePolicy.language(code==null?"":code,embeddedLabel);
            }
        }else if(localTrack>=0){
            Source sub=film.subtitles.get(localTrack);
            return SubtitlePolicy.language(sub.data.optString("language"),sub.label);
        }
        return "";
    }
    boolean translatable(){return subtitle!=-3&&subtitle!=-1&&!nativeChinese()&&!language().isEmpty();}
    boolean apiTranslatable(){
        if(subtitle==-1)return false;
        if(subtitle==-3)return !imported.isEmpty();
        if(hls!=null)return Captions.rank(hls.track.lang+" "+hls.track.name)>=2;
        if(!embeddedLabel.isEmpty()){
            for(Embedded t:embedded)if(t.label.equals(embeddedLabel))return t.rank>=2;
            return false;
        }
        if(localTrack<0||localTrack>=film.subtitles.size())return false;
        Source selected=film.subtitles.get(localTrack);
        return Captions.rank(selected.label+" "+selected.data.optString("language"))>=2;
    }
    String apiLanguage(){
        String language=language();
        if(!language.isEmpty())return language;
        String marker="";
        if(hls!=null)marker=hls.track.lang+" "+hls.track.name;
        else if(!embeddedLabel.isEmpty()){
            for(Embedded t:embedded)if(t.label.equals(embeddedLabel)){
                String code=t.group.getTrackFormat(t.index).language;
                marker=(code==null?"":code)+" "+embeddedLabel;break;
            }
        }else if(subtitle!=-3&&localTrack>=0&&localTrack<film.subtitles.size()){
            Source selected=film.subtitles.get(localTrack);
            marker=selected.data.optString("language")+" "+selected.label;
        }
        marker=marker.toLowerCase(Locale.ROOT);
        if(marker.matches(".*(?<![a-z])jpn(?![a-z]).*")||marker.contains("japanese")||marker.contains("日语")||marker.contains("日文")||marker.contains("日本語"))return "ja";
        if(marker.matches(".*(?<![a-z])kor(?![a-z]).*")||marker.contains("korean")||marker.contains("韩语")||marker.contains("韩文")||marker.contains("한국어"))return "ko";
        return "en";
    }
    boolean onlineText(){
        if(subtitle==-3||subtitle==-1||current==null||current.offline())return false;
        return hls!=null||!embeddedLabel.isEmpty()||localTrack>=0&&film.subtitles.get(localTrack).url.startsWith("https://");
    }
    String translationKey(){
        String id=hls!=null?hls.track.url:!embeddedLabel.isEmpty()?embeddedLabel:Integer.toString(localTrack);
        return serial+"\n"+id+"\n"+language();
    }
    String caption(long ms){
        long time=ms-subtitleOffset;
        if(hls!=null){
            String text=hls.at(time);
            return translation.display(text,hls.chunk!=null&&hls.chunk.covers(time)?hls.chunk.text:Collections.emptyList(),time);
        }
        if(!embeddedLabel.isEmpty())return translation.display(embeddedText,Collections.emptyList(),ms);
        return translation.display(Captions.at(captions,time),captions,time);
    }
}
