package app.togata.next;

import android.content.ActivityNotFoundException;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.res.AssetManager;
import android.content.res.Configuration;
import android.net.ConnectivityManager;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import androidx.annotation.NonNull;
import androidx.core.view.WindowCompat;
import androidx.core.view.WindowInsetsCompat;
import androidx.core.view.WindowInsetsControllerCompat;
import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodChannel;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.net.URI;
import java.net.UnknownHostException;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.Collections;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * 标题：Android 应用入口
 * 功能：注册片库和播放通道，向共享传输核心提供 Android 证书和 VPN 路由。
 * 作者：Togata contributors
 * 创建日期：2026-12-25 01:31:11
 */
public final class MainActivity extends FlutterActivity {
    static {
        System.loadLibrary("mpv");
        System.loadLibrary("togata_core");
    }
    private static native int initPlayback(Context application);
    private static native void initTransport(Context application, MobileDns dns);
    private static native void networkChanged();

    private static final int SCAN_SYNC_QR = 4642;
    // Serialize catalog installation across activity recreations. Dart reads ordinary files.
    private static final ExecutorService assets = Executors.newSingleThreadExecutor();
    private MethodChannel channel;
    private MobilePlayer mobilePlayer;
    private MobileUpdate mobileUpdate;
    private final MobileImports mobileImports = new MobileImports();
    private MethodChannel.Result syncQrResult;
    private boolean playerFullscreen;
    private MobileDns.Changes networkChanges;

    @Override public void configureFlutterEngine(@NonNull FlutterEngine engine) {
        super.configureFlutterEngine(engine);
        int status = initPlayback(getApplicationContext());
        if (status != 0) throw new IllegalStateException("无法初始化 Android 播放组件：" + status);
        MobileDns dns = new MobileDns(this);
        initTransport(getApplicationContext(), dns);
        mobilePlayer = new MobilePlayer(this, engine);
        mobileUpdate = new MobileUpdate(this);
        SecretVault.register(engine.getDartExecutor().getBinaryMessenger(), getApplicationContext());
        MobileExtras.register(this, engine.getDartExecutor().getBinaryMessenger());
        channel = new MethodChannel(engine.getDartExecutor().getBinaryMessenger(), "app.togata/mobile");
        channel.setMethodCallHandler((call, result) -> {
            switch (call.method) {
                case "paths":
                    assets.execute(() -> {
                        try {
                            Map<String, String> paths = installCatalog(getApplicationContext());
                            runOnUiThread(() -> result.success(paths));
                        } catch (Exception ex) {
                            runOnUiThread(() -> result.error("catalog", "片库准备失败，请检查剩余空间。", null));
                        }
                    });
                    break;
                case "openVideo":
                    result.success(openVideo(call.argument("url"), call.argument("title")));
                    break;
                case "pickImport":
                case "readPortable":
                case "writePortable":
                case "saveSubtitle":
                    mobileImports.pick(this, call, result);
                    break;
                case "scanSyncQr":
                    scanSyncQr(result);
                    break;
                case "updateInfo":
                    mobileUpdate.info(result);
                    break;
                case "installUpdate":
                    mobileUpdate.install(call.arguments, result);
                    break;
                case "openInstallSettings":
                    mobileUpdate.openSettings(result);
                    break;
                case "playerFullscreen":
                    playerFullscreen = Boolean.TRUE.equals(call.arguments);
                    applyPlayerBars();
                    result.success(null);
                    break;
                case "vpnRoutes":
                    try {
                        result.success(dns.vpnRoutes((byte[]) call.arguments));
                    } catch (UnknownHostException e) {
                        result.error("address", "无效的网络地址。", null);
                    }
                    break;
                default:
                    result.notImplemented();
            }
        });
        Handler networkHandler = new Handler(Looper.getMainLooper());
        ConnectivityManager networks = getSystemService(ConnectivityManager.class);
        networkChanges = new MobileDns.Changes(networkHandler, networks.getActiveNetwork(), routeChanged -> {
            if (routeChanged) {
                networkChanged();
                MobileDns.cancelTrackerRequests();
            }
            if (channel != null) channel.invokeMethod(routeChanged ? "networkChanged" : "networkRefresh", null);
        });
        networks.registerDefaultNetworkCallback(networkChanges, networkHandler);
    }

    @Override public void cleanUpFlutterEngine(@NonNull FlutterEngine engine) {
        if (networkChanges != null) {
            networkChanges.close();
            getSystemService(ConnectivityManager.class).unregisterNetworkCallback(networkChanges);
            networkChanges = null;
        }
        MobileExtras.detach(this);
        mobileImports.detach();
        if (syncQrResult != null) {
            MethodChannel.Result result = syncQrResult;
            syncQrResult = null;
            finishActivity(SCAN_SYNC_QR);
            result.success(null);
        }
        mobileUpdate.detach();
        mobileUpdate = null;
        if (mobilePlayer != null) {
            mobilePlayer.dispose();
            mobilePlayer = null;
        }
        if (channel != null) {
            channel.setMethodCallHandler(null);
            channel = null;
        }
        super.cleanUpFlutterEngine(engine);
    }

