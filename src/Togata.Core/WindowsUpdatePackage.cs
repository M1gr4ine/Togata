using System.IO.Compression;
using System.Reflection.Metadata;
using System.Reflection.PortableExecutable;
using System.Runtime.InteropServices;
using System.Text.Json;

namespace Togata.Core;

/// <summary>Validates and extracts a previously checksum-verified Windows release into a new directory.</summary>
public static class WindowsUpdatePackage
{
    private const int MaxFiles = 10000;
    private const long MaxFile = 512L * 1024 * 1024;
    private const long MaxTotal = 2L * 1024 * 1024 * 1024;
    private static readonly HashSet<string> ContentExtensions = new(StringComparer.OrdinalIgnoreCase)
        { ".jpg", ".jpeg", ".png", ".webp", ".json", ".vtt", ".srt", ".md", ".txt", ".ttf", ".otf", ".mp4" };
    private static readonly string[] Required =
    [
        "Togata.exe", "Togata.dll", "Togata.deps.json", "Togata.runtimeconfig.json",
        "Togata.Core.dll", "Togata.Playback.dll", "Togata.Streaming.dll", "libmpv-2.dll",
        "hostfxr.dll", "hostpolicy.dll", "coreclr.dll",
        "content/CREDITS.md", "content/CATALOG-CREDITS.md", "content/films.json", "content/sources.json",
        "content/fonts/OFL.txt", "licenses/Togata-MIT.txt",
        "translation/enzh/config.txt", "translation/enzh/lex.50.50.enzh.s2t.bin",
        "translation/enzh/model.enzh.intgemm.alphas.bin", "translation/enzh/srcvocab.enzh.spm",
        "translation/enzh/trgvocab.enzh.spm", "speech/ggml-small-q5_1.bin",
        "runtimes/win-x64/ggml-base-whisper.dll", "runtimes/win-x64/ggml-cpu-whisper.dll",
        "runtimes/win-x64/ggml-whisper.dll", "runtimes/win-x64/whisper.dll"
    ];
    // Permit the exact new speech assets while retaining compatibility with
    // older packages containing only the CPU backend and shared MT config.
    private static readonly HashSet<string> Extra = new(Required, StringComparer.OrdinalIgnoreCase)
    {
        "runtimes/vulkan/win-x64/ggml-base-whisper.dll", "runtimes/vulkan/win-x64/ggml-cpu-whisper.dll",
        "runtimes/vulkan/win-x64/ggml-vulkan-whisper.dll", "runtimes/vulkan/win-x64/ggml-whisper.dll",
        "runtimes/vulkan/win-x64/whisper.dll", "translation/enzh/speech.txt"
    };
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreateDirectoryW(string path, IntPtr securityAttributes);

