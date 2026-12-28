package app.togata.next;

import android.app.Activity;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.provider.OpenableColumns;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.StandardOpenOption;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** One explicit SAF selection per request. Never accept a path or URI from Dart. */
final class MobileImports {
    private static final int FIRST_DOCUMENT = 4645;
    private static final int LAST_DOCUMENT = 0xffff;
    private static final int LARGE_TEXT = 16 << 20;
    private static final int TEXT = 4_000_000;
    private static final int TORRENT = 8 << 20;
    private static final ExecutorService IO = Executors.newSingleThreadExecutor();
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private Request pending;
    private int nextDocument = FIRST_DOCUMENT;

    private static final class Request {
        final int code;
        final MethodChannel.Result result;
        final String kind;
        final byte[] export;
        boolean selected;
        volatile boolean cancelled;
        File copy;

        Request(int code, MethodChannel.Result result, String kind, byte[] export) {
            this.code = code;
            this.result = result;
            this.kind = kind;
            this.export = export;
        }

        void cancel() {
            cancelled = true;
            result.success(export == null ? null : false);
        }

        void discard() {
            if (copy != null) copy.delete();
        }
    }

    void pick(Activity activity, MethodCall call, MethodChannel.Result result) {
        if (pending != null) {
            result.error("busy", "请先完成上一次文件选择。", null);
            return;
        }
        try {
            String kind = call.method;
            byte[] export = null;
            Intent intent;
            boolean subtitle = "saveSubtitle".equals(kind);
            if (subtitle || "writePortable".equals(kind)) {
                String name = subtitle ? "Togata.zh-Hans.srt" : call.argument("name");
                Object payload = call.argument(subtitle ? "text" : "data");
                String invalid = subtitle ? "请提供不超过 16 MiB 的有效字幕文本。"
                    : "请使用有效的文件名和不超过 16 MiB 的文本。";
                if ((!subtitle && !safeName(name)) || !(payload instanceof String text)
                        || (subtitle && text.isEmpty()) || text.length() > LARGE_TEXT || text.indexOf('\0') >= 0) {
                    result.error("invalid", invalid, null);
                    return;
                }
                export = text.getBytes(StandardCharsets.UTF_8);
                if (export.length > LARGE_TEXT) {
                    result.error("invalid", invalid, null);
                    return;
                }
                String mime = subtitle ? "application/x-subrip" : name.endsWith(".json") ? "application/json"
                    : name.endsWith(".txt") ? "text/plain" : "application/octet-stream";
                intent = new Intent(Intent.ACTION_CREATE_DOCUMENT).setType(mime)
                    .putExtra(Intent.EXTRA_TITLE, name);
            } else {
                if ("pickImport".equals(kind)) {
                    kind = call.argument("kind");
                    if (!"video".equals(kind) && !"torrent".equals(kind)
                            && !"playlist".equals(kind) && !"sources".equals(kind)) {
                        result.error("invalid", "不支持此导入类型。", null);
                        return;
                    }
                } else if (!"readPortable".equals(kind)) {
                    result.notImplemented();
                    return;
                }
                // Many document providers report .torrent and .m3u as generic binary data.
                intent = new Intent(Intent.ACTION_OPEN_DOCUMENT).setType("*/*");
            }
            // Never reuse a code in this Activity: a detached picker's result may arrive late.
            if (nextDocument > LAST_DOCUMENT) {
                result.error("picker", "文件选择次数已达上限，请重新打开应用。", null);
                return;
            }
            int code = nextDocument++;
            pending = new Request(code, result, kind, export);
            activity.startActivityForResult(intent.addCategory(Intent.CATEGORY_OPENABLE), code);
        } catch (RuntimeException failure) {
            pending = null;
            result.error("picker", "无法打开系统文件选择器。", null);
        }
    }

    void detach() {
        Request request = pending;
        pending = null;
        if (request != null) request.cancel();
    }

