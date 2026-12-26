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
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.List;
import java.util.Map;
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
        assertFalse(picker.handle(activity, 4643, Activity.RESULT_CANCELED, null));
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
        assertEquals(sample, MobileImports.readText(new ByteArrayInputStream(data), data.length));
        assertThrows(IOException.class, () ->
            MobileImports.readText(new ByteArrayInputStream(data), data.length - 1));
        for (byte[] bad : List.of(new byte[]{0}, new byte[]{(byte) 0xc0, (byte) 0x80})) {
            assertThrows(IOException.class, () -> MobileImports.readText(new ByteArrayInputStream(bad), 20));
        }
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
