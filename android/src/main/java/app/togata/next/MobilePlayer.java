package app.togata.next;

import android.app.Activity;
import android.content.Context;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;
import android.view.WindowManager;

import androidx.media3.common.AudioAttributes;
import androidx.media3.common.C;
import androidx.media3.common.Format;
import androidx.media3.common.MediaItem;
import androidx.media3.common.MimeTypes;
import androidx.media3.common.PlaybackException;
import androidx.media3.common.Player;
import androidx.media3.common.TrackSelectionOverride;
import androidx.media3.common.TrackSelectionParameters;
import androidx.media3.common.Tracks;
import androidx.media3.common.VideoSize;
import androidx.media3.common.text.Cue;
import androidx.media3.common.text.CueGroup;
import androidx.media3.datasource.DataSource;
import androidx.media3.datasource.FileDataSource;
import androidx.media3.datasource.okhttp.OkHttpDataSource;
import androidx.media3.exoplayer.DefaultLoadControl;
import androidx.media3.exoplayer.ExoPlayer;
import androidx.media3.exoplayer.hls.HlsMediaSource;
import androidx.media3.exoplayer.source.MediaSource;
import androidx.media3.exoplayer.source.ProgressiveMediaSource;

import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.view.TextureRegistry;

import java.io.File;
import java.io.IOException;
import java.net.InetAddress;
import java.net.Proxy;
import java.net.URI;
import java.net.UnknownHostException;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.TimeUnit;
import java.util.regex.Pattern;

import okhttp3.HttpUrl;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;

/** One Media3 session at a time. All player and texture operations use the main looper. */
public final class MobilePlayer implements MethodChannel.MethodCallHandler {
    private static final Pattern MAGNET = Pattern.compile(
        "^magnet:\\?xt=urn:btih:(?:[0-9a-f]{40}|[a-z2-7]{32})$", Pattern.CASE_INSENSITIVE);
    private static final Pattern MEDIA = Pattern.compile("(?i).+\\.(mp4|m4v|mkv|webm|mov)$");
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static volatile OkHttpClient sharedNetwork;

    private final Activity activity;
    private final Context context;
    private final TextureRegistry textures;
    private final MethodChannel channel;
    private Session active;
    private boolean foreground = true;

    public MobilePlayer(Activity activity, FlutterEngine engine) {
        this.activity = activity;
        this.context = activity.getApplicationContext();
        textures = engine.getRenderer();
        channel = new MethodChannel(engine.getDartExecutor().getBinaryMessenger(), "app.togata/player");
        channel.setMethodCallHandler(this);
    }

    /** Validates the URL and literal IPs; secureClient also checks DNS and redirects. */
    public static boolean safeHttps(String address) {
        if (address == null || address.length() > 8192) return false;
        try {
            URI uri = URI.create(address);
            String host = uri.getHost();
            if (!"https".equalsIgnoreCase(uri.getScheme()) || host == null || host.isEmpty()
                || uri.getRawUserInfo() != null || uri.getRawFragment() != null
                || uri.getPort() != -1 && uri.getPort() != 443) return false;
            String h = host.toLowerCase(Locale.ROOT);
            if (h.endsWith(".")) h = h.substring(0, h.length() - 1);
            if (h.equals("localhost") || h.endsWith(".localhost") || h.endsWith(".local")
                || h.endsWith(".internal") || h.endsWith(".home") || h.endsWith(".lan")
                || h.endsWith(".arpa") || h.endsWith(".onion")) return false;
            if (h.startsWith("[") && h.endsWith("]")) h = h.substring(1, h.length() - 1);
            if (h.contains(":") || h.matches("[0-9.]+")) {
                try { return MobileDns.publicIp(InetAddress.getByName(h)); }
                catch (UnknownHostException e) { return false; }
            }
            return h.contains(".") && !h.matches("(?i)^0x[0-9a-f]+$");
        } catch (IllegalArgumentException e) {
            return false;
        }
    }

    static void discardIdleConnections() {
        OkHttpClient client = sharedNetwork;
        if (client != null) client.connectionPool().evictAll();
    }