    public static void Extract(string archive, string destination, Version expectedVersion, CancellationToken token)
    {
        ArgumentNullException.ThrowIfNull(expectedVersion);
        if (expectedVersion.Build < 0 || expectedVersion.Revision > 0) throw new ArgumentException("版本需要主、次和修订号。", nameof(expectedVersion));
        token.ThrowIfCancellationRequested();
        string root = Path.GetFullPath(destination);
        string? parent = Path.GetDirectoryName(root);
        if (parent == null || !Directory.Exists(parent)) throw new IOException("更新临时目录的父目录不存在。");
        if ((File.GetAttributes(parent) & FileAttributes.ReparsePoint) != 0)
            throw new IOException("更新临时目录的父目录不能是链接。");
        using var input = new FileStream(archive, FileMode.Open, FileAccess.Read, FileShare.Read);
        if (input.Length <= 0 || input.Length > MaxTotal) throw new InvalidDataException("更新包大小不正确。");
        using var zip = new ZipArchive(input, ZipArchiveMode.Read);
        if (zip.Entries.Count == 0 || zip.Entries.Count > MaxFiles) throw new InvalidDataException("更新包文件数不正确。");
        var files = new Dictionary<string, ZipArchiveEntry>(StringComparer.OrdinalIgnoreCase);
        long total = 0;
        foreach (var entry in zip.Entries)
        {
            token.ThrowIfCancellationRequested();
            string name = entry.FullName;
            if (!name.StartsWith("Togata/", StringComparison.Ordinal) || name.Length <= 7)
                throw new InvalidDataException("更新包根目录不正确。");
            string relative = name[7..];
            ValidatePath(relative);
            int mode = (entry.ExternalAttributes >> 16) & 0xF000;
            if (mode != 0x8000 || (entry.ExternalAttributes & 0x400) != 0)
                throw new InvalidDataException("更新包包含链接或非常规文件。");
            if (entry.Length <= 0 || entry.Length > MaxFile || (total += entry.Length) > MaxTotal)
                throw new InvalidDataException("更新包解压大小不正确。");
            if (!files.TryAdd(relative, entry)) throw new InvalidDataException("更新包存在重复路径。");
        }
        foreach (string name in files.Keys)
        {
            int index = name.IndexOf('/');
            while (index >= 0)
            {
                if (files.ContainsKey(name[..index])) throw new InvalidDataException("更新包路径冲突。");
                index = name.IndexOf('/', index + 1);
            }
        }
        foreach (string name in Required)
            if (!files.ContainsKey(name)) throw new InvalidDataException("更新包缺少必要文件 " + name);
        var runtime = RuntimeFiles(files["Togata.deps.json"], expectedVersion);
        foreach (string name in runtime)
            if (!files.ContainsKey(name)) throw new InvalidDataException("更新包缺少运行库 " + name);
        foreach (string name in files.Keys)
            if (!Allowed(name, runtime)) throw new InvalidDataException("更新包含意外文件 " + name);
        token.ThrowIfCancellationRequested();

        // Atomic creation prevents a pre-existing folder from ever being treated as our own.
        if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException("Windows 更新包仅支持 Windows。");
        if (!CreateDirectoryW(root, IntPtr.Zero)) throw new IOException("无法创建新的更新临时目录。", Marshal.GetExceptionForHR(Marshal.GetHRForLastWin32Error()));
        try
        {
            byte[] buffer = new byte[128 * 1024];
            foreach (var (name, entry) in files)
            {
                token.ThrowIfCancellationRequested();
                string output = Path.GetFullPath(Path.Combine(root, name.Replace('/', Path.DirectorySeparatorChar)));
                if (!output.StartsWith(root + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("更新包路径越界。");
                Directory.CreateDirectory(Path.GetDirectoryName(output)!);
                using var source = entry.Open();
                using var target = new FileStream(output, FileMode.CreateNew, FileAccess.Write, FileShare.None);
                long written = 0;
                int count;
                while ((count = source.Read(buffer, 0, buffer.Length)) != 0)
                {
                    token.ThrowIfCancellationRequested();
                    written += count;
                    if (written > entry.Length) throw new InvalidDataException("更新包文件长度异常。");
                    target.Write(buffer, 0, count);
                }
                if (written != entry.Length) throw new InvalidDataException("更新包文件不完整。");
            }
            token.ThrowIfCancellationRequested();
            using var assembly = File.OpenRead(Path.Combine(root, "Togata.dll"));
            using var pe = new PEReader(assembly);
            var metadata = pe.GetMetadataReader();
            var definition = metadata.GetAssemblyDefinition();
            if (metadata.GetString(definition.Name) != "Togata" ||
                definition.Version != new Version(expectedVersion.Major, expectedVersion.Minor, Math.Max(0, expectedVersion.Build), 0))
                throw new InvalidDataException("更新包程序集版本不匹配。");
        }
        catch
        {
            try { Directory.Delete(root, true); } catch { }
            throw;
        }
    }

    private static HashSet<string> RuntimeFiles(ZipArchiveEntry entry, Version version)
    {
        if (entry.Length > 10 * 1024 * 1024) throw new InvalidDataException("运行库清单过大。");
        using var stream = entry.Open();
        using var doc = JsonDocument.Parse(stream);
        var root = doc.RootElement;
        string? target = root.GetProperty("runtimeTarget").GetProperty("name").GetString();
        if (target == null || !target.EndsWith("/win-x64", StringComparison.Ordinal))
            throw new InvalidDataException("更新包平台不匹配。");
        var modules = root.GetProperty("targets").GetProperty(target);
        if (!modules.TryGetProperty("Togata/" + version.ToString(3), out _))
            throw new InvalidDataException("更新包版本不匹配。");
        var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var module in modules.EnumerateObject())
            foreach (string kind in new[] { "runtime", "native" })
                if (module.Value.TryGetProperty(kind, out var group))
                    foreach (var item in group.EnumerateObject())
                    {
                        string basename = item.Name[(item.Name.LastIndexOf('/') + 1)..];
                        ValidatePath(basename);
                        names.Add(basename);
                    }
        if (!names.Contains("Togata.dll") || !names.Contains("Togata.Playback.dll") ||
            !names.Contains("Togata.Streaming.dll"))
            throw new InvalidDataException("更新包运行库清单不完整。");
        return names;
    }

    private static bool Allowed(string name, HashSet<string> runtime)
    {
        if (Extra.Contains(name) || name == "使用说明.md") return true;
        if (!name.Contains('/')) return runtime.Contains(name) &&
            (name.EndsWith(".dll", StringComparison.OrdinalIgnoreCase) || name.Equals("createdump.exe", StringComparison.OrdinalIgnoreCase));
        if (name.StartsWith("content/", StringComparison.OrdinalIgnoreCase))
            return ContentExtensions.Contains(Path.GetExtension(name));
        if (name.StartsWith("licenses/", StringComparison.OrdinalIgnoreCase))
            return name.EndsWith(".txt", StringComparison.OrdinalIgnoreCase) || name.EndsWith(".json", StringComparison.OrdinalIgnoreCase);
        return (name.StartsWith("zh-Hans/", StringComparison.OrdinalIgnoreCase) || name.StartsWith("en/", StringComparison.OrdinalIgnoreCase))
            && name.EndsWith(".resources.dll", StringComparison.OrdinalIgnoreCase) && name.Count(c => c == '/') == 1;
    }

    private static void ValidatePath(string path)
    {
        if (path.Length > 240 || path.Contains('\\') || path.Any(c => c < 32 || c is ':' or '*' or '?' or '"' or '<' or '>' or '|'))
            throw new InvalidDataException("更新包路径不安全。");
        foreach (string part in path.Split('/'))
        {
            if (part.Length == 0 || part is "." or ".." || part.EndsWith(' ') || part.EndsWith('.'))
                throw new InvalidDataException("更新包路径不安全。");
            if (new[] { ".git", ".tools", ".vs", ".idea", "bin", "obj", "__pycache__", "artifacts", "outputs", "logs", "log", "cache", "profiles", "profile", "screenshots", "captures", ".ssh" }.Contains(part, StringComparer.OrdinalIgnoreCase) ||
                part.Equals(".env", StringComparison.OrdinalIgnoreCase) || part.StartsWith(".env.", StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("更新包包含不允许的路径。");
            string stem = part.Split('.')[0];
            if (stem.Equals("CON", StringComparison.OrdinalIgnoreCase) || stem.Equals("PRN", StringComparison.OrdinalIgnoreCase) ||
                stem.Equals("AUX", StringComparison.OrdinalIgnoreCase) || stem.Equals("NUL", StringComparison.OrdinalIgnoreCase) ||
                (stem.Length == 4 && (stem.StartsWith("COM", StringComparison.OrdinalIgnoreCase) || stem.StartsWith("LPT", StringComparison.OrdinalIgnoreCase)) &&
                    "123456789¹²³".Contains(stem[3])))
                throw new InvalidDataException("更新包包含保留设备名。");
        }
    }
}
