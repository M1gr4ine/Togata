package app.togata.next;

import java.io.File;
import java.io.IOException;
import java.nio.file.Files;
import org.junit.Rule;
import org.junit.Test;
import org.junit.rules.TemporaryFolder;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertThrows;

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
        for (String invalid : new String[]{"video.mp4", name + ".m3u8", name + ".mp4.exe"}) {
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
        for (String extension : new String[]{"mp4", "webm", "ts"}) {
            File file = new File(dir, TOKEN.substring(0, 32) + "." + extension);
            Files.write(file.toPath(), new byte[]{1});
            assertEquals(file.getPath(), LoopbackMedia.validate(root, file.getPath(), false, false));
        }
    }

    @Test public void otherPrivateFilesAreNotImportedMovies() throws Exception {
        File sample = temporary.newFile("sample.mp4");
        Files.write(sample.toPath(), new byte[]{1});
        assertThrows(IOException.class, () -> LoopbackMedia.validate(temporary.getRoot(),
            sample.getAbsolutePath(), false, false));
    }

    @Test public void onlyCanonicalTokenizedIpv4LoopbackAddressesAreAccepted() throws Exception {
        String hls = "http://127.0.0.1:45000/" + TOKEN + "/0.m3u8";
        String bt = "http://127.0.0.1:65535/" + TOKEN + "/video.mp4";
        assertEquals(hls, LoopbackMedia.validate(temporary.getRoot(), hls, true, false));
        assertEquals(bt, LoopbackMedia.validate(temporary.getRoot(), bt, false, true));
        assertThrows(IOException.class, () -> LoopbackMedia.validate(temporary.getRoot(), bt, true, true));

        for (String bad : new String[]{
            hls.replace("127.0.0.1", "127.0.0.2"), hls.replace("127.0.0.1", "localhost"),
            hls.replace(":45000", ":1023"), hls.replace(":45000", ":65536"),
            hls.replace(TOKEN, TOKEN.substring(1)), hls.replace("/0.m3u8", "/../0.m3u8"),
            "https://example.invalid/video.mp4", "file:///data/local/tmp/video.mp4"
        }) {
            assertThrows(bad, IOException.class, () -> LoopbackMedia.validate(
                temporary.getRoot(), bad, false, false));
        }
    }
}
