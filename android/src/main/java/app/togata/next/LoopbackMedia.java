package app.togata.next;

import java.io.File;
import java.io.IOException;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * 标题：Android libmpv 播放地址校验
 * 功能：只接受应用随附视频、私有目录中经导入的视频或 Rust 中继的本机会话地址。
 * 作者：Togata contributors
 * 创建日期：2026-12-25 16:40:00
 */
final class LoopbackMedia {
    private static final Pattern LOOPBACK = Pattern.compile(
        "http://127\\.0\\.0\\.1:([1-9][0-9]{3,4})/[a-f0-9]{48}/[A-Za-z0-9]+(?:\\.[A-Za-z0-9]+)?");
    private static final Pattern MEDIA = Pattern.compile("(?i).+\\.(mp4|m4v|mkv|webm|mov)$");
    private static final Pattern IMPORT = Pattern.compile(
        "[a-f0-9]{32}\\.(mp4|m4v|mkv|webm|mov|avi|flv|mpeg|mpg|m2ts|ts|wmv|ogv|vob)");
    private static final long MAX_IMPORT_BYTES = 16L << 30;

    private LoopbackMedia() {}

    static String validate(File files, String address, boolean hls, boolean bt) throws IOException {
        if (address == null || address.isEmpty()) throw new IOException("缺少播放地址。");
        if (bt && hls) throw new IOException("BT 不能作为 HLS 打开。");
        File candidate = new File(address);
        if (candidate.isAbsolute()) {
            if (address.startsWith("//") || address.startsWith("\\\\")) {
                throw new IOException("请选择本机视频。");
            }
            File folder = new File(files, "catalog/content/videos").getCanonicalFile();
            File file = candidate.getCanonicalFile();
            // Flutter resolves the stored relative import name before invoking
            // mpv. Do not follow links from the private import area or let a
            // local playlist take the loopback HLS/BT path.
            File imports = new File(files.getCanonicalFile(), "profile/imports");
            if (imports.equals(file.getParentFile()) && imports.equals(candidate.getParentFile())
                    && !hls && !bt && address.equals(file.getAbsolutePath())
                    && IMPORT.matcher(file.getName()).matches() && file.isFile()) {
                long size = file.length();
                if (size > 0 && size <= MAX_IMPORT_BYTES) return file.getPath();
            }
            if (imports.equals(candidate.getParentFile())) {
                throw new IOException("本机影片不在已导入的文件中。");
            }
            if (hls || bt || !file.toPath().startsWith(folder.toPath()) || !file.isFile()
                    || !MEDIA.matcher(file.getName()).matches()) {
                throw new IOException("本地视频不在允许的目录。");
            }
            return file.getPath();
        }
        Matcher route = LOOPBACK.matcher(address);
        if (!route.matches()) throw new IOException("视频未经过应用内的本机中继。");
        int port = Integer.parseInt(route.group(1));
        if (port < 1024 || port > 65535) throw new IOException("本机中继端口无效。");
        return address;
    }
}