    boolean handle(Activity activity, int code, int status, Intent intent) {
        if (code < FIRST_DOCUMENT || code >= nextDocument) return false;
        Request request = pending;
        if (request == null || code != request.code || request.selected) return true;
        request.selected = true;
        if (status != Activity.RESULT_OK) {
            detach();
            return true;
        }
        Uri uri = intent == null ? null : intent.getData();
        if (uri == null || !"content".equals(uri.getScheme()) || uri.getAuthority() == null
                || uri.getAuthority().isEmpty()
                || intent.getClipData() != null && intent.getClipData().getItemCount() > 1) {
            pending = null;
            request.result.error("picker", "请选择一个可读取的文档。", null);
            return true;
        }
        Context context = activity.getApplicationContext();
        IO.execute(() -> {
            try {
                Object value = transfer(context, uri, request);
                MAIN.post(() -> {
                    if (pending != request) {
                        IO.execute(request::discard);
                        return;
                    }
                    pending = null;
                    request.result.success(value);
                });
            } catch (Exception failure) {
                request.discard();
                MAIN.post(() -> {
                    if (pending != request) return;
                    pending = null;
                    request.result.error("document", "文件处理失败，请检查格式、大小、访问权限和可用空间。", null);
                });
            }
        });
        return true;
    }

    static boolean safeName(String name) {
        return name != null && !name.isEmpty() && name.length() <= 255
            && !name.equals(".") && !name.equals("..") && !name.matches("(?s).*[\\\\/\\p{Cntrl}].*");
    }

    private static Object transfer(Context context, Uri uri, Request request) throws IOException {
        ContentResolver resolver = context.getContentResolver();
        if (request.cancelled) throw new IOException();
        if (request.export != null) {
            try (OutputStream out = resolver.openOutputStream(uri, "wt")) {
                if (out == null) throw new IOException();
                out.write(request.export);
            }
            return true;
        }
        if ("readPortable".equals(request.kind)) {
            try (InputStream input = resolver.openInputStream(uri)) {
                return readText(input, LARGE_TEXT, request);
            }
        }
        String name;
        long size = -1;
        try (Cursor c = resolver.query(uri, new String[]{OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE},
                null, null, null)) {
            if (c == null || !c.moveToFirst()) throw new IOException();
            name = c.getString(c.getColumnIndexOrThrow(OpenableColumns.DISPLAY_NAME));
            int column = c.getColumnIndex(OpenableColumns.SIZE);
            if (column >= 0 && !c.isNull(column)) size = c.getLong(column);
        }
        if (!safeName(name) || name.lastIndexOf('.') <= 0) throw new IOException();
        String ext = name.substring(name.lastIndexOf('.') + 1).toLowerCase(Locale.ROOT);
        long limit = switch (request.kind) {
            case "video" -> ImportedMedia.validExtension(ext) ? ImportedMedia.MAX_BYTES : 0;
            case "torrent" -> "torrent".equals(ext) ? TORRENT : 0;
            case "playlist" -> ext.matches("m3u|m3u8|json|txt") ? TEXT : 0;
            case "sources" -> ext.matches("json|txt") ? TEXT : 0;
            default -> 0;
        };
        if (limit == 0 || size > limit) throw new IOException();
        Map<String, String> result = new HashMap<>();
        result.put("name", name);
        try (InputStream input = resolver.openInputStream(uri)) {
            if (limit == TEXT) {
                result.put("data", readText(input, TEXT, request));
            } else {
                File files = context.getFilesDir().getCanonicalFile();
                File dir = new File(files, ImportedMedia.DIRECTORY);
                if (!dir.equals(dir.getCanonicalFile())) throw new IOException();
                Files.createDirectories(dir.toPath());
                if (!dir.equals(dir.getCanonicalFile())) throw new IOException();
                String key = UUID.randomUUID().toString().replace("-", "") + "." + ext;
                File target = new File(dir, key);
                try (OutputStream out = Files.newOutputStream(target.toPath(),
                        StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE, LinkOption.NOFOLLOW_LINKS)) {
                    request.copy = target;
                    long count = copyBounded(input, out, limit, request);
                    if (count == 0 || size > 0 && size != count) throw new IOException();
                }
                result.put("key", key);
            }
        }
        return result;
    }

    private static String readText(InputStream input, int limit, Request request) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        copyBounded(input, out, limit, request);
        String text = StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(out.toByteArray())).toString();
        if (text.indexOf('\0') >= 0) throw new IOException();
        return text;
    }

    private static long copyBounded(InputStream in, OutputStream out, long limit, Request request)
            throws IOException {
        if (in == null) throw new IOException();
        byte[] buffer = new byte[128 * 1024];
        long total = 0;
        for (int n; (n = in.read(buffer)) != -1;) {
            if (n <= 0 || (total += n) > limit || request.cancelled) throw new IOException();
            out.write(buffer, 0, n);
        }
        return total;
    }
}
