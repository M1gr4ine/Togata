package app.togata.next;

import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.os.Looper;
import android.provider.OpenableColumns;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.Robolectric;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.annotation.Config;
import org.robolectric.fakes.RoboCursor;
import org.robolectric.shadows.ShadowActivity.IntentForResult;
import org.robolectric.shadows.ShadowContentResolver;
import static org.junit.Assert.*;
import static org.robolectric.Shadows.shadowOf;

/** Exercises Android's document picker and content streams for imports and exports. */
@RunWith(RobolectricTestRunner.class)
@Config(sdk = {27, 35}, manifest = Config.NONE)
public class MobileImportsChecks {
    private Activity activity;
    private MobileImports picker;
    private Uri document;
    private ShadowContentResolver resolver;

    private static class Reply implements MethodChannel.Result {
        int completed;
        Object data;
        String error;
        @Override public void success(Object result) { completed++; data = result; }
        @Override public void error(String code, String message, Object details) { completed++; error = code; }
        @Override public void notImplemented() { fail("Unhandled request"); }

        void await() throws Exception {
            for (int i = 0; i < 400 && completed == 0; i++) {
                shadowOf(Looper.getMainLooper()).idle();
                if (completed == 0) Thread.sleep(5);
            }
            assertEquals(1, completed);
        }
    }

    @Before public void prepare() {
        activity = Robolectric.buildActivity(Activity.class).setup().get();
        picker = new MobileImports();
        document = Uri.parse("content://fixtures/selected");
        resolver = shadowOf(activity.getContentResolver());
    }

    private Reply request(String operation, Object args) {
        Reply reply = new Reply();
        picker.pick(activity, new MethodCall(operation, args), reply);
        return reply;
    }

    private IntentForResult intent(String action) {
        IntentForResult pick = shadowOf(activity).getNextStartedActivityForResult();
        assertEquals(action, pick.intent.getAction());
        assertTrue(pick.intent.hasCategory(Intent.CATEGORY_OPENABLE));
        assertEquals(0, pick.intent.getFlags() & Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION);
        return pick;
    }

    @Test public void onlyOnePendingAndCancellationIsTerminal() {
        Reply first = request("readPortable", null);
        int code = intent(Intent.ACTION_OPEN_DOCUMENT).requestCode;
        Reply second = request("writePortable", Map.of("name", "demo.txt", "data", "abc"));
        assertEquals("busy", second.error);
        assertFalse(picker.handle(activity, 4643, Activity.RESULT_CANCELED, null));
        assertEquals(0, first.completed);
        picker.handle(activity, code, Activity.RESULT_CANCELED, null);
        assertEquals(1, first.completed);
        assertNull(first.data);
        Reply write = request("writePortable", Map.of("name", "demo.txt", "data", "abc"));
        IntentForResult save = intent(Intent.ACTION_CREATE_DOCUMENT);
        assertEquals("demo.txt", save.intent.getStringExtra(Intent.EXTRA_TITLE));
        assertEquals("text/plain", save.intent.getType());
        picker.detach();
        assertEquals(false, write.data);
        picker.handle(activity, save.requestCode, Activity.RESULT_OK, new Intent().setData(document));
        assertEquals(1, write.completed);
    }

    @Test public void staleResultCannotCompleteNewRequestAfterDetach() {
        Reply old = request("readPortable", null);
        int oldCode = intent(Intent.ACTION_OPEN_DOCUMENT).requestCode;
        picker.detach();
        assertEquals(1, old.completed);

        Reply current = request("readPortable", null);
        int currentCode = intent(Intent.ACTION_OPEN_DOCUMENT).requestCode;
        assertTrue(picker.handle(activity, oldCode, Activity.RESULT_OK, new Intent().setData(document)));
        assertEquals(0, current.completed);
        assertNotEquals(oldCode, currentCode);
        assertTrue(picker.handle(activity, currentCode, Activity.RESULT_CANCELED, null));
        assertEquals(1, current.completed);
    }

    @Test public void rejectsPathsAndOversizedExportsBeforeOpening() {
        for (String name : List.of(".", "..", "../private", "a/b", "a\\b", "a\nb", "")) {
            assertFalse(MobileImports.safeName(name));
            assertEquals("invalid", request("writePortable", Map.of("name", name, "data", "abc")).error);
        }
        assertEquals("invalid", request("writePortable", Map.of("name", "demo.txt",
            "data", "汉".repeat(6 << 20))).error);
        assertEquals("invalid", request("pickImport", Map.of("kind", "arbitrary")).error);
        Reply read = request("readPortable", null);
        picker.handle(activity, intent(Intent.ACTION_OPEN_DOCUMENT).requestCode, Activity.RESULT_OK,
            new Intent().setData(Uri.parse("file:///etc/fixture")));
        assertEquals("picker", read.error);
    }

