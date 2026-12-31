package app.togata.next;

import android.app.Activity;
import android.app.PictureInPictureParams;
import android.content.pm.PackageManager;
import android.os.Build;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.Robolectric;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.annotation.Config;
import static org.junit.Assert.*;
import static org.robolectric.Shadows.shadowOf;

/**
 * 标题：Android 小窗回归
 * 功能：检查手动进入、切屏自动进入、关闭与全屏恢复通知。
 * 作者：Togata contributors
 * 创建日期：2026-12-31 10:13:57
 */
@RunWith(RobolectricTestRunner.class)
@Config(sdk = {27, 35}, manifest = Config.NONE)
public class MobilePipChecks {
    public static class Host extends Activity {
        PictureInPictureParams params;
        int requests;
        boolean inPip, reject, notResumed;
        @Override public boolean isInPictureInPictureMode() { return inPip; }
        @Override public void setPictureInPictureParams(PictureInPictureParams value) { params = value; }
        @Override public boolean enterPictureInPictureMode(PictureInPictureParams value) {
            requests++;
            if (notResumed) throw new IllegalStateException("Activity must be resumed");
            return !reject;
        }
    }

    private static class Channel extends MethodChannel implements MethodChannel.Result {
        MethodCallHandler handler;
        final List<MethodCall> events = new ArrayList<>();
        Object reply;
        Channel() { super(null, "app.togata/pip"); }
        @Override public void setMethodCallHandler(MethodCallHandler value) { handler = value; }
        @Override public void invokeMethod(String method, Object args) { events.add(new MethodCall(method, args)); }
        @Override public void success(Object value) { reply = value; }
        @Override public void error(String code, String message, Object details) { fail(message); }
        @Override public void notImplemented() { fail("Unhandled request"); }

        void configure(String method, boolean automatic) {
            handler.onMethodCall(new MethodCall(method,
                Map.of("textureId", 8, "auto", automatic, "aspect", 2.8)), this);
        }
    }

    @Test public void onlyPlayingWithAutoEnabledCanEnterOnLeave() {
        Host host = Robolectric.buildActivity(Host.class).setup().get();
        shadowOf(host.getPackageManager()).setSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE, true);
        Channel channel = new Channel();
        MobilePip pip = new MobilePip(host, channel, 8);
        channel.configure("prepare", false);
        assertEquals(true, channel.reply);
        pip.onUserLeaveHint();
        assertEquals(0, host.requests);
        channel.configure("update", true);
        pip.onUserLeaveHint();
        if (Build.VERSION.SDK_INT >= 31) {
            assertTrue(host.params.isAutoEnterEnabled());
            assertEquals(2.39, host.params.getAspectRatio().doubleValue(), .001);
            assertEquals(0, host.requests);
        } else {
            assertEquals(1, host.requests);
        }
        pip.close();
        assertNull(channel.handler);
        if (Build.VERSION.SDK_INT >= 31) assertFalse(host.params.isAutoEnterEnabled());
    }

    @Test public void manualEntryWaitsForModeChangeAndTracksEachExitOnce() {
        Host host = Robolectric.buildActivity(Host.class).setup().get();
        shadowOf(host.getPackageManager()).setSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE, true);
        Channel channel = new Channel();
        MobilePip pip = new MobilePip(host, channel, 8);
        channel.configure("prepare", false);
        channel.handler.onMethodCall(new MethodCall("enter", Map.of("textureId", 8, "aspect", 1.78)), channel);
        assertEquals(true, channel.reply);
        assertEquals(1, host.requests);
        assertTrue(channel.events.isEmpty());
        for (boolean background : new boolean[]{false, true}) {
            pip.started();
            pip.stopped(background);
            pip.stopped(!background);
            assertEquals(2, channel.events.size());
            assertEquals("started", channel.events.get(0).method);
            assertEquals(Map.of("textureId", 8L), channel.events.get(0).arguments);
            assertEquals("stopped", channel.events.get(1).method);
            assertEquals(Map.of("textureId", 8L, "background", background), channel.events.get(1).arguments);
            channel.events.clear();
        }
    }

    @Test public void replacingTextureInPipReportsNewTextureWithoutReentering() {
        Host host = Robolectric.buildActivity(Host.class).setup().get();
        shadowOf(host.getPackageManager()).setSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE, true);
        Channel channel = new Channel();
        MobilePip previous = new MobilePip(host, channel, 8);
        channel.configure("prepare", true);
        host.inPip = true;
        previous.started();
        previous.close();
        channel.events.clear();

        MobilePip replacement = new MobilePip(host, channel, 9);
        channel.handler.onMethodCall(new MethodCall("prepare",
            Map.of("textureId", 9, "auto", false, "aspect", 1.78)), channel);
        assertEquals(0, host.requests);
        assertEquals(1, channel.events.size());
        assertEquals("started", channel.events.get(0).method);
        assertEquals(Map.of("textureId", 9L), channel.events.get(0).arguments);
        replacement.started();
        replacement.stopped(true);
        assertEquals(2, channel.events.size());
        assertEquals("stopped", channel.events.get(1).method);
        assertEquals(Map.of("textureId", 9L, "background", true), channel.events.get(1).arguments);
    }

    @Test @Config(sdk = 27)
    public void deniedAutoEntryKeepsSessionAvailableForManualEntry() {
        Host host = Robolectric.buildActivity(Host.class).setup().get();
        shadowOf(host.getPackageManager()).setSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE, true);
        Channel channel = new Channel();
        MobilePip pip = new MobilePip(host, channel, 8);
        channel.configure("prepare", true);
        host.reject = true;
        pip.onUserLeaveHint();
        pip.stopped(true);
        host.reject = false;
        host.notResumed = true;
        pip.onUserLeaveHint();
        pip.stopped(true);
        assertEquals(2, host.requests);
        assertTrue(channel.events.isEmpty());
        host.notResumed = false;
        channel.handler.onMethodCall(new MethodCall("enter", Map.of("textureId", 8, "aspect", 1.78)), channel);
        assertEquals(3, host.requests);
        assertEquals(true, channel.reply);
    }
}