    /** Probes and playback must use the same DNS and redirect checks. */
    public static OkHttpClient secureClient(Context context) {
        OkHttpClient client = sharedNetwork;
        if (client != null) return client;
        synchronized (MobilePlayer.class) {
            if (sharedNetwork != null) return sharedNetwork;
            sharedNetwork = new OkHttpClient.Builder()
                .proxy(Proxy.NO_PROXY)
                .dns(new MobileDns(context))
                .connectTimeout(8, TimeUnit.SECONDS)
                .readTimeout(25, TimeUnit.SECONDS)
                .followRedirects(false)
                .followSslRedirects(false)
                .addInterceptor(chain -> {
                    Request request = chain.request();
                    for (int redirects = 0; redirects <= 5; redirects++) {
                        if (!safeHttps(request.url().toString())) throw new IOException("仅支持公网 HTTPS 视频");
                        Response response = chain.proceed(request);
                        int code = response.code();
                        String location = response.header("Location");
                        if (!(code == 301 || code == 302 || code == 303 || code == 307 || code == 308)
                            || location == null) return response;
                        HttpUrl next = request.url().resolve(location);
                        if (next == null || !safeHttps(next.toString()) || redirects == 5) {
                            response.close();
                            throw new IOException("视频重定向不受支持");
                        }
                        Request.Builder builder = request.newBuilder().url(next);
                        if (!next.host().equalsIgnoreCase(request.url().host())) {
                            builder.removeHeader("Authorization");
                            builder.removeHeader("Cookie");
                            builder.removeHeader("Proxy-Authorization");
                        }
                        response.close();
                        request = builder.build();
                    }
                    throw new IOException("视频重定向过多");
                }).build();
            return sharedNetwork;
        }
    }

    @Override public void onMethodCall(MethodCall call, MethodChannel.Result result) {
        try {
            if ("open".equals(call.method)) {
                String address = call.argument("url");
                Number position = call.argument("positionMs");
                Number speed = call.argument("speed");
                boolean hls = Boolean.TRUE.equals(call.argument("hls"));
                if (speed != null && !Double.isFinite(speed.doubleValue()))
                    throw new IllegalArgumentException("无效的播放速度。");
                OpenInput input = validate(address, hls);
                if (input.magnet != null && !foreground) {
                    result.error("background", "应用在后台，不能开始 BT 播放。", null);
                    return;
                }
                closeCurrent();
                Session session = new Session(input);
                active = session;
                try {
                    if (call.hasArgument("volume")) session.setLevel(false, call.argument("volume"));
                    if (call.hasArgument("brightness")) session.setLevel(true, call.argument("brightness"));
                    session.start(position == null ? 0 : Math.max(0, position.longValue()),
                        speed == null ? 1 : speed.doubleValue(), call.argument("metadata"));
                } catch (RuntimeException e) {
                    active = null;
                    session.close();
                    throw e;
                }
                result.success(session.texture.id());
                return;
            }
            Number textureId = call.argument("textureId");
            Session session = active;
            if (textureId == null || session == null || session.texture.id() != textureId.longValue()) {
                result.error("stale", "播放器会话已关闭或切换。", null);
                return;
            }
            switch (call.method) {
                case "state": result.success(session.state()); break;
                case "play":
                    if (!foreground) { result.error("background", "应用在后台，不能开始播放。", null); break; }
                    if (!session.error.isEmpty()) { result.error("player", session.error, null); break; }
                    if (session.player.getPlaybackState() == Player.STATE_ENDED) session.player.seekTo(0);
                    session.player.play();
                    result.success(null);
                    break;
                case "pause": session.player.pause(); result.success(null); break;
                case "seek":
                    Number position = call.argument("positionMs");
                    if (position == null) throw new IllegalArgumentException("缺少定位时间。");
                    long target = Math.max(0, position.longValue());
                    long duration = session.player.getDuration();
                    if (duration != C.TIME_UNSET && duration >= 0) target = Math.min(target, duration);
                    session.player.seekTo(target);
                    result.success(null);
                    break;
                case "speed":
                    Number speed = call.argument("speed");
                    if (speed == null || !Double.isFinite(speed.doubleValue()))
                        throw new IllegalArgumentException("无效的播放速度。");
                    session.player.setPlaybackSpeed((float)Math.max(.5, Math.min(3, speed.doubleValue())));
                    result.success(null);
                    break;
                case "brightness":
                case "volume":
                    boolean screen = "brightness".equals(call.method);
                    Number delta = call.argument("delta");
                    double current = screen ? session.brightness() : session.player.getVolume();
                    result.success(session.setLevel(screen, current + delta.doubleValue()));
                    break;
                case "audio": session.select(C.TRACK_TYPE_AUDIO, call.argument("id")); result.success(null); break;
                case "subtitle": session.select(C.TRACK_TYPE_TEXT, call.argument("id")); result.success(null); break;
                case "close": closeCurrent(); result.success(null); break;
                default: result.notImplemented();
            }
        } catch (Settings.SettingNotFoundException e) {
            result.error("brightness", "无法读取当前屏幕亮度。", null);
        } catch (IOException | IllegalArgumentException e) {
            result.error("input", e.getMessage() == null ? "播放地址不可用。" : e.getMessage(), null);
        } catch (RuntimeException e) {
            result.error("player", "播放器操作失败，请重试。", null);
        }
    }

