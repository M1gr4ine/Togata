package app.togata.next;

import android.content.Context;
import android.content.Intent;
import android.content.res.AssetManager;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import androidx.annotation.NonNull;
import androidx.core.content.FileProvider;
import androidx.core.view.WindowCompat;
import androidx.core.view.WindowInsetsCompat;
import androidx.core.view.WindowInsetsControllerCompat;
import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodChannel;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.net.InetAddress;
import java.net.URI;
import java.net.UnknownHostException;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Hosts the Android catalog channel and owns the player for this Flutter engine. */
public final class MainActivity extends FlutterActivity {
    // Serialize catalog installation across activity recreations. Dart reads ordinary files.
    private static final ExecutorService assets = Executors.newSingleThreadExecutor();
    private MethodChannel channel;
    private MobilePlayer mobilePlayer;
    private MobileUpdate mobileUpdate;
    private boolean playerFullscreen;
    private final ConnectivityManager.NetworkCallback networkChanges = new ConnectivityManager.NetworkCallback() {
        @Override public void onAvailable(Network network) {
            MobilePlayer.discardIdleConnections();
            if (channel != null) channel.invokeMethod("networkAvailable", null);
        }
    };

    @Override public void configureFlutterEngine(@NonNull FlutterEngine engine) {
        super.configureFlutterEngine(engine);
        mobilePlayer = new MobilePlayer(this, engine);
        mobileUpdate = new MobileUpdate(this);
        SecretVault.register(engine.getDartExecutor().getBinaryMessenger(), getApplicationContext());
        MobileExtras.register(this, engine.getDartExecutor().getBinaryMessenger());
        MobileDns dns = new MobileDns(this);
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
                        result.success(dns.vpnRoutes(InetAddress.getByAddress(call.arguments())));
                    } catch (UnknownHostException e) {
                        result.error("address", "无效的网络地址。", null);
                    }
                    break;
                default:
                    result.notImplemented();
            }
        });
        getSystemService(ConnectivityManager.class).registerDefaultNetworkCallback(
            networkChanges, new Handler(Looper.getMainLooper()));
    }

    @Override public void cleanUpFlutterEngine(@NonNull FlutterEngine engine) {
        getSystemService(ConnectivityManager.class).unregisterNetworkCallback(networkChanges);
        MobileExtras.detach(this);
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

    @Override protected void onResume() {
        super.onResume();
        if (mobilePlayer != null) mobilePlayer.onResume();
    }

    @Override protected void onPause() {
        if (mobilePlayer != null) mobilePlayer.onPause();
        super.onPause();
    }

    @Override protected void onStop() {
        if (mobilePlayer != null) mobilePlayer.onStop();
        super.onStop();
    }

    @Override protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        if (mobileUpdate != null && mobileUpdate.onActivityResult(requestCode)) return;
        if (MobileExtras.handle(this, requestCode, resultCode, data)) return;
        super.onActivityResult(requestCode, resultCode, data);
    }

    private static Map<String, String> installCatalog(Context context) throws Exception {
        File content = new File(context.getFilesDir(), "catalog/content");
        File profile = new File(context.getFilesDir(), "profile");
        Files.createDirectories(profile.toPath());
        long version = context.getPackageManager().getPackageInfo(context.getPackageName(), 0).lastUpdateTime;
        android.content.SharedPreferences preferences = context.getSharedPreferences("catalog", MODE_PRIVATE);
        if (version != preferences.getLong("installed", -1) || !new File(content, "films.json").isFile()) {
            copyAsset(context.getAssets(), "content", content);
            preferences.edit().putLong("installed", version).apply();
        }
        Map<String, String> paths = new HashMap<>();
        paths.put("content", content.getAbsolutePath());
        paths.put("profile", profile.getAbsolutePath());
        return paths;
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
            Uri uri;
            if (url.startsWith("/")) {
                File folder = new File(getFilesDir(), "catalog/content/videos").getCanonicalFile();
                File file = new File(url).getCanonicalFile();
                if (!file.isFile() || !file.toPath().startsWith(folder.toPath())) return false;
                uri = FileProvider.getUriForFile(this, getPackageName() + ".videos", file);
                view.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
            } else {
                URI source = URI.create(url);
                if (!"https".equalsIgnoreCase(source.getScheme()) || source.getHost() == null
                    || source.getUserInfo() != null || source.getFragment() != null
                    || !source.getPath().matches("(?i).+\\.(mp4|m4v|mkv|webm|mov)")) return false;
                uri = Uri.parse(source.toASCIIString());
            }
            view.setDataAndType(uri, "video/*");
            view.putExtra(Intent.EXTRA_TITLE, title);
            startActivity(view);
            return true;
        } catch (IOException | RuntimeException ex) {
            return false;
        }
    }
}
