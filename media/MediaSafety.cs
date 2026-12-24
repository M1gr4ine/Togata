using System.Buffers.Binary;
using System.Runtime.InteropServices;

namespace Togata.Media;

internal sealed class ScanRejected(string message) : IOException(message);

internal sealed class MediaSafety : IDisposable
{
    private readonly object sync = new();
    private nint context;
    private nint session;

    public MediaSafety()
    {
        if (!OperatingSystem.IsWindows()) throw new ScanRejected("此平台不支持系统防护扫描。");
        try
        {
            if (AmsiInitialize("Togata media stream", out context) != 0 || context == 0 ||
                AmsiOpenSession(context, out session) != 0 || session == 0)
                throw new ScanRejected("系统防护扫描无法初始化。");
            Inspect("Togata local buffer scan check"u8, "readiness.txt");
        }
        catch
        {
            Dispose();
            throw;
        }
    }

    public unsafe void Inspect(ReadOnlySpan<byte> bytes, string filename)
    {
        if (bytes.IsEmpty) return;
        lock (sync)
        {
            if (session == 0) throw new ScanRejected("系统防护会话已关闭。");
            fixed (byte* buffer = bytes)
            {
                if (AmsiScanBuffer(context, buffer, (uint)bytes.Length, Path.GetFileName(filename), session, out int risk) != 0 ||
                    risk is not (0 or 1)) throw new ScanRejected("系统防护未放行 BT 内容。");
            }
        }
    }

    public void Dispose()
    {
        lock (sync)
        {
            if (session != 0) AmsiCloseSession(context, session);
            if (context != 0) AmsiUninitialize(context);
            context = session = 0;
        }
    }

    public static void CheckContainer(string filename, ReadOnlySpan<byte> buffer)
    {
        if (buffer.Length < 12 || buffer.StartsWith("MZ"u8) || buffer.StartsWith("\u007fELF"u8) || buffer.StartsWith("#!"u8))
            throw new ScanRejected("视频片头不完整或以可执行内容开头。");

        bool valid = Path.GetExtension(filename).ToLowerInvariant() switch
        {
            ".mp4" or ".m4v" => HasIsoHeader(buffer, false),
            ".mov" => HasIsoHeader(buffer, true),
            ".mkv" or ".webm" => HasEbmlHeader(buffer),
            ".avi" => buffer.StartsWith("RIFF"u8) && buffer.Slice(8, 4).SequenceEqual("AVI "u8),
            ".flv" => buffer.StartsWith("FLV\x01"u8) && (buffer[4] & ~5) == 0 && BinaryPrimitives.ReadUInt32BigEndian(buffer[5..9]) is >= 9 and <= 1024,
            ".ts" => HasTransportSync(buffer, 0, 188),
            ".m2ts" => HasTransportSync(buffer, 4, 192),
            _ => false
        };
        if (!valid) throw new ScanRejected("视频片头与封装格式不一致。");
    }

    private static bool HasTransportSync(ReadOnlySpan<byte> data, int start, int stride) =>
        data.Length > start + 2 * stride && data[start] == 0x47 && data[start + stride] == 0x47 && data[start + 2 * stride] == 0x47;

    private static bool HasIsoHeader(ReadOnlySpan<byte> data, bool mov)
    {
        for (int position = 0; position <= 4096 && position + 8 <= data.Length;)
        {
            uint size = BinaryPrimitives.ReadUInt32BigEndian(data[position..]);
            var kind = data.Slice(position + 4, 4);
            if (kind.SequenceEqual("ftyp"u8)) return size >= 16 && size <= data.Length - position;
            if (mov && kind.SequenceEqual("moov"u8)) return size >= 8;
            if (size < 8 || size > data.Length - position ||
                !(kind.SequenceEqual("free"u8) || kind.SequenceEqual("skip"u8) || kind.SequenceEqual("wide"u8))) return false;
            position += (int)size;
        }
        return false;
    }

    private static bool HasEbmlHeader(ReadOnlySpan<byte> data)
    {
        if (BinaryPrimitives.ReadUInt32BigEndian(data) != 0x1A45DFA3) return false;
        data = data[4..];
        if (!TakeEbmlNumber(ref data, true, out ulong size) || size > 4096 || size > (ulong)data.Length) return false;
        data = data[..(int)size];
        while (!data.IsEmpty)
        {
            if (!TakeEbmlNumber(ref data, false, out ulong id) || !TakeEbmlNumber(ref data, true, out ulong count) ||
                count > (ulong)data.Length) return false;
            var value = data[..(int)count];
            if (id == 0x4282) return value.SequenceEqual("matroska"u8) || value.SequenceEqual("webm"u8);
            data = data[(int)count..];
        }
        return false;
    }

    private static bool TakeEbmlNumber(ref ReadOnlySpan<byte> data, bool length, out ulong number)
    {
        number = 0;
        if (data.IsEmpty || data[0] == 0) return false;
        int bytes = System.Numerics.BitOperations.LeadingZeroCount((uint)data[0]) - 23;
        if (bytes > data.Length || !length && bytes > 4) return false;
        number = length ? (ulong)(data[0] & (0xff >> bytes)) : data[0];
        for (int i = 1; i < bytes; i++) number = number * 256 + data[i];
        data = data[bytes..];
        return true;
    }

    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("amsi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int AmsiInitialize(string app, out nint context);
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("amsi.dll", ExactSpelling = true)]
    private static extern int AmsiOpenSession(nint context, out nint session);
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("amsi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern unsafe int AmsiScanBuffer(nint context, byte* buffer, uint length, string name, nint session, out int risk);
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("amsi.dll", ExactSpelling = true)]
    private static extern void AmsiCloseSession(nint context, nint session);
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("amsi.dll", ExactSpelling = true)]
    private static extern void AmsiUninitialize(nint context);
}
