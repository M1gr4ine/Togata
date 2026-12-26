package app.togata.next;

import java.io.File;
import java.io.IOException;
import java.nio.file.Files;
import org.junit.Rule;
import org.junit.Test;
import org.junit.rules.TemporaryFolder;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertThrows;
import static org.junit.Assert.assertTrue;

/**
 * 标题：Android 视频入口回归
 * 功能：验证 libmpv 只接收随附视频、私有导入文件及 Rust 回环中继地址。
 * 作者：Togata contributors
 * 创建日期：2026-12-25 16:40:00
 */
public class LoopbackMediaChecks {
    private static final String TOKEN = "0123456789abcdef0123456789abcdef0123456789abcdef";

    @Rule public final TemporaryFolder temporary = new TemporaryFolder();

    @Test public void onlyOpaquePrivateImportsCanBePlayed() throws Exception {
        File root = temporary.getRoot().getCanonicalFile();
        File dir = temporary.newFolder("profile", "imports").getCanonicalFile();
        String name = TOKEN.substring(0, 32);
        File local = new File(dir, name + ".mkv");
        Files.write(local.toPath(), new byte[]{1, 2, 3});
        String path = local.getPath();
        assertEquals(path, LoopbackMedia.validate(root, path, false, false));
        assertThrows(IOException.class, () -> LoopbackMedia.validate(root, path, true, false));
        assertThrows(IOException.class, () -> LoopbackMedia.validate(root, path, false, true));
        assertThrows(IOException.class, () -> LoopbackMedia.validate(root,
                new File(dir, "../imports/" + local.getName()).getPath(), false, false));
        for (String invalid : new String[]{"video.mp4", name + ".torrent", name + ".m3u8",
                name + ".png", name + ".mp4.exe", name.substring(1) + ".avi"}) {
            File file = new File(dir, invalid);
            Files.write(file.toPath(), new byte[]{1});
            assertThrows(IOException.class, () -> LoopbackMedia.validate(root, file.getPath(), false, false));
        }
        Files.write(local.toPath(), new byte[0]);
        assertThrows(IOException.class, () -> LoopbackMedia.validate(root, path, false, false));
    }

    @Test public void importedVideoExtensionsArePlayable() throws Exception {
        File root = temporary.getRoot().getCanonicalFile();
        File dir = temporary.newFolder("profile", "imports").getCanonicalFile();
        for (String extension : new String[]{"mp4", "m4v", "mkv", "webm", "mov", "avi", "flv", "mpeg",
                "mpg", "m2ts", "ts", "wmv", "ogv", "vob"}) {
            assertTrue(ImportedMedia.validExtension(extension));
            File file = new File(dir, TOKEN.substring(0, 32) + "." + extension);
            Files.write(file.toPath(), new byte[]{1});
            assertEquals(file.getPath(), LoopbackMedia.validate(root, file.getPath(), false, false));
        }
    }

    @Test public void catalogOnlyAcceptsBundledVideoFiles() throws Exception {
        File bundle = temporary.newFolder("catalog", "content", "videos");
        File sample = new File(bundle, "sample.mp4");
        Files.write(sample.toPath(), new byte[]{1});
        File desktop = temporary.newFolder("catalog", "content", "videos-backup");
        File outside = new File(desktop, "sample.mp4");
        Files.write(outside.toPath(), new byte[]{1});
        File playlist = new File(bundle, "sample.m3u8");
        Files.write(playlist.toPath(), new byte[]{1});
        File missing = new File(bundle, "missing.mp4");

        assertEquals(sample.getCanonicalPath(), LoopbackMedia.validate(temporary.getRoot(),
            sample.getAbsolutePath(), false, false));
        assertThrows(IOException.class, () -> LoopbackMedia.validate(temporary.getRoot(),
            sample.getAbsolutePath(), true, false));
        assertThrows(IOException.class, () -> LoopbackMedia.validate(temporary.getRoot(),
            sample.getAbsolutePath(), false, true));

        for (File rejected : new File[]{outside, playlist, missing,
                new File(bundle, "../videos-backup/sample.mp4")}) {
            assertThrows(rejected.getName(), IOException.class, () -> LoopbackMedia.validate(
                temporary.getRoot(), rejected.getAbsolutePath(), false, false));
        }
    }

    @Test public void onlyCanonicalTokenizedIpv4LoopbackAddressesAreAccepted() throws Exception {
        String hls = "http://127.0.0.1:45000/" + TOKEN + "/0.m3u8";
        String bt = "http://127.0.0.1:65535/" + TOKEN + "/video.mp4";
        assertEquals(hls, LoopbackMedia.validate(temporary.getRoot(), hls, true, false));
        assertEquals(bt, LoopbackMedia.validate(temporary.getRoot(), bt, false, true));
        assertThrows(IOException.class, () -> LoopbackMedia.validate(temporary.getRoot(), bt, true, true));

        for (String bad : new String[]{
            hls.replace("127.0.0.1", "127.0.0.2"), hls.replace("127.0.0.1", "localhost"),
            hls.replace("127.0.0.1", "[::1]"), hls.replace("127.0.0.1", "0177.0.0.1"),
            hls.replace(":45000", ":1023"), hls.replace(":45000", ":65536"),
            hls.replace(":45000", ":045000"), hls.replace(":45000", ""),
            hls.replace(TOKEN, TOKEN.substring(1)), hls.replace(TOKEN, TOKEN.toUpperCase()),
            hls + "?", hls + "#", hls.replace("/0.m3u8", "/../0.m3u8"),
            hls.replace("0.m3u8", "%30.m3u8"), hls.replace("http://", "http://user@"),
            "https://example.invalid/video.mp4", "file:///data/local/tmp/video.mp4", " " + hls
        }) {
            assertThrows(bad, IOException.class, () -> LoopbackMedia.validate(
                temporary.getRoot(), bad, false, false));
        }
    }
}
