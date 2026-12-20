namespace Togata.Streaming;

internal static class Transport
{
    // Read only when a subtitle needs a transport-time anchor. PES video PTS
    // is a 33-bit counter with three marker bits in the optional header.
    internal static long? FirstVideoPts(ReadOnlySpan<byte> bytes)
    {
        for (int i = 0; i + 188 <= bytes.Length; i += 188)
        {
            var ts = bytes.Slice(i, 188);
            if ((ts[1] & 64) == 0 || (ts[3] & 16) == 0) continue;
            int at = (ts[3] & 32) == 0 ? 4 : 5 + ts[4];
            if (at > 174) continue;
            var pes = ts[at..];
            if (pes[0] != 0 || pes[1] != 0 || pes[2] != 1 || pes[3] is < 224 or > 239) continue;
            if ((pes[6] & 192) != 128 || (pes[7] & 128) == 0 || pes[8] < 5) return null;
            var p = pes[9..];
            if (p[0] >> 4 != pes[7] >> 6 || (p[0] & p[2] & p[4] & 1) == 0) return null;
            return ((long)(p[0] & 14) << 29) | ((long)p[1] << 22) | ((long)(p[2] & 254) << 14)
                | ((long)p[3] << 7) | (long)(p[4] >> 1);
        }
        return null;
    }

    internal static void Verify(ReadOnlySpan<byte> bytes, bool whole = true, bool requireVideo = false)
    {
        if (bytes.Length < 188 * 3 || whole && bytes.Length % 188 != 0) throw new InvalidDataException("TS 分片不完整。");
        bool video = false;
        for (int start = 0; start + 188 <= bytes.Length; start += 188)
        {
            if (bytes[start] != 0x47 || (bytes[start + 1] & 0x80) != 0
                || (bytes[start + 3] & 0xC0) != 0 || (bytes[start + 3] & 0x30) == 0)
                throw new InvalidDataException("分片不是明文 MPEG-TS。");
            if (!requireVideo || video) continue;
            var packet = bytes.Slice(start, 188);
            int at = (packet[3] & 32) == 0 ? 4 : 5 + packet[4];
            if ((packet[1] & 64) != 0 && (packet[3] & 16) != 0 && at <= 184
                && packet[at] == 0 && packet[at+1] == 0 && packet[at+2] == 1
                && packet[at+3] is >= 224 and <= 239) video = true;
        }
        if (requireVideo && !video) throw new InvalidDataException("TS 首分片未识别到视频包。");
    }

    // Collect elementary video payloads from PES packets. Skip transport headers,
    // adaptation fields and other PIDs so SPS may straddle packet boundaries.
    internal static (int, int)? Dimensions(ReadOnlySpan<byte> bytes) => Dimensions(bytes,out _);
    internal static (int, int)? Dimensions(ReadOnlySpan<byte> bytes,out string codec)
    {
        codec="";
        Span<byte> stream = new byte[bytes.Length];
        int video = -1, count = 0;
        for (int p = 0; p + 188 <= bytes.Length; p += 188)
        {
            var ts = bytes.Slice(p, 188);
            int pid = ((ts[1] & 31) << 8) | ts[2];
            int offset = (ts[3] & 32) == 0 ? 4 : 5 + ts[4];
            if ((ts[3] & 16) == 0 || offset >= 188) continue;
            var data = ts[offset..];
            if ((ts[1] & 64) != 0)
            {
                if (data.Length < 9 || data[0] != 0 || data[1] != 0 || data[2] != 1 ||
                    data[3] is < 224 or > 239 || data.Length < 9 + data[8]) continue;
                video = pid;
                data = data[(9 + data[8])..];
            }
            if (pid != video) continue;
            data.CopyTo(stream[count..]);
            count += data.Length;
        }
        Span<byte> rbsp = stackalloc byte[512];
        for (int p = 3; p + 6 < count; p++)
        {
            if (stream[p-3] != 0 || stream[p-2] != 0 || stream[p-1] != 1) continue;
            bool hevc = stream[p] == 0x42 && (stream[p+1] & 7) != 0; // HEVC SPS_NUT
            if (!hevc && (stream[p] & 0x9F) != 7) continue;
            int n = 0;
            for (int i = p + (hevc ? 2 : 1); i < count && n < rbsp.Length; i++)
            {
                if (stream[i-2] == 0 && stream[i-1] == 0)
                {
                    if (stream[i] == 3) continue;
                    if (stream[i] == 1) break;
                }
                rbsp[n++] = stream[i];
            }
            try
            {
                var size=hevc ? ParseHevcSps(rbsp[..n]) : ParseSps(rbsp[..n]);
                codec=hevc?"H.265":"H.264";
                return size;
            }
            catch (InvalidDataException) { return null; }
        }
        return null;
    }

