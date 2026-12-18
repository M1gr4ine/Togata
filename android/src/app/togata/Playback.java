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
    Film film;
    Source current;
    int serial, subtitle=-2, subId,localTrack=-1;
    boolean active,started,failed,paused,ready,suspended;
    long preparing,requested,checkpoint,firstFrame;
    String note="";
    List<Captions.Line> captions=Collections.emptyList(),imported=Collections.emptyList();
    final List<Embedded> embedded=new ArrayList<>();
    String embeddedText="",embeddedChoice="",embeddedLabel="";
    int subtitleOffset;
    boolean waitingExternal;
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
                if(s.w>=3840){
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
        }catch(RuntimeException e){ok=s.w<3840;}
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
        select(focus,false,null);
    }
    void select(Film f,boolean show,SurfaceView screen){
        boolean reuse=film==f&&player!=null&&!failed&&current!=null;
        if(!reuse){
            release();
            film=f;tracks.clear();tried.clear();tracks.addAll(f.sources);
            sortTracks();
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
            player.setVideoSurfaceView(screen);
            subtitleOffset=lib.prefs.getInt("subOffset/"+f.key(),0);
            loadSubtitle(lib.prefs.getInt("sub/"+f.key(),-2));
        }
        if(!reuse){
            int edition=lib.edition(f);
            Source first=tracks.get(0);
            long resume=lib.position(f);
            if(edition>0&&resume>0){
                Optional<Source> same=tracks.stream().filter(t->Source.sameCut(length(t),edition)).findFirst();
                if(same.isPresent())first=same.get();else resume=0;
            }
            play(first,resume);
        }
        else if(show){preparing=SystemClock.elapsedRealtime();player.play();}
    }
    private void sortTracks(){
        int limit=lib.prefs.getInt("limit",Integer.MAX_VALUE);
        Map<Source,Integer> counts=new IdentityHashMap<>();
        for(Source s:tracks)counts.put(s,film.online()?agreement(s):0);
        tracks.sort(Comparator.comparingInt((Source s)->s.offline()||supported(s)?0:1)
            .thenComparingInt(s->-counts.get(s)).thenComparing(Source.order(limit)));
    }
    int length(Source s){return s.duration(s.data.optBoolean("community")?0:film.seconds);}
    private int agreement(Source s){
        int total=0;
        for(Source t:tracks)if(Source.sameCut(length(s),length(t)))total++;
        return total;
    }
    boolean sameCut(Source other){
        if(current==other)return true;
        if(!film.online()&&!current.data.optBoolean("community")&&!other.data.optBoolean("community"))return true;
        return Source.sameCut(length(current),length(other));
    }
    void addVerified(Film extra){
        if(!active||paused||suspended||!a.discovery.enabled()||!film.key().equals(extra.key())
                ||!MovieQuery.validYear(extra.year))return;
        boolean added=false;
        for(Source s:extra.sources){
            if(!s.verified(System.currentTimeMillis())||!film.online()&&!Source.sameCut(film.seconds,s.duration(0)))continue;
            int index=-1;
            for(int i=0;i<tracks.size();i++)if(s.url.equals(tracks.get(i).url)){index=i;break;}
            if(index<0)tracks.add(s);
            else if(tracks.get(index)!=current&&tracks.get(index).community())tracks.set(index,s);
            else continue;
            added=true;
        }
        if(added){sortTracks();film=film.merge(extra);if(failed&&wantsPlayback())fallback();}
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
        if(!failed&&!suspended&&player.getPlaybackState()!=Player.STATE_ENDED&&wantsPlayback()){
            intent.pause();player.pause();return;
        }
        if((failed||suspended)&&!usable(current)){
            Film retry=film.bookmark();
            a.closePlayer();a.open(retry);return;
        }
        intent.start(true);preparing=SystemClock.elapsedRealtime();
        if(failed||suspended)switchTo(tracks.indexOf(current));
        else{
            if(player.getPlaybackState()==Player.STATE_ENDED){clearSeek();player.seekTo(0);}
            player.play();
        }
    }
    void play(Source s,long pos){
        clearSeek();
        if(suspended){suspended=false;loadSubtitle(subtitle);}
        if(current!=null&&current!=s){
            player.setTrackSelectionParameters(player.getTrackSelectionParameters().buildUpon().clearOverridesOfType(C.TRACK_TYPE_AUDIO).build());
            if(active&&a.page!=null)a.page.comments.switched(sameCut(s));
        }
        int id=++serial;current=s;tried.add(s.url);
        resetTracks();
        preparing=SystemClock.elapsedRealtime();checkpoint=pos;started=ready=failed=false;
        note="正在缓冲";player.stop();player.clearMediaItems();
        if(s.hls()){
            note="正在检查线路";
            fetch.submit(()->{
                try{
                    Stream stream=Stream.open(s.url);
                    a.ui.post(()->{if(serial==id)prepare(s,checkpoint,stream);});
                }catch(Exception ex){a.ui.post(()->{if(serial==id)fallback();});}
            });
        }else prepare(s,pos,null);
    }
    private void prepare(Source s,long pos,Stream checked){
        MediaItem item=MediaItem.fromUri(s.offline()?"asset:///"+s.url:s.url);
        DefaultLoadErrorHandlingPolicy retry=new DefaultLoadErrorHandlingPolicy(1);
        MediaSource media;
        if(checked!=null){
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
        player.setPlayWhenReady(wantsPlayback());
    }
    void switchTo(int n){
        if(n<0||n>=tracks.size()||paused||player==null)return;
        Source selected=tracks.get(n);boolean same=sameCut(selected);
        // A running stream can outlive the short verification window. Reselecting
        // that stream must not enter a refresh loop or restart buffered playback.
        if(selected==current&&!failed&&!suspended)return;
        if(!usable(selected)){
            if(a.discovery.enabled()){
                a.notice("正在重新核验，请稍后再选");
                a.discovery.supplement(film.preview());
            }else a.notice("社区搜索已关闭");
            return;
        }
        if(!same)a.notice("版本时长不同，从头播放");
        tried.clear();play(selected,same?position():0);
    }
    void fallback(){
        if(paused||suspended||player==null)return;
        long pos=position();
        if(wantsPlayback())for(Source next:tracks){
            if(!tried.contains(next.url)&&sameCut(next)&&usable(next)){
                a.notice("已切换到 "+Film.join(next.label,next.quality()));
                play(next,pos);return;
            }
        }
        ++serial;
        if(active&&a.page!=null)a.page.comments.pause();
        failed=true;started=false;resetTracks();note="暂时无法播放";player.stop();
    }
    long position(){
        long actual=player!=null&&ready?player.getCurrentPosition():checkpoint;
        return scrub.visible(actual,SystemClock.elapsedRealtime());
    }
    private void clearSeek(){
        if(landing!=null)a.ui.removeCallbacks(landing);
        landing=null;scrub.clear();
    }
    void beginSeek(){clearSeek();}
    void seek(long ms){
        if(!active||player==null||paused)return;
        if(landing!=null)a.ui.removeCallbacks(landing);
        preparing=SystemClock.elapsedRealtime();
        checkpoint=Math.max(0,ms);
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
        if(!active||player==null||!started)return;
        long pos=position(),d=player.getDuration();
        lib.save(film,d>0&&d-pos<2500?0:pos,length(current));
    }
    void suspend(){
        if(player==null)return;
        record();checkpoint=position();clearSeek();++serial;++subId;
        intent.pause();paused=suspended=true;ready=started=failed=false;resetTracks();
        player.pause();player.stop();player.clearMediaItems();
        note="点按播放继续";
    }
    void release(){
        intent.pause();record();clearSeek();++serial;++subId;
        if(player!=null){player.removeListener(this);player.release();player=null;}
        film=null;active=started=ready=failed=paused=suspended=false;current=null;
        captions=imported=Collections.emptyList();resetTracks();embeddedChoice=hlsChoice="";
        subtitle=-2;localTrack=-1;waitingExternal=false;
    }
    @Override public void onRenderedFirstFrame(){
        if(!active||paused||suspended||film==null)return;
        if(firstFrame==0)firstFrame=Math.max(1,SystemClock.elapsedRealtime()-requested);
        if(!started){lib.watched(film);started=true;selectEmbedded(player.getCurrentTracks());}
        if(waitingExternal&&embeddedLabel.isEmpty()&&hls==null)readSidecar();
    }
    @Override public void onPlaybackStateChanged(int state){
        if(state==Player.STATE_READY){ready=true;note="";}
        if(state==Player.STATE_ENDED){record();note="已播完";}
        if(state==Player.STATE_BUFFERING){preparing=SystemClock.elapsedRealtime();note="正在缓冲";}
    }
    @Override public void onPlayWhenReadyChanged(boolean ready,int reason){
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
        int id=serial;a.ui.post(()->{if(id==serial)fallback();});
    }
    @Override public void onTracksChanged(Tracks t){
        if(t.isEmpty()||!active||failed)return;
        selectEmbedded(t);
        boolean noAudio=t.containsType(C.TRACK_TYPE_AUDIO)&&!t.isTypeSupported(C.TRACK_TYPE_AUDIO,true);
        boolean noVideo=t.containsType(C.TRACK_TYPE_VIDEO)&&!t.isTypeSupported(C.TRACK_TYPE_VIDEO,true);
        if(noVideo||noAudio&&tracks.stream().anyMatch(s->!tried.contains(s.url)&&sameCut(s))){
            int id=serial;a.ui.post(()->{if(id==serial)fallback();});
        }
    }
    void stall(){
        if(wantsPlayback()&&!failed&&player!=null&&player.getPlaybackState()==Player.STATE_BUFFERING&&
           SystemClock.elapsedRealtime()-preparing>11000&&tracks.stream().anyMatch(t->!tried.contains(t.url)&&sameCut(t)&&usable(t)))fallback();
    }
    // -2 automatic, -1 off, -3 file, -4 embedded label, -5 HLS WebVTT, nonnegative sidecar index.
    void loadSubtitle(int index){
        ++subId;waitingExternal=false;captions=Collections.emptyList();
        subtitle=index>=film.subtitles.size()?-2:index;
        if(index==-5||index==-2)hlsFailed=false;
        localTrack=subtitle==-2||subtitle==-4||subtitle==-5?Captions.preferred(film.subtitles):subtitle;
        if(subtitle==-3)captions=imported;
        if(localTrack>=0)waitingExternal=true;
        selectEmbedded(player.getCurrentTracks());
        if(waitingExternal&&embeddedLabel.isEmpty()&&hls==null)readSidecar();
    }
    private void readSidecar(){
        if(localTrack<0||localTrack>=film.subtitles.size())return;
        String url=film.subtitles.get(localTrack).url;
        boolean bundled=url.startsWith("subtitles/");
        if(!bundled&&!started)return;
        waitingExternal=false;final int id=++subId;
        fetch.submit(()->{
            try{
                String text=bundled?a.asset(url):Captions.decode(Net.get(url,Captions.MAX,false).data);
                List<Captions.Line> parsed=Captions.parse(text);
                a.ui.post(()->{if(subId==id)captions=parsed;});
            }catch(Exception ex){
                a.ui.post(()->{if(subId==id&&player!=null){
                    localTrack=-1;subtitle=-2;selectEmbedded(player.getCurrentTracks());
                    if(embeddedLabel.isEmpty())a.notice("字幕读取失败，可导入本地字幕");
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
    String caption(long ms){
        if(hls!=null)return hls.at(ms-subtitleOffset);
        if(!embeddedLabel.isEmpty())return embeddedText;
        return Captions.at(captions,ms-subtitleOffset);
    }
}