    private static final class OpenInput {
        final Uri uri;
        final String magnet;
        final boolean hls, local;
        OpenInput(Uri uri, String magnet, boolean hls, boolean local) {
            this.uri = uri; this.magnet = magnet; this.hls = hls; this.local = local;
        }
    }

    private OpenInput validate(String address, boolean hls) throws IOException {
        if (address == null || address.isEmpty()) throw new IOException("缺少播放地址。");
        if (MAGNET.matcher(address).matches()) {
            if (hls) throw new IOException("BT 不能作为 HLS 打开。");
            return new OpenInput(Uri.parse("https://bt.invalid/video"), address, false, false);
        }
        if (address.startsWith("magnet:")) throw new IOException("无效的 BT 地址。");
        if (address.startsWith("/")) {
            File folder = new File(context.getFilesDir(), "catalog/content/videos").getCanonicalFile();
            File file = new File(address).getCanonicalFile();
            if (hls || !file.isFile() || !file.toPath().startsWith(folder.toPath())
                || !MEDIA.matcher(file.getName()).matches()) throw new IOException("本地视频不在允许的目录。");
            return new OpenInput(Uri.fromFile(file), null, false, true);
        }
        if (!safeHttps(address)) throw new IOException("仅支持公网 HTTPS 视频。");
        return new OpenInput(Uri.parse(address), null, hls, false);
    }

    private void keepAwake(boolean enabled) {
        if (enabled) activity.getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        else activity.getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
    }

    public void onPause() {
        foreground = false;
        keepAwake(false);
        if (active != null) active.player.pause();
    }

    public void onResume() { foreground = true; }

    public void onStop() {
        if (active != null && active.bt != null) {
            Session session = active;
            session.error = "应用进入后台，BT 会话已停止，请重新打开。";
            session.bt.close();
            session.player.stop();
            session.bt = null;
        }
    }

    private void closeCurrent() {
        Session previous = active;
        active = null;
        keepAwake(false);
        if (previous != null) previous.close();
    }

    public void dispose() {
        channel.setMethodCallHandler(null);
        closeCurrent();
    }

    private final class Session implements Player.Listener, TextureRegistry.SurfaceProducer.Callback {
        final OpenInput input;
        final TextureRegistry.SurfaceProducer texture;
        final ExoPlayer player;
        final float originalBrightness = activity.getWindow().getAttributes().screenBrightness;
        BtStream bt;
        String error = "", subtitle = "";
        double aspect = 16.0 / 9.0;

        Session(OpenInput input) {
            this.input = input;
            texture = textures.createSurfaceProducer();
            texture.setSize(1280, 720);
            texture.setCallback(this);
            ExoPlayer built = null;
            try {
                built = new ExoPlayer.Builder(context)
                    .setLoadControl(new DefaultLoadControl.Builder()
                        .setBufferDurationsMs(5000, 18000, 450, 1100)
                        .setTargetBufferBytes(16 * 1024 * 1024)
                        .build())
                    .setAudioAttributes(new AudioAttributes.Builder().setUsage(C.USAGE_MEDIA)
                        .setContentType(C.AUDIO_CONTENT_TYPE_MOVIE).build(), true)
                    .setHandleAudioBecomingNoisy(true)
                    .build();
                built.addListener(this);
            } catch (RuntimeException e) {
                try { if (built != null) built.release(); }
                finally { texture.release(); }
                throw e;
            }
            player = built;
        }

        double brightness() throws Settings.SettingNotFoundException {
            float current = activity.getWindow().getAttributes().screenBrightness;
            if (current >= 0) return current;
            return Settings.System.getInt(context.getContentResolver(), Settings.System.SCREEN_BRIGHTNESS) / 255.0;
        }

