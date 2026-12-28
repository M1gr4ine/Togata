package app.togata.next;

import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.Intent;
import android.content.pm.ActivityInfo;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.content.pm.Signature;
import android.net.Uri;
import android.os.Build;
import android.provider.Settings;
import androidx.core.content.FileProvider;
import androidx.core.content.pm.PackageInfoCompat;
import io.flutter.plugin.common.MethodChannel;
import java.io.File;
import java.util.Arrays;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * 标题：Android 应用更新
 * 功能：核对更新包和已安装版本的身份，授权后将缓存的 APK 只读交给系统安装器。
 * 作者：Togata contributors
 * 创建日期：2026-12-25 11:41:08
 */
final class MobileUpdate {
    private static final int INSTALL_SETTINGS = 4644;
    private static final String APK_MIME = "application/vnd.android.package-archive";
    private static final ExecutorService IO = Executors.newSingleThreadExecutor();

    private final Activity activity;
    private final PackageManager packages;
    private final String packageName;
    private final File apk;
    private MethodChannel.Result settingsResult;
    private boolean detached;

    MobileUpdate(Activity activity) {
        this.activity = activity;
        packages = activity.getPackageManager();
        packageName = activity.getPackageName();
        String abi = Arrays.stream(Build.SUPPORTED_ABIS)
            .filter(name -> name.equals("arm64-v8a") || name.equals("x86_64"))
            .findFirst().orElseThrow(IllegalStateException::new);
        apk = new File(activity.getCacheDir(), "updates/Togata-Android-" + abi + ".apk");
    }

    void info(MethodChannel.Result result) {
        try {
            PackageInfo installed = packages.getPackageInfo(packageName, 0);
            Map<String, String> info = new HashMap<>();
            info.put("version", installed.versionName);
            info.put("apk", apk.getAbsolutePath());
            result.success(info);
        } catch (PackageManager.NameNotFoundException | SecurityException failure) {
            result.error("update", "无法读取已安装的 Togata 版本。", null);
        }
    }

    void install(Object argument, MethodChannel.Result result) {
        if (!(argument instanceof String version) || version.isEmpty()) {
            result.error("apk", "缺少更新包的版本号。", null);
            return;
        }
        IO.execute(() -> {
            try {
                if (!apk.isFile()) {
                    activity.runOnUiThread(() -> result.error("missingApk", "更新包已被清理，请重新下载。", null));
                    return;
                }
                verifyApk(version);
            } catch (IllegalArgumentException failure) {
                activity.runOnUiThread(() -> result.error("apk", failure.getMessage(), null));
                return;
            } catch (PackageManager.NameNotFoundException | SecurityException failure) {
                activity.runOnUiThread(() -> result.error("update", "无法读取已安装的 Togata 签名。", null));
                return;
            }
            activity.runOnUiThread(() -> launchInstaller(result));
        });
    }

    @SuppressWarnings("deprecation") // Android 8.0/8.1 only expose GET_SIGNATURES.
    private void verifyApk(String version) throws PackageManager.NameNotFoundException {
        int flags = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
            ? PackageManager.GET_SIGNING_CERTIFICATES : PackageManager.GET_SIGNATURES;
        PackageInfo update = packages.getPackageArchiveInfo(apk.getAbsolutePath(), flags);
        if (update == null || !packageName.equals(update.packageName) || !version.equals(update.versionName)) {
            throw new IllegalArgumentException("更新包无效，或应用和版本与发布信息不符。");
        }
        PackageInfo installed = packages.getPackageInfo(packageName, flags);
        if (PackageInfoCompat.getLongVersionCode(update) <= PackageInfoCompat.getLongVersionCode(installed)) {
            throw new IllegalArgumentException("更新包的构建号没有高于当前安装版本。");
        }
        Signature[] current = signers(installed);
        Signature[] incoming = signers(update);
        if (current == null || incoming == null || current.length == 0 || incoming.length == 0 ||
            !new HashSet<>(Arrays.asList(current)).equals(new HashSet<>(Arrays.asList(incoming)))) {
            throw new IllegalArgumentException("更新包签名与当前安装的 Togata 不一致。");
        }
    }

    @SuppressWarnings("deprecation")
    private static Signature[] signers(PackageInfo info) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return info.signatures;
        return info.signingInfo == null ? null : info.signingInfo.getApkContentsSigners();
    }

    private void launchInstaller(MethodChannel.Result result) {
        if (detached || activity.isFinishing() || activity.isDestroyed()) {
            result.error("cancelled", "安装界面已关闭。", null);
            return;
        }
        try {
            if (!packages.canRequestPackageInstalls()) {
                result.error("permission", "请允许 Togata 安装未知应用。", null);
                return;
            }
            Uri uri = FileProvider.getUriForFile(activity, packageName + ".videos", apk);
            Intent install = new Intent(Intent.ACTION_VIEW).setDataAndType(uri, APK_MIME)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
            // Do not grant the APK URI to a third-party app that registers the same MIME type.
            List<ResolveInfo> handlers = packages.queryIntentActivities(install,
                PackageManager.MATCH_DEFAULT_ONLY | PackageManager.MATCH_SYSTEM_ONLY);
            if (handlers.isEmpty()) {
                result.error("installer", "手机上没有可用的系统安装器。", null);
                return;
            }
            ActivityInfo installer = handlers.get(0).activityInfo;
            activity.startActivity(install.setClassName(installer.packageName, installer.name));
            result.success(null);
        } catch (ActivityNotFoundException | SecurityException | IllegalArgumentException failure) {
            result.error("installer", "无法打开 Android 系统安装器。", null);
        }
    }

    void openSettings(MethodChannel.Result result) {
        if (settingsResult != null) {
            result.error("busy", "安装权限设置已打开。", null);
            return;
        }
        try {
            if (packages.canRequestPackageInstalls()) {
                result.success(true);
                return;
            }
            settingsResult = result;
            Intent settings = new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.fromParts("package", packageName, null));
            activity.startActivityForResult(settings, INSTALL_SETTINGS);
        } catch (ActivityNotFoundException | SecurityException failure) {
            settingsResult = null;
            result.error("settings", "无法打开系统的安装权限设置。", null);
        }
    }

    boolean onActivityResult(int requestCode) {
        if (requestCode != INSTALL_SETTINGS) return false;
        MethodChannel.Result result = settingsResult;
        settingsResult = null;
        // The settings activity does not return whether the user granted permission.
        if (result != null) {
            try {
                result.success(packages.canRequestPackageInstalls());
            } catch (SecurityException failure) {
                result.error("settings", "无法读取系统的安装权限。", null);
            }
        }
        return true;
    }

    void detach() {
        detached = true;
        if (settingsResult != null) {
            settingsResult.error("cancelled", "安装权限设置已退出。", null);
            settingsResult = null;
        }
    }
}