    private void applyPlayerBars() {
        WindowInsetsControllerCompat controller =
            WindowCompat.getInsetsController(getWindow(), getWindow().getDecorView());
        int bars = WindowInsetsCompat.Type.systemBars();
        if (playerFullscreen) {
            controller.setSystemBarsBehavior(WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
            controller.hide(bars);
        } else {
            controller.setSystemBarsBehavior(WindowInsetsControllerCompat.BEHAVIOR_DEFAULT);
            controller.show(bars);
        }
    }

    @Override public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus && playerFullscreen) applyPlayerBars();
    }

    @Override public void onPostResume() {
        super.onPostResume();
        // Flutter restores its own system UI flags in onPostResume.
        if (playerFullscreen) applyPlayerBars();
    }

    @Override public void onUserLeaveHint() {
        super.onUserLeaveHint();
        if (mobilePlayer != null) mobilePlayer.onUserLeaveHint();
    }

    @Override public void onPictureInPictureModeChanged(boolean inPip, Configuration config) {
        super.onPictureInPictureModeChanged(inPip, config);
        if (inPip && mobilePlayer != null) mobilePlayer.onPipStarted();
    }

    @Override protected void onStart() {
        super.onStart();
        if (mobilePlayer != null) mobilePlayer.onStart();
    }

    @Override protected void onResume() {
        super.onResume();
        if (mobilePlayer != null) mobilePlayer.onResume();
    }

    @Override protected void onStop() {
        if (mobilePlayer != null) mobilePlayer.onStop();
        super.onStop();
    }

    @Override protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        if (requestCode == SCAN_SYNC_QR) {
            MethodChannel.Result result = syncQrResult;
            syncQrResult = null;
            if (result != null) {
                switch (resultCode) {
                    case RESULT_CANCELED -> result.success(null);
                    case SyncQrActivity.CAMERA_DENIED ->
                        result.error("camera_denied", "请允许 Togata 使用相机。", null);
                    case SyncQrActivity.CAMERA_UNAVAILABLE ->
                        result.error("camera_unavailable", "相机当前不可用。", null);
                    case SyncQrActivity.MANUAL_INPUT ->
                        result.success(Collections.singletonMap("mode", "manual"));
                    case RESULT_OK -> {
                        String text = data == null ? null : data.getStringExtra(SyncQrActivity.SCAN_TEXT);
                        if (text == null || text.isEmpty()) {
                            result.error("scan_failed", "未读取到二维码内容。", null);
                        } else {
                            result.success(text);
                        }
                    }
                    default -> result.error("scan_failed", "二维码扫描失败。", null);
                }
            }
            return;
        }
        if (mobileImports.handle(this, requestCode, resultCode, data)) return;
        if (mobileUpdate != null && mobileUpdate.onActivityResult(requestCode)) return;
        if (MobileExtras.handle(this, requestCode, resultCode, data)) return;
        super.onActivityResult(requestCode, resultCode, data);
    }

    private void scanSyncQr(MethodChannel.Result result) {
        if (syncQrResult != null) {
            result.error("scan_failed", "请先结束当前扫码。", null);
            return;
        }
        if (!getPackageManager().hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY)) {
            result.error("camera_unavailable", "此设备没有可用相机。", null);
            return;
        }
        syncQrResult = result;
        try {
            startActivityForResult(new Intent(this, SyncQrActivity.class), SCAN_SYNC_QR);
        } catch (ActivityNotFoundException | SecurityException ex) {
            syncQrResult = null;
            result.error("scan_failed", "无法打开扫码页面。", null);
        }
    }

    private static Map<String, String> installCatalog(Context context) throws Exception {
        File content = new File(context.getFilesDir(), "catalog/content");
        File profile = new File(context.getFilesDir(), "profile");
        Files.createDirectories(profile.toPath());
        long version = context.getPackageManager().getPackageInfo(context.getPackageName(), 0).lastUpdateTime;
        android.content.SharedPreferences preferences = context.getSharedPreferences("catalog", MODE_PRIVATE);
        if (version != preferences.getLong("installed", -1) || !new File(content, "discover.json").isFile()) {
            if (content.exists()) clearCatalog(content);
            copyAsset(context.getAssets(), "content", content);
            preferences.edit().putLong("installed", version).apply();
        }
        Map<String, String> paths = new HashMap<>();
        paths.put("content", content.getAbsolutePath());
        paths.put("profile", profile.getAbsolutePath());
        paths.put("btCache", new File(context.getCacheDir(), "bt-playback").getAbsolutePath());
        return paths;
    }

    private static void clearCatalog(File entry) throws IOException {
        if (Files.isDirectory(entry.toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS)) {
            try (var children = Files.newDirectoryStream(entry.toPath())) {
                for (var child : children) clearCatalog(child.toFile());
            }
        }
        Files.delete(entry.toPath());
    }

    private static void copyAsset(AssetManager manager, String path, File target) throws IOException {
        String[] children = manager.list(path);
        if (children != null && children.length > 0) {
            Files.createDirectories(target.toPath());
            for (String name : children) copyAsset(manager, path + "/" + name, new File(target, name));
        } else {
            try (InputStream input = manager.open(path)) {
                Files.copy(input, target.toPath(), StandardCopyOption.REPLACE_EXISTING);
            }
        }
    }

    private boolean openVideo(String url, String title) {
        if (url == null || url.trim().isEmpty()) return false;
        try {
            Intent view = new Intent(Intent.ACTION_VIEW);
            URI source = URI.create(url);
            if (!"https".equalsIgnoreCase(source.getScheme()) || source.getHost() == null
                || source.getUserInfo() != null || source.getFragment() != null
                || !source.getPath().matches("(?i).+\\.(mp4|m4v|mkv|webm|mov)")) return false;
            view.setDataAndType(Uri.parse(source.toASCIIString()), "video/*");
            view.putExtra(Intent.EXTRA_TITLE, title);
            startActivity(view);
            return true;
        } catch (IllegalArgumentException | ActivityNotFoundException | SecurityException ex) {
            return false;
        }
    }
}
