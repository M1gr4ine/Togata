using System.Globalization;
using static Togata.Playback.MpvNative;

namespace Togata.Playback;

internal static class MpvOptions
{
    internal static void Configure(nint handle, nint hwnd, bool headless, bool headlessGpu)
    {
        void Set(string key, string value) => Check(mpv_set_option_string(handle, key, value), key);

        Set("config", "no");
        Set("load-scripts", "no");
        Set("load-stats-overlay", "no");
        Set("load-auto-profiles", "no");
        Set("load-console", "no");
        Set("load-commands", "no");
        Set("load-select", "no");
        Set("load-context-menu", "no");
        Set("load-positioning", "no");
        Set("ytdl", "no");
        Set("osc", "no");
        Set("osd-level", "0");
        Set("terminal", "no");
        Set("input-default-bindings", "no");
        Set("input-vo-keyboard", "no");
        Set("input-media-keys", "no");
        Set("input-cursor", "no");
        Set("drag-and-drop", "no");
        Set("autoload-files", "no");
        Set("autocreate-playlist", "no");
        Set("load-unsafe-playlists", "no");
        Set("access-references", "no");
        Set("ordered-chapters", "no");
        Set("resume-playback", "no");
        Set("save-position-on-quit", "no");
        Set("idle", "yes");
        Set("keep-open", "no");
        Set("volume-max", "100");
        Set("volume", "100");
        Set("screenshot-format", "png");
        Set("user-agent", "Togata/1.5 (https://github.com/M1gr4ine/Togata)");
        Set("tls-verify", "yes");
        Set("network-timeout", "12");
        Set("hls-bitrate", "max");
        Set("hr-seek", "absolute");
        Set("demuxer-lavf-o", "protocol_whitelist=[http,https,tcp,tls,crypto]");
        Set("cache", "auto");
        Set("cache-on-disk", "no");
        Set("cache-pause-initial", "no");
        Set("cache-pause-wait", "0.6");
        Set("cache-secs", "20");
        Set("demuxer-max-bytes", "96MiB");
        Set("demuxer-max-back-bytes", "24MiB");
        Set("hwdec-software-fallback", "yes");
        // Large frame-thread queues delay the first video frame. Leave small
        // machines on auto and cap software decode at eight on larger hosts.
        if (Environment.ProcessorCount > 8) Set("vd-lavc-threads", "8");

        // The movie frame has its own aspect ratio (including non-square
        // samples). Keep it intact. Limit bright/dark fringes on EWA enlargement
        // without sharpening or applying antiringing to the reduction filter.
        Set("keepaspect", "yes");
        Set("panscan", "0");
        Set("scale", "ewa_lanczossharp");
        Set("cscale", "ewa_lanczos");
        Set("scale-antiring", "0.35");
        Set("cscale-antiring", "0.30");
        Set("dscale", "mitchell");
        Set("correct-downscaling", "yes");
        Set("sigmoid-upscaling", "yes");
        if (headless)
        {
            Set("vo", "null");
            Set("ao", "null");
            Set("hwdec", headlessGpu ? "d3d11va-copy" : "no");
            return;
        }

        Set("wid", hwnd.ToInt64().ToString(CultureInfo.InvariantCulture));
        Set("vo", "gpu-next");
        Set("gpu-api", "d3d11");
        Set("gpu-context", "d3d11");
        Set("d3d11-output-format", "auto");
        Set("d3d11-output-csp", "auto");
        Set("d3d11-warp", "auto");
        Set("hwdec", "d3d11va,d3d11va-copy");
        Set("target-colorspace-hint", "auto");
        Set("tone-mapping", "auto");
        Set("dither-depth", "auto");
        Set("interpolation", "no");
    }

    internal static bool ValidateSource(string source)
    {
        if (Path.IsPathFullyQualified(source))
        {
            ValidateLocalPath(source);
            return false;
        }

        if (source.Any(char.IsControl) || source.Contains('\\') ||
            !(source.StartsWith("https://", StringComparison.OrdinalIgnoreCase) ||
              source.StartsWith("http://", StringComparison.OrdinalIgnoreCase)) ||
            !Uri.TryCreate(source, UriKind.Absolute, out var uri) ||
            uri.Scheme is not ("http" or "https") || uri.UserInfo.Length > 0 || uri.Host.Length == 0)
            throw new ArgumentException("仅支持本机绝对路径或 HTTP(S) 媒体直链。");
        return uri.AbsolutePath.EndsWith(".m3u8", StringComparison.OrdinalIgnoreCase);
    }

    internal static void ValidateLocalPath(string path)
    {
        if (path.Length < 3 || !char.IsAsciiLetter(path[0]) || path[1] != ':' ||
            path[2] is not ('\\' or '/') || path.AsSpan(2).Contains(':') || path.Any(char.IsControl))
            throw new ArgumentException("需要本机磁盘文件的绝对路径。");
    }
}
