package app.togata.next;

import android.app.Activity;
import android.content.Intent;
import android.content.SharedPreferences;
import android.database.Cursor;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.provider.OpenableColumns;
import androidx.media3.common.C;
import androidx.media3.common.Format;
import androidx.media3.common.MediaItem;
import androidx.media3.common.MimeTypes;
import androidx.media3.common.PlaybackException;
import androidx.media3.common.Player;
import androidx.media3.datasource.okhttp.OkHttpDataSource;
import androidx.media3.exoplayer.ExoPlayer;
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodChannel;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.text.Normalizer;
import java.util.ArrayDeque;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.WeakHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import org.json.JSONArray;
import org.json.JSONObject;

/** Activity-scoped media probes, subtitle selection and profile import. */
final class MobileExtras {
    private static final int CAPTION = 4643;
    private static final Handler UI = new Handler(Looper.getMainLooper());
    private static final ExecutorService IO = Executors.newSingleThreadExecutor();
    private static final Map<Activity, MethodChannel.Result> pending = new WeakHashMap<>();

    private static final Map<Activity, ArrayDeque<Probe>> probes = new WeakHashMap<>();

    static void detach(Activity activity) {
        pending.remove(activity);
        ArrayDeque<Probe> queue = probes.remove(activity);
        if (queue != null) for (Probe job : queue.toArray(new Probe[0])) job.cancel();
    }

    static void register(Activity activity, BinaryMessenger messenger) {
        final MethodChannel channel = new MethodChannel(messenger, "app.togata/media");
        final ArrayDeque<Probe> queue = new ArrayDeque<>();
        probes.put(activity, queue);
        channel.setMethodCallHandler((call, result) -> {
            switch (call.method) {
                case "subtitleFile":
                    if (pending.containsKey(activity)) {
                        result.error("busy", "文件选择器正在打开。", null);
                        return;
                    }
                    try {
                        pending.put(activity, result);
                        Intent pick = new Intent(Intent.ACTION_OPEN_DOCUMENT)
                            .addCategory(Intent.CATEGORY_OPENABLE).setType("*/*");
                        activity.startActivityForResult(pick, CAPTION);
                    } catch (RuntimeException failure) {
                        pending.remove(activity);
                        result.error("picker", "无法打开系统文件选择器。", null);
                    }
                    break;
                case "probe":
                    String url = call.argument("url");
                    if (url == null || !MobilePlayer.safeHttps(url) || queue.size() >= 8) {
                        result.error("probe", "不支持该片源或核验队列已满。", null);
                        return;
                    }
                    Probe probe = new Probe(activity, queue, url, Boolean.TRUE.equals(call.argument("hls")), result);
                    queue.addLast(probe);
                    if (queue.size() <= 2) probe.start();
                    break;
                case "cancelProbe":
                    for (Probe job : queue.toArray(new Probe[0])) job.cancel();
                    result.success(null);
                    break;
                case "previous":
                    IO.execute(() -> {
                        String data = previous(activity.getSharedPreferences("cinema", Activity.MODE_PRIVATE));
                        UI.post(() -> result.success(data));
                    });
                    break;
                default:
                    result.notImplemented();
            }
        });
    }

    // Read only the previous app's movie bookmarks and progress. Never copy source URLs or credentials.
    private static String previous(SharedPreferences old) {
        JSONObject data = new JSONObject();
        for (String field : new String[]{"saved", "recent"}) {
            try {
                JSONArray list = new JSONArray(old.getString(field, "[]"));
                JSONArray kept = new JSONArray();
                for (int i = 0; i < list.length(); i++) {
                    JSONObject row = list.optJSONObject(i);
                    if (row == null) continue;
                    String title = row.optString("title", ""), id = row.optString("id", "");
                    if (title.isEmpty() || id.isEmpty()) continue;
                    int year = row.optInt("year");
                    String key = year > 0 ? Normalizer.normalize(title, Normalizer.Form.NFKC)
                        .toLowerCase(Locale.ROOT).replaceAll("[^\\p{L}\\p{N}]", "") + ":" + year : id;
                    JSONObject item = new JSONObject();
                    item.put("id", id).put("title", title).put("year", year)
                        .put("originalTitle", row.optString("originalTitle", ""))
                        .put("durationSeconds", old.getInt("cut/" + key, row.optInt("durationSeconds")))
                        .put("positionMs", old.getLong("ms/" + key, 0L));
                    if (row.has("poster")) item.put("poster", row.optString("poster"));
                    kept.put(item);
                }
                data.put(field, kept);
            } catch (Exception ignored) { /* Leave malformed optional data untouched. */ }
        }
        return data.toString();
    }

