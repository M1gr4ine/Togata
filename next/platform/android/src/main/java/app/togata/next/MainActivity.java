package app.togata.next;

import android.content.Context;
import android.content.Intent;
import android.content.res.AssetManager;
import android.net.Uri;
import androidx.annotation.NonNull;
import androidx.core.content.FileProvider;
import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodChannel;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.net.URI;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public final class MainActivity extends FlutterActivity {
    // Serialize catalog installation across activity recreations. Dart reads ordinary files.
    private static final ExecutorService assets = Executors.newSingleThreadExecutor();
    private MethodChannel channel;

    @Override public void configureFlutterEngine(@NonNull FlutterEngine engine) {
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
                default:
                    result.notImplemented();
            }
        });
    }

    @Override public void cleanUpFlutterEngine(@NonNull FlutterEngine engine) {
        channel.setMethodCallHandler(null);
        super.cleanUpFlutterEngine(engine);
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
