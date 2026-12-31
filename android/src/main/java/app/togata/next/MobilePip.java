package app.togata.next;

import android.app.Activity;
import android.app.PictureInPictureParams;
import android.content.pm.PackageManager;
import android.os.Build;
import android.util.Log;
import android.util.Rational;

import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

import java.util.Collections;
import java.util.HashMap;
import java.util.Map;

/**
 * 标题：Android 系统小窗
 * 功能：为当前播放纹理配置画中画并通知 Flutter 切换显示状态。
 * 作者：Togata contributors
 * 创建日期：2026-12-31 10:13:57
 */
final class MobilePip implements MethodChannel.MethodCallHandler {
    private final Activity activity;
    private final MethodChannel channel;
    private final long textureId;
    private final boolean supported;
    private boolean automatic;
    private boolean showing;

    MobilePip(Activity activity, MethodChannel channel, long textureId) {
        this.activity = activity;
        this.channel = channel;
        this.textureId = textureId;
        supported = activity.getPackageManager().hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE);
        channel.setMethodCallHandler(this);
    }

    @Override public void onMethodCall(MethodCall call, MethodChannel.Result result) {
        Number id = call.argument("textureId");
        if (id == null || id.longValue() != textureId) {
            result.error("stale", "播放器会话已关闭或切换。", null);
            return;
        }
        if (!supported) {
            result.success(call.method.equals("update") ? null : false);
            return;
        }
        Number aspect = call.argument("aspect");
        if (aspect == null || !Double.isFinite(aspect.doubleValue()) || aspect.doubleValue() <= 0) {
            result.error("input", "无效的小窗画面比例。", null);
            return;
        }
        // Android accepts ratios from 1/2.39 to 2.39 inclusive.
        int width = (int)Math.max(419, Math.min(2390, Math.round(aspect.doubleValue() * 1000)));
        PictureInPictureParams.Builder params = new PictureInPictureParams.Builder()
            .setAspectRatio(new Rational(width, 1000));
        try {
            switch (call.method) {
                case "prepare":
                case "update":
                    boolean enabled = Boolean.TRUE.equals(call.argument("auto"));
                    if (Build.VERSION.SDK_INT >= 31) params.setAutoEnterEnabled(enabled);
                    activity.setPictureInPictureParams(params.build());
                    automatic = enabled;
                    boolean prepare = call.method.equals("prepare");
                    // A BT retry replaces the texture without another Activity mode change.
                    if (prepare && activity.isInPictureInPictureMode()) started();
                    result.success(prepare ? true : null);
                    break;
                case "enter":
                    result.success(activity.enterPictureInPictureMode(params.build()));
                    break;
                default:
                    result.notImplemented();
            }
        } catch (IllegalStateException | IllegalArgumentException e) {
            result.error("pip", "系统暂时无法开启小窗播放。", e.getMessage());
        }
    }

    void onUserLeaveHint() {
        if (Build.VERSION.SDK_INT < 31 && automatic && !showing) {
            // If entry is denied, normal onStop handling pauses the session.
            try {
                if (!activity.enterPictureInPictureMode(new PictureInPictureParams.Builder().build())) {
                    Log.i("Togata", "系统未允许自动进入小窗。");
                }
            } catch (IllegalStateException e) {
                Log.w("Togata", "当前窗口状态不允许自动进入小窗。", e);
            }
        }
    }

    void started() {
        if (showing) return;
        showing = true;
        channel.invokeMethod("started", Collections.singletonMap("textureId", textureId));
    }

    // The mode-change callback alone cannot distinguish expanding from dismissing.
    // onResume confirms fullscreen, onStop confirms the window is no longer visible.
    void stopped(boolean background) {
        if (!showing) return;
        showing = false;
        Map<String, Object> event = new HashMap<>();
        event.put("textureId", textureId);
        event.put("background", background);
        channel.invokeMethod("stopped", event);
    }

    void close() {
        channel.setMethodCallHandler(null);
        if (Build.VERSION.SDK_INT >= 31 && automatic) {
            activity.setPictureInPictureParams(new PictureInPictureParams.Builder().setAutoEnterEnabled(false).build());
        }
    }
}