        double setLevel(boolean screen, double value) {
            if (!Double.isFinite(value)) throw new IllegalArgumentException("无效的亮度或音量。");
            float level = (float)Math.max(screen ? .01 : 0, Math.min(1, value));
            if (screen) setWindowBrightness(level);
            else player.setVolume(level);
            return level;
        }

        void setWindowBrightness(float value) {
            WindowManager.LayoutParams params = activity.getWindow().getAttributes();
            params.screenBrightness = value;
            activity.getWindow().setAttributes(params);
        }

        void start(long position, double speed, byte[] metadata) {
            if (!Double.isFinite(speed)) throw new IllegalArgumentException("无效的播放速度。");
            DataSource.Factory source;
            if (input.magnet != null) {
                bt = new BtStream(context.getCacheDir(), input.magnet, metadata, 0, new MobileDns(context));
                BtStream stream = bt;
                source = () -> new BtDataSource(stream);
            } else if (input.local) {
                source = new FileDataSource.Factory();
            } else {
                source = new OkHttpDataSource.Factory(secureClient(context)).setUserAgent("Togata/3.0");
            }
            MediaItem.Builder item = new MediaItem.Builder().setUri(input.uri);
            if (input.hls) item.setMimeType(MimeTypes.APPLICATION_M3U8);
            MediaSource media = input.hls
                ? new HlsMediaSource.Factory(source).createMediaSource(item.build())
                : new ProgressiveMediaSource.Factory(source).createMediaSource(item.build());
            player.setVideoSurface(texture.getSurface());
            player.setTrackSelectionParameters(player.getTrackSelectionParameters().buildUpon()
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true).build());
            player.setPlaybackSpeed((float)Math.max(.5, Math.min(3, speed)));
            player.setMediaSource(media, position);
            player.prepare();
            if (foreground) player.play();
        }

        @Override public void onSurfaceAvailable() {
            MAIN.post(() -> { if (active == this) player.setVideoSurface(texture.getSurface()); });
        }

        @Override public void onSurfaceCleanup() {
            MAIN.post(() -> { if (active == this) player.clearVideoSurface(); });
        }

        @Override public void onVideoSizeChanged(VideoSize size) {
            if (active != this || size.width <= 0 || size.height <= 0) return;
            double scale = Math.min(1.0, Math.min(4096.0 / size.width, 4096.0 / size.height));
            int width = Math.max(1, (int)Math.round(size.width * scale));
            int height = Math.max(1, (int)Math.round(size.height * scale));
            aspect = ((double)size.width * size.pixelWidthHeightRatio) / size.height;
            if (size.unappliedRotationDegrees == 90 || size.unappliedRotationDegrees == 270) aspect = 1 / aspect;
            if (!Double.isFinite(aspect) || aspect <= 0) aspect = 16.0 / 9.0;
            texture.setSize(width, height);
        }

        @Override public void onCues(CueGroup group) {
            if (active != this) return;
            StringBuilder text = new StringBuilder();
            for (Cue cue : group.cues) {
                if (cue.text == null || cue.text.length() == 0) continue;
                if (text.length() > 0) text.append('\n');
                int count = Math.min(cue.text.length(), 4096 - text.length());
                if (count <= 0) break;
                text.append(cue.text, 0, count);
            }
            subtitle = text.toString();
        }

        @Override public void onIsPlayingChanged(boolean playing) {
            if (active == this) keepAwake(playing && foreground);
        }

        @Override public void onPlayerError(PlaybackException failure) {
            if (active != this) return;
            keepAwake(false);
            error = bt != null && !bt.error.isEmpty()
                ? bt.error
                : "播放失败（" + failure.getErrorCodeName() + "），请检查连接或更换线路。";
        }

