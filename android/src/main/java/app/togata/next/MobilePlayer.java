package app.togata.next;

import android.app.Activity;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.media.AudioAttributes;
import android.media.AudioFocusRequest;
import android.media.AudioManager;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;
import android.util.DisplayMetrics;
import android.view.Surface;
import android.view.WindowManager;

import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.view.TextureRegistry;

import java.io.IOException;
import java.util.Collections;
import java.util.HashMap;
import java.util.Map;

/**
 * 标题：Android libmpv 宿主
 * 功能：管理 Flutter 视频 Surface、音频焦点、屏幕亮度和应用前后台状态。
 * 作者：Togata contributors
 * 创建日期：2026-12-25 18:00:00
 */
public final class MobilePlayer implements MethodChannel.MethodCallHandler {
    private static final Handler MAIN = new Handler(Looper.getMainLooper());

    private final Activity activity;
    private final Context context;
    private final AudioManager audio;
    private final TextureRegistry textures;
    private final MethodChannel channel;
    private final MethodChannel pipChannel;
    private final BroadcastReceiver noisy = new BroadcastReceiver() {
        @Override public void onReceive(Context ignored, Intent intent) {
            if (AudioManager.ACTION_AUDIO_BECOMING_NOISY.equals(intent.getAction())
                    && active != null && active.focusRequestActive) {
                pause(active);
            }
        }
    };

    private Session active;
    private boolean foreground = true;

    private static native long retainSurface(Surface surface);
    private static native void releaseSurface(long wid);