    @Test public void portableRoundtripAndMalformedInput() throws Exception {
        String sample = "模拟片库";
        byte[] data = sample.getBytes(StandardCharsets.UTF_8);
        resolver.registerInputStreamSupplier(document, () -> new ByteArrayInputStream(data));
        Reply read = request("readPortable", null);
        picker.handle(activity, intent(Intent.ACTION_OPEN_DOCUMENT).requestCode, Activity.RESULT_OK,
            new Intent().setData(document));
        read.await();
        assertEquals(sample, read.data);
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        resolver.registerOutputStreamSupplier(document, () -> output);
        Reply write = request("writePortable", Map.of("name", "demo.txt", "data", sample));
        picker.handle(activity, intent(Intent.ACTION_CREATE_DOCUMENT).requestCode, Activity.RESULT_OK,
            new Intent().setData(document));
        write.await();
        assertEquals(true, write.data);
        assertArrayEquals(data, output.toByteArray());
        for (byte[] bad : List.of(new byte[]{0}, new byte[]{(byte) 0xc0, (byte) 0x80})) {
            resolver.registerInputStreamSupplier(document, () -> new ByteArrayInputStream(bad));
            Reply invalid = request("readPortable", null);
            picker.handle(activity, intent(Intent.ACTION_OPEN_DOCUMENT).requestCode, Activity.RESULT_OK,
                new Intent().setData(document));
            invalid.await();
            assertEquals("document", invalid.error);
        }
    }

    @Test public void savesSubtitleInUtf8ToChosenDocument() throws Exception {
        String subtitle = "1\n00:00:01,000 --> 00:00:03,000\n简体中文字幕\n";
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        resolver.registerOutputStreamSupplier(document, () -> output);
        Reply save = request("saveSubtitle", Map.of("text", subtitle, "name", "ignored.txt"));
        IntentForResult pick = intent(Intent.ACTION_CREATE_DOCUMENT);
        assertEquals("Togata.zh-Hans.srt", pick.intent.getStringExtra(Intent.EXTRA_TITLE));
        assertEquals("application/x-subrip", pick.intent.getType());
        assertEquals(0, save.completed);
        picker.handle(activity, pick.requestCode, Activity.RESULT_OK, new Intent().setData(document));
        save.await();
        assertEquals(true, save.data);
        assertArrayEquals(subtitle.getBytes(StandardCharsets.UTF_8), output.toByteArray());
    }

    @Test public void subtitleReportsCancellationAndWriteFailureSeparately() throws Exception {
        Reply canceled = request("saveSubtitle", Map.of("text", "示例"));
        picker.handle(activity, intent(Intent.ACTION_CREATE_DOCUMENT).requestCode, Activity.RESULT_CANCELED, null);
        canceled.await();
        assertEquals(false, canceled.data);

        resolver.registerOutputStreamSupplier(document, () -> new OutputStream() {
            @Override public void write(int value) throws IOException { throw new IOException("fixture"); }
        });
        Reply failed = request("saveSubtitle", Map.of("text", "示例"));
        picker.handle(activity, intent(Intent.ACTION_CREATE_DOCUMENT).requestCode, Activity.RESULT_OK,
            new Intent().setData(document));
        failed.await();
        assertEquals("document", failed.error);
    }

    @Test public void invalidSubtitleDoesNotOpenPicker() {
        for (Object invalid : List.of(123, "", "\0", "汉".repeat(6 << 20))) {
            assertEquals("invalid", request("saveSubtitle", Map.of("text", invalid)).error);
        }
        assertNull(shadowOf(activity).getNextStartedActivityForResult());
    }