    static boolean handle(Activity activity, int requestCode, int status, Intent intent) {
        if (requestCode != CAPTION) return false;
        MethodChannel.Result result = pending.remove(activity);
        if (result == null) return true;
        Uri uri = intent == null ? null : intent.getData();
        if (status != Activity.RESULT_OK || uri == null || !"content".equals(uri.getScheme())) {
            result.success(null);
            return true;
        }
        IO.execute(() -> {
            try (InputStream stream = activity.getContentResolver().openInputStream(uri)) {
                if (stream == null) throw new IOException();
                String name = "外挂字幕";
                try (Cursor c = activity.getContentResolver().query(uri,
                        new String[]{OpenableColumns.DISPLAY_NAME}, null, null, null)) {
                    if (c != null && c.moveToFirst() && !c.isNull(0)) name = c.getString(0);
                }
                ByteArrayOutputStream bytes = new ByteArrayOutputStream();
                byte[] chunk = new byte[8192];
                for (int n; (n = stream.read(chunk)) != -1;) {
                    if (bytes.size() + n > 2 * 1024 * 1024) throw new IOException();
                    bytes.write(chunk, 0, n);
                }
                Map<String,Object> response = new HashMap<>();
                response.put("name", name);
                response.put("data", bytes.toByteArray());
                UI.post(() -> result.success(response));
            } catch (Exception error) {
                UI.post(() -> result.error("subtitle", "请选取不超过 2 MB 的 SRT 或 VTT 字幕。", null));
            }
        });
        return true;
    }

    // At most two muted, paused probes per engine. No screen, sound, or history.
    private static final class Probe implements Player.Listener {
        final Activity activity;
        final ArrayDeque<Probe> queue;
        final String url;
        final boolean hls;
        final MethodChannel.Result result;
        final Runnable deadline = () -> complete(null, "视频核验超时，请检查网络或 VPN 线路。");
        ExoPlayer player;
        boolean done;
        Probe(Activity activity, ArrayDeque<Probe> queue, String url, boolean hls, MethodChannel.Result result) {
            this.activity = activity; this.queue = queue; this.url = url; this.hls = hls; this.result = result;
        }
        void start() {
            if (done || player != null) return;
            if (activity.isFinishing() || activity.isDestroyed()) { cancel(); return; }
            try {
                OkHttpDataSource.Factory source = new OkHttpDataSource.Factory(MobilePlayer.secureClient(activity))
                    .setUserAgent("Togata/3.0");
                player = new ExoPlayer.Builder(activity.getApplicationContext())
                    .setMediaSourceFactory(new DefaultMediaSourceFactory(source)).build();
                player.setPlayWhenReady(false);
                player.setVolume(0);
                player.addListener(this);
                MediaItem.Builder media = new MediaItem.Builder().setUri(url);
                if (hls) media.setMimeType(MimeTypes.APPLICATION_M3U8);
                player.setMediaItem(media.build());
                UI.postDelayed(deadline, 12000);
                player.prepare();
            } catch (RuntimeException failure) { cancel(); }
        }
        public void onPlaybackStateChanged(int state) {
            if (done || state != Player.STATE_READY) return;
            Format video = player.getVideoFormat();
            long duration = player.getDuration();
            if (video == null || video.width <= 0 || video.height <= 0 || duration == C.TIME_UNSET ||
                duration <= 0 || player.isCurrentMediaItemLive()) {
                cancel();
                return;
            }
            Map<String,Object> info = new HashMap<>();
            info.put("width", video.width); info.put("height", video.height);
            info.put("duration", duration / 1000); info.put("codec", video.sampleMimeType);
            complete(info, null);
        }
        public void onPlayerError(PlaybackException error) {
            if (error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED ||
                error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT) {
                complete(null, "连不上视频服务器，请检查网络或 VPN 线路。");
            } else {
                cancel();
            }
        }
        void cancel() { complete(null, "无法核验视频尺寸和时长。"); }
        void complete(Map<String,Object> info, String problem) {
            if (done) return;
            done = true;
            UI.removeCallbacks(deadline);
            queue.remove(this);
            if (player != null) {
                player.removeListener(this);
                player.release();
            }
            if (problem != null) result.error("probe", problem, null);
            else result.success(info);
            UI.post(() -> {
                int count = 0;
                for (Probe next : queue.toArray(new Probe[0])) {
                    if (++count > 2) break;
                    next.start();
                }
            });
        }
    }
}