        private List<Map<String, Object>> tracks(int type) {
            List<Map<String, Object>> result = new ArrayList<>();
            List<Tracks.Group> groups = player.getCurrentTracks().getGroups();
            for (int g = 0; g < groups.size(); g++) {
                Tracks.Group group = groups.get(g);
                if (group.getType() != type) continue;
                for (int i = 0; i < group.length; i++) {
                    if (!group.isTrackSupported(i) || !usable(type, group.getTrackFormat(i))) continue;
                    Format format = group.getTrackFormat(i);
                    StringBuilder label = new StringBuilder();
                    if (format.label != null && !format.label.isEmpty()) label.append(format.label);
                    if (format.language != null && !format.language.isEmpty() && !"und".equals(format.language)) {
                        if (label.length() > 0) label.append(" · ");
                        label.append(format.language);
                    }
                    if (label.length() == 0) label.append(type == C.TRACK_TYPE_TEXT ? "字幕" : "音轨");
                    label.append(" #").append(result.size() + 1);
                    Map<String, Object> row = new HashMap<>();
                    row.put("id", (type == C.TRACK_TYPE_TEXT ? "t:" : "a:") + g + ":" + i
                        + ":" + group.getMediaTrackGroup().hashCode());
                    row.put("label", label.toString());
                    row.put("selected", group.isTrackSelected(i));
                    result.add(row);
                }
            }
            return result;
        }

        private boolean usable(int type, Format format) {
            if (type != C.TRACK_TYPE_TEXT) return true;
            String mime = format.sampleMimeType;
            return !MimeTypes.APPLICATION_PGS.equals(mime)
                && !MimeTypes.APPLICATION_VOBSUB.equals(mime)
                && !MimeTypes.APPLICATION_DVBSUBS.equals(mime);
        }

        void select(int type, String id) {
            if (id == null) throw new IllegalArgumentException("缺少轨道编号。");
            TrackSelectionParameters.Builder change = player.getTrackSelectionParameters().buildUpon()
                .clearOverridesOfType(type);
            if (type == C.TRACK_TYPE_TEXT && id.isEmpty()) {
                subtitle = "";
                player.setTrackSelectionParameters(change.setTrackTypeDisabled(type, true).build());
                return;
            }
            String prefix = type == C.TRACK_TYPE_TEXT ? "t:" : "a:";
            if (!id.startsWith(prefix)) throw new IllegalArgumentException("无效的轨道编号。");
            String[] parts = id.substring(2).split(":", -1);
            if (parts.length != 3) throw new IllegalArgumentException("无效的轨道编号。");
            int groupId;
            int index;
            int groupVersion;
            try {
                groupId = Integer.parseInt(parts[0]);
                index = Integer.parseInt(parts[1]);
                groupVersion = Integer.parseInt(parts[2]);
            }
            catch (NumberFormatException e) { throw new IllegalArgumentException("无效的轨道编号。"); }
            List<Tracks.Group> groups = player.getCurrentTracks().getGroups();
            if (groupId < 0 || groupId >= groups.size()) throw new IllegalArgumentException("轨道已改变。");
            Tracks.Group group = groups.get(groupId);
            if (group.getType() != type || group.getMediaTrackGroup().hashCode() != groupVersion
                || index < 0 || index >= group.length || !group.isTrackSupported(index)
                || !usable(type, group.getTrackFormat(index))) throw new IllegalArgumentException("轨道已改变。");
            if (type == C.TRACK_TYPE_TEXT) subtitle = "";
            change.setTrackTypeDisabled(type, false)
                .setOverrideForType(new TrackSelectionOverride(group.getMediaTrackGroup(), index));
            player.setTrackSelectionParameters(change.build());
        }

        Map<String, Object> state() {
            Map<String, Object> out = new HashMap<>();
            long duration = player.getDuration();
            out.put("positionMs", Math.max(0, player.getCurrentPosition()));
            out.put("durationMs", duration == C.TIME_UNSET ? 0L : Math.max(0, duration));
            out.put("bufferedMs", Math.max(0, player.getBufferedPosition()));
            out.put("playing", player.isPlaying());
            out.put("buffering", player.getPlaybackState() == Player.STATE_BUFFERING);
            out.put("ended", player.getPlaybackState() == Player.STATE_ENDED);
            out.put("error", !error.isEmpty() ? error : bt == null ? "" : bt.error);
            out.put("aspect", aspect);
            out.put("btStats", bt == null ? "" : bt.stats);
            out.put("subtitle", subtitle);
            out.put("audioTracks", tracks(C.TRACK_TYPE_AUDIO));
            out.put("textTracks", tracks(C.TRACK_TYPE_TEXT));
            return out;
        }

        void close() {
            if (activity.getWindow().getAttributes().screenBrightness != originalBrightness) {
                setWindowBrightness(originalBrightness);
            }
            if (bt != null) { bt.close(); bt = null; }
            try {
                player.removeListener(this);
                player.clearVideoSurface();
            } finally {
                try { player.release(); }
                finally { texture.release(); }
            }
        }
    }
}