    @Test public void portableTextAcceptsLimitAndRejectsOneByteMore() throws Exception {
        byte[] data = new byte[16 << 20];
        Arrays.fill(data, (byte) 'a');
        resolver.registerInputStreamSupplier(document, () -> new ByteArrayInputStream(data));
        Reply atLimit = request("readPortable", null);
        picker.handle(activity, intent(Intent.ACTION_OPEN_DOCUMENT).requestCode, Activity.RESULT_OK,
            new Intent().setData(document));
        atLimit.await();
        assertNull(atLimit.error);
        String decoded = (String) atLimit.data;
        assertEquals(data.length, decoded.length());
        assertTrue(decoded.chars().allMatch(c -> c == 'a'));

        byte[] over = Arrays.copyOf(data, data.length + 1);
        over[over.length - 1] = 'a';
        resolver.registerInputStreamSupplier(document, () -> new ByteArrayInputStream(over));
        Reply tooLarge = request("readPortable", null);
        picker.handle(activity, intent(Intent.ACTION_OPEN_DOCUMENT).requestCode, Activity.RESULT_OK,
            new Intent().setData(document));
        tooLarge.await();
        assertEquals("document", tooLarge.error);
    }

    @Test public void detachedTextReadStopsWithoutASecondReply() throws Exception {
        CountDownLatch entered = new CountDownLatch(1), release = new CountDownLatch(1), closed = new CountDownLatch(1);
        resolver.registerInputStreamSupplier(document, () -> new InputStream() {
            @Override public int read() throws IOException {
                entered.countDown();
                try {
                    if (!release.await(5, TimeUnit.SECONDS)) throw new IOException("timed out");
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    throw new IOException(e);
                }
                return 'a';
            }
            @Override public int read(byte[] bytes, int offset, int length) throws IOException {
                bytes[offset] = (byte) read();
                return 1;
            }
            @Override public void close() { closed.countDown(); }
        });
        Reply reply = request("readPortable", null);
        picker.handle(activity, intent(Intent.ACTION_OPEN_DOCUMENT).requestCode, Activity.RESULT_OK,
            new Intent().setData(document));
        try {
            assertTrue(entered.await(2, TimeUnit.SECONDS));
            picker.detach();
            assertEquals(1, reply.completed);
            assertNull(reply.data);
        } finally {
            release.countDown();
        }
        assertTrue(closed.await(2, TimeUnit.SECONDS));
        // The single IO executor posts the cancelled request's completion before
        // it processes this new request. Waiting for the new reply drains both.
        resolver.registerInputStreamSupplier(document, () -> new ByteArrayInputStream(new byte[]{'b'}));
        Reply next = request("readPortable", null);
        picker.handle(activity, intent(Intent.ACTION_OPEN_DOCUMENT).requestCode, Activity.RESULT_OK,
            new Intent().setData(document));
        next.await();
        assertEquals("b", next.data);
        assertEquals(1, reply.completed);
        assertNull(reply.data);
        assertNull(reply.error);
    }

    private Reply choose(String kind, String name, long size, byte[] bytes) throws Exception {
        RoboCursor cursor = new RoboCursor();
        cursor.setColumnNames(List.of(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE));
        cursor.setResults(new Object[][]{{name, size}});
        resolver.setCursor(document, cursor);
        resolver.registerInputStreamSupplier(document, () -> new ByteArrayInputStream(bytes));
        Reply read = request("pickImport", Map.of("kind", kind));
        picker.handle(activity, intent(Intent.ACTION_OPEN_DOCUMENT).requestCode, Activity.RESULT_OK,
            new Intent().setData(document));
        read.await();
        return read;
    }

    @Test public void copyUsesOpaquePrivateNamesAndCleansUpPartialFiles() throws Exception {
        byte[] sample = {1, 2, 3};
        Reply video = choose("video", "示例.MKV", -1, sample);
        assertNull(video.error);
        String key = (String)((Map<?, ?>) video.data).get("key");
        assertTrue(key.matches("[a-f0-9]{32}\\.mkv"));
        File dir = new File(activity.getFilesDir(), "profile/imports");
        assertArrayEquals(sample, Files.readAllBytes(new File(dir, key).toPath()));
        assertEquals("document", choose("video", "clip.mp4", 120, sample).error);
        assertEquals("document", choose("video", "../clip.mp4", 3, sample).error);
        assertEquals("document", choose("video", "clip.mp4", (16L << 30) + 1, sample).error);
        assertEquals("document", choose("torrent", "clip.torrent", -1, new byte[(8 << 20) + 1]).error);
        assertEquals("document", choose("torrent", "clip.mp4", -1, sample).error);
        assertEquals("document", choose("playlist", "clip.m3u", -1, new byte[4000001]).error);
        assertEquals(1, dir.list().length);
        Reply sources = choose("sources", "demo.json", 2, "[]".getBytes(StandardCharsets.UTF_8));
        assertEquals("[]", ((Map<?, ?>)sources.data).get("data"));
    }
}