    public MobilePlayer(Activity activity, FlutterEngine engine) {
        this.activity = activity;
        this.context = activity.getApplicationContext();
        audio = context.getSystemService(AudioManager.class);
        textures = engine.getRenderer();
        channel = new MethodChannel(engine.getDartExecutor().getBinaryMessenger(), "app.togata/player");
        pipChannel = new MethodChannel(engine.getDartExecutor().getBinaryMessenger(), "app.togata/pip");

        IntentFilter filter = new IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY);
        if (Build.VERSION.SDK_INT >= 33) context.registerReceiver(noisy, filter, Context.RECEIVER_NOT_EXPORTED);
        else context.registerReceiver(noisy, filter);
        channel.setMethodCallHandler(this);
    }

    @Override public void onMethodCall(MethodCall call, MethodChannel.Result result) {
        try {
            switch (call.method) {
                case "openSurface": {
                    boolean bt = Boolean.TRUE.equals(call.argument("bt"));
                    boolean hls = Boolean.TRUE.equals(call.argument("hls"));
                    String address = LoopbackMedia.validate(context.getFilesDir(), call.argument("url"), hls, bt);
                    if (active != null) {
                        result.error("busy", "请先关闭当前播放会话。", null);
                        return;
                    }
                    if (bt && !foreground) {
                        result.error("background", "应用在后台，不能开始 BT 播放。", null);
                        return;
                    }
                    Number brightness = call.argument("brightness");
                    if (brightness != null) finite(brightness);
                    Session session = new Session(brightness);
                    active = session;

                    Map<String, Object> opened = new HashMap<>();
                    opened.put("textureId", session.texture.id());
                    opened.put("wid", session.wid);
                    opened.put("width", session.texture.getWidth());
                    opened.put("height", session.texture.getHeight());
                    opened.put("foreground", foreground);
                    opened.put("url", address);
                    // The player derives its screenshot directory from the host, never from open arguments.
                    opened.put("filesDir", context.getFilesDir().getAbsolutePath());
                    result.success(opened);
                    return;
                }
                case "closeSurface":
                case "brightness":
                case "focus":
                case "awake":
                    break;
                default:
                    result.notImplemented();
                    return;
            }

            Number textureId = call.argument("textureId");
            Session session = active;
            if (textureId == null || session == null || session.texture.id() != textureId.longValue()) {
                result.error("stale", "播放器会话已关闭或切换。", null);
                return;
            }
            switch (call.method) {
                case "closeSurface":
                    closeCurrent();
                    result.success(null);
                    break;
                case "brightness":
                    result.success(session.setBrightness(session.brightness() + finite(call.argument("delta"))));
                    break;
                case "focus":
                    result.success(session.focus(requiredEnabled(call)));
                    break;
                case "awake":
                    keepAwake(requiredEnabled(call) && foreground);
                    result.success(null);
                    break;
                default:
                    throw new IllegalStateException("未知的播放宿主操作。");
            }
        } catch (Settings.SettingNotFoundException e) {
            result.error("brightness", "无法读取当前屏幕亮度。", null);
        } catch (IOException | IllegalArgumentException e) {
            result.error("input", e.getMessage(), null);
        } catch (RuntimeException e) {
            result.error("player", "播放器操作失败，请重试。", null);
        }
    }

    private static boolean requiredEnabled(MethodCall call) {
        Boolean value = call.argument("enabled");
        if (value == null) throw new IllegalArgumentException("缺少启用状态。");
        return value;
    }

    private static double finite(Number number) {
        if (number == null || !Double.isFinite(number.doubleValue())) {
            throw new IllegalArgumentException("无效的屏幕亮度。");
        }
        return number.doubleValue();
    }

    private void keepAwake(boolean enabled) {
        if (enabled) activity.getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        else activity.getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
    }

    private void event(String method, Session session) {
        channel.invokeMethod(method, Collections.singletonMap("textureId", session.texture.id()));
    }

    private void pause(Session session) {
        session.focus(false);
        keepAwake(false);
        event("pause", session);
    }

    public void onUserLeaveHint() {
        if (active != null && active.focusGranted) active.pip.onUserLeaveHint();
    }

    public void onPipStarted() {
        if (active != null) active.pip.started();
    }

    // PiP is visible while paused. Only onStop makes the player lose visibility.
    public void onStart() {
        foreground = true;
        if (activity.isInPictureInPictureMode()) onPipStarted();
    }

    public void onResume() {
        if (active != null) active.pip.stopped(false);
    }

    public void onStop() {
        foreground = false;
        if (active != null) {
            pause(active);
            active.pip.stopped(true);
        }
    }

    private void closeCurrent() {
        Session previous = active;
        active = null;
        keepAwake(false);
        previous.close();
    }

    public void dispose() {
        channel.setMethodCallHandler(null);
        context.unregisterReceiver(noisy);
        if (active != null) closeCurrent();
    }

    private final class Session {
        final MobilePip pip;
        final TextureRegistry.SurfaceProducer texture;
        final long wid;
        final float originalBrightness;
        final AudioFocusRequest audioRequest;

        boolean focusRequestActive;
        boolean focusGranted;

        Session(Number brightness) {
            originalBrightness = activity.getWindow().getAttributes().screenBrightness;
            texture = textures.createSurfaceProducer(TextureRegistry.SurfaceLifecycle.manual);
            long window = 0;
            try {
                DisplayMetrics screen = activity.getResources().getDisplayMetrics();
                int landscapeWidth = Math.max(screen.widthPixels, screen.heightPixels);
                int landscapeHeight = Math.min(screen.widthPixels, screen.heightPixels);
                double scale = Math.min(1, Math.min(1920.0 / landscapeWidth, 1080.0 / landscapeHeight));
                int width = Math.max(1, (int)Math.round(landscapeWidth * scale));
                int height = Math.max(1, (int)Math.round(landscapeHeight * scale));
                texture.setSize(width, height);
                window = retainSurface(texture.getSurface());
                if (window == 0) throw new IllegalStateException("无法保留视频 Surface。");
                audioRequest = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                    .setAudioAttributes(new AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build())
                    .setWillPauseWhenDucked(true)
                    .setOnAudioFocusChangeListener(this::onAudioFocusChange, MAIN)
                    .build();
                if (brightness != null) setBrightness(brightness.doubleValue());
                pip = new MobilePip(activity, pipChannel, texture.id());
                wid = window;
            } catch (RuntimeException e) {
                if (window != 0) releaseSurface(window);
                texture.release();
                setWindowBrightness(originalBrightness);
                throw e;
            }
        }

        boolean focus(boolean enabled) {
            if (!enabled) {
                if (focusRequestActive) {
                    focusRequestActive = false;
                    focusGranted = false;
                    audio.abandonAudioFocusRequest(audioRequest);
                }
                return true;
            }
            if (!foreground) return false;
            if (!focusRequestActive) {
                focusGranted = audio.requestAudioFocus(audioRequest) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED;
                focusRequestActive = focusGranted;
            }
            return focusGranted;
        }

        private void onAudioFocusChange(int change) {
            if (active != this || !focusRequestActive || !foreground) return;
            switch (change) {
                case AudioManager.AUDIOFOCUS_GAIN:
                    if (!focusGranted) {
                        focusGranted = true;
                        event("focusGained", this);
                    }
                    break;
                case AudioManager.AUDIOFOCUS_LOSS_TRANSIENT:
                case AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK:
                    if (focusGranted) {
                        focusGranted = false;
                        keepAwake(false);
                        event("focusLost", this);
                    }
                    break;
                case AudioManager.AUDIOFOCUS_LOSS:
                    pause(this);
                    break;
                default:
                    break;
            }
        }

        double brightness() throws Settings.SettingNotFoundException {
            float current = activity.getWindow().getAttributes().screenBrightness;
            if (current >= 0) return current;
            return Settings.System.getInt(context.getContentResolver(), Settings.System.SCREEN_BRIGHTNESS) / 255.0;
        }

        double setBrightness(double value) {
            float brightness = (float)Math.max(.01, Math.min(1, value));
            setWindowBrightness(brightness);
            return brightness;
        }

        private void setWindowBrightness(float value) {
            WindowManager.LayoutParams params = activity.getWindow().getAttributes();
            params.screenBrightness = value;
            activity.getWindow().setAttributes(params);
        }

        void close() {
            try {
                focus(false);
                setWindowBrightness(originalBrightness);
                pip.close();
            } finally {
                try {
                    releaseSurface(wid);
                } finally {
                    texture.release();
                }
            }
        }
    }
}
