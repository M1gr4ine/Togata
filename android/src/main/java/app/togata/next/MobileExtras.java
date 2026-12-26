package app.togata.next;

import android.app.Activity;
import android.content.Intent;
import android.content.SharedPreferences;
import android.database.Cursor;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.provider.OpenableColumns;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodChannel;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.text.Normalizer;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.WeakHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import org.json.JSONArray;
import org.json.JSONObject;

/** Activity-scoped subtitle selection and profile import. */
final class MobileExtras {
    private static final int CAPTION = 4643;
    private static final Handler UI = new Handler(Looper.getMainLooper());
    private static final ExecutorService IO = Executors.newSingleThreadExecutor();
    private static final Map<Activity, MethodChannel.Result> pending = new WeakHashMap<>();

    static void detach(Activity activity) {
        pending.remove(activity);
    }

    static void register(Activity activity, BinaryMessenger messenger) {
        final MethodChannel channel = new MethodChannel(messenger, "app.togata/media");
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
                // Providers often report ASS and SSA as generic binary files.
                // Keep the picker broad, then verify the extension and content.
                String lower = name.toLowerCase(Locale.ROOT);
                if (lower.contains(".") && !lower.endsWith(".srt") && !lower.endsWith(".vtt")
                        && !lower.endsWith(".ass") && !lower.endsWith(".ssa")) throw new IOException();
                ByteArrayOutputStream bytes = new ByteArrayOutputStream();
                byte[] chunk = new byte[8192];
                for (int n; (n = stream.read(chunk)) != -1;) {
                    if (bytes.size() + n > 2 * 1024 * 1024) throw new IOException();
                    for (int i = 0; i < n; i++) if (chunk[i] == 0) throw new IOException();
                    bytes.write(chunk, 0, n);
                }
                if (bytes.size() == 0) throw new IOException();
                Map<String,Object> response = new HashMap<>();
                response.put("name", name);
                response.put("data", bytes.toByteArray());
                UI.post(() -> result.success(response));
            } catch (Exception error) {
                UI.post(() -> result.error("subtitle", "请选取不超过 2 MB 的 UTF-8 SRT、WebVTT、ASS 或 SSA 字幕。", null));
            }
        });
        return true;
    }
}