    private static (int, int) ParseHevcSps(ReadOnlySpan<byte> data)
    {
        var bits = new BitReader(data);
        bits.Skip(4);
        int layers = bits.Read(3);
        if (layers > 6) throw new InvalidDataException();
        bits.Skip(1 + 96); // temporal nesting, general profile_tier_level
        Span<int> flags = stackalloc int[6];
        for (int i = 0; i < layers; i++) flags[i] = bits.Read(2);
        if (layers != 0) bits.Skip((8 - layers) * 2);
        for (int i = 0; i < layers; i++)
        {
            if ((flags[i] & 2) != 0) bits.Skip(88);
            if ((flags[i] & 1) != 0) bits.Skip(8);
        }
        if (bits.Ue() > 15) throw new InvalidDataException();
        int chroma = bits.Ue();
        if (chroma > 3) throw new InvalidDataException();
        if (chroma == 3) bits.Skip(1);
        int width = bits.Ue(), height = bits.Ue();
        if (bits.Read(1) != 0) // conformance window
        {
            width -= (bits.Ue() + bits.Ue()) * (chroma is 1 or 2 ? 2 : 1);
            height -= (bits.Ue() + bits.Ue()) * (chroma == 1 ? 2 : 1);
        }
        if (width is < 16 or > 16384 || height is < 16 or > 16384) throw new InvalidDataException();
        return (width, height);
    }

    private static (int, int) ParseSps(ReadOnlySpan<byte> data)
    {
        var bits = new BitReader(data);
        int profile = bits.Read(8);
        bits.Read(16);
        bits.Ue();
        int chroma = 1;
        if (profile is 100 or 110 or 122 or 244 or 44 or 83 or 86 or 118 or 128 or 138 or 139 or 134 or 135)
        {
            chroma = bits.Ue();
            if (chroma > 3) throw new InvalidDataException();
            if (chroma == 3 && bits.Read(1) == 1) chroma = 0;
            bits.Ue(); bits.Ue(); bits.Read(1);
            if (bits.Read(1) != 0) throw new InvalidDataException(); // custom scaling matrices
        }
        bits.Ue();
        int poc = bits.Ue();
        if (poc == 0) bits.Ue();
        else if (poc == 1)
        {
            bits.Read(1);
            bits.Ue(); bits.Ue();
            int offsets = bits.Ue();
            for (int i = 0; i < offsets; i++) bits.Ue();
        }
        bits.Ue(); bits.Read(1);
        int width = (bits.Ue() + 1) * 16;
        int height = (bits.Ue() + 1) * 16;
        int field = 1 - bits.Read(1);
        if (field != 0) bits.Read(1);
        bits.Read(1);
        if (bits.Read(1) != 0)
        {
            width -= (bits.Ue() + bits.Ue()) * (chroma is 1 or 2 ? 2 : 1);
            height -= (bits.Ue() + bits.Ue()) * (chroma == 1 ? 2 : 1);
        }
        height *= 1 + field;
        if (width is < 16 or > 16384 || height is < 16 or > 16384) throw new InvalidDataException();
        return (width, height);
    }

    private ref struct BitReader(ReadOnlySpan<byte> source)
    {
        private readonly ReadOnlySpan<byte> data = source;
        private int _pos;
        internal void Skip(int count)
        {
            if (_pos + count > data.Length * 8) throw new InvalidDataException();
            _pos += count;
        }
        internal int Read(int count)
        {
            if (_pos + count > data.Length * 8) throw new InvalidDataException();
            int result = 0;
            for (int i = 0; i < count; i++, _pos++)
                result = (result << 1) | ((data[_pos / 8] >> (7 - _pos % 8)) & 1);
            return result;
        }
        internal int Ue()
        {
            int zeros = 0;
            while (Read(1) == 0)
                if (++zeros > 15) throw new InvalidDataException();
            return (1 << zeros) - 1 + Read(zeros);
        }
    }
}
