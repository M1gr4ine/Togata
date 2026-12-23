using System.Runtime.InteropServices;
using static System.Runtime.InteropServices.Marshal;

namespace Togata.Playback;

// ABI from include/mpv/client.h v2.7. The native event payload is valid only
// until the next wait_event on the same client. Never hand pointers to the UI.
internal static class MpvNative
{
    private const string Dll = "libmpv-2.dll";

    static MpvNative()
    {
        if (!OperatingSystem.IsWindows() || RuntimeInformation.ProcessArchitecture != Architecture.X64)
            throw new PlatformNotSupportedException("Togata 播放引擎需要 Windows x64。");
        // Load only the DLL beside this application. Never probe the media folder or PATH.
        NativeLibrary.SetDllImportResolver(typeof(MpvNative).Assembly, (name, _, _) =>
            name == Dll ? Library.Value : 0);
    }

    private static readonly Lazy<nint> Library = new(() =>
        NativeLibrary.Load(Path.Combine(AppContext.BaseDirectory, Dll)));

    internal enum EventId
    {
        None = 0, Shutdown = 1, StartFile = 6, EndFile = 7, FileLoaded = 8,
        VideoReconfig = 17, AudioReconfig = 18, Seek = 20, PlaybackRestart = 21,
        PropertyChange = 22, QueueOverflow = 24
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct Event
    {
        internal EventId Id;
        internal int Error;
        internal ulong UserData;
        internal nint Data;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct EndFile
    {
        internal int Reason;
        internal int Error;
        internal long PlaylistEntryId;
        internal long InsertId;
        internal int InsertCount;
    }

    // mpv_node's largest union member occupies eight bytes on Windows x64.
    [StructLayout(LayoutKind.Sequential)]
    private struct Node
    {
        internal long Value;
        internal int Format;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct NodeList
    {
        internal int Count;
        internal nint Values;
        internal nint Keys;
    }

    [DllImport(Dll)] internal static extern uint mpv_client_api_version();
    [DllImport(Dll)] internal static extern nint mpv_create();
    [DllImport(Dll)] internal static extern int mpv_initialize(nint handle);
    [DllImport(Dll)] internal static extern void mpv_terminate_destroy(nint handle);
    [DllImport(Dll)] internal static extern void mpv_wakeup(nint handle);
    [DllImport(Dll)] internal static extern nint mpv_wait_event(nint handle, double seconds);
    [DllImport(Dll)] private static extern nint mpv_error_string(int error);
    [DllImport(Dll)] private static extern void mpv_free(nint data);
    [DllImport(Dll)] private static extern void mpv_free_node_contents(ref Node node);
    [DllImport(Dll)] private static extern int mpv_command_ret(nint handle, nint[] args, out Node result);
    [DllImport(Dll)]
    internal static extern int mpv_set_option_string(nint handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name, [MarshalAs(UnmanagedType.LPUTF8Str)] string value);
    [DllImport(Dll)]
    internal static extern int mpv_set_property_string(nint handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name, [MarshalAs(UnmanagedType.LPUTF8Str)] string value);
    [DllImport(Dll)]
    private static extern nint mpv_get_property_string(nint handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name);
    [DllImport(Dll)]
    private static extern int mpv_get_property(nint handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name, int format, out int value);
    [DllImport(Dll)]
    private static extern int mpv_get_property(nint handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name, int format, out double value);
    [DllImport(Dll)]
    private static extern int mpv_get_property(nint handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name, int format, out Node value);
    [DllImport(Dll)]
    internal static extern int mpv_observe_property(nint handle, ulong id,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name, int format);

    internal static string Message(int error) => PtrToStringUTF8(mpv_error_string(error)) ?? $"mpv {error}";

    internal static void Check(int result, string action)
    {
        if (result < 0) throw new InvalidOperationException($"{action} 失败（{Message(result)}）");
    }

    // MPV_FORMAT_FLAG and MPV_FORMAT_DOUBLE use caller-owned storage.
    internal static bool GetFlag(nint handle, string name) =>
        mpv_get_property(handle, name, 3, out int value) >= 0 && value != 0;

    internal static double GetNumber(nint handle, string name, double fallback = 0) =>
        mpv_get_property(handle, name, 5, out double value) >= 0 && double.IsFinite(value) ? value : fallback;

    // Only examine a snapshot when issuing an absolute seek to a local relay.
    // mpv can retain several disjoint ranges, including a previous seek target.
    internal static bool OutsideCache(nint handle, double seconds)
    {
        if (mpv_get_property(handle, "demuxer-cache-state", 6, out Node state) < 0) return false;
        try
        {
            var ranges = Field(state, "seekable-ranges");
            if (ranges.Format != 7) return false; // MPV_FORMAT_NODE_ARRAY
            var list = PtrToStructure<NodeList>((nint)ranges.Value);
            for (int i = 0; i < list.Count; i++)
            {
                var item = PtrToStructure<Node>(list.Values + i * SizeOf<Node>());
                var start = Field(item, "start");
                var end = Field(item, "end");
                if (start.Format != 5 || end.Format != 5) return false;
                if (BitConverter.Int64BitsToDouble(start.Value) <= seconds &&
                    seconds <= BitConverter.Int64BitsToDouble(end.Value)) return false;
            }
            return true;
        }
        finally { mpv_free_node_contents(ref state); }
    }

    // sub-lines contains decoded cues, possibly including the entire history
    // of a long film. Copy only the text that overlaps the playback window.
    internal static EmbeddedCaption[] ReadEmbeddedLines(nint handle,double position)
    {
        if(mpv_get_property(handle,"sub-lines",6,out Node data)<0)return [];
        try
        {
            if(data.Format!=7 || data.Value==0)return [];
            var list=PtrToStructure<NodeList>((nint)data.Value);
            if(list.Count is <=0 or >32768)return [];
            var result=new List<EmbeddedCaption>();
            int size=SizeOf<Node>();
            for(int i=0;i<list.Count && result.Count<64;i++)
            {
                var item=PtrToStructure<Node>(list.Values+i*size);
                var from=Field(item,"start");
                var to=Field(item,"end");
                if(from.Format!=5 || to.Format!=5)continue;
                double start=BitConverter.Int64BitsToDouble(from.Value),end=BitConverter.Int64BitsToDouble(to.Value);
                if(!double.IsFinite(start) || !double.IsFinite(end) || start<0 || end>86400 ||
                    end<=start || end<=position || start>position+20)continue;
                var text=Field(item,"text");
                if(text.Format!=1 || text.Value==0)continue;
                string? line=PtrToStringUTF8((nint)text.Value)?.Trim();
                if(line is {Length:>0 and <=640})
                    result.Add(new((int)Math.Round(start*1000),(int)Math.Round(end*1000),line));
            }
            return result.ToArray();
        }
        finally {mpv_free_node_contents(ref data);}
    }

    private static Node Field(Node node, string name)
    {
        if (node.Format != 8) return default; // MPV_FORMAT_NODE_MAP
        var map = PtrToStructure<NodeList>((nint)node.Value);
        for (int i = 0; i < map.Count; i++)
            if (PtrToStringUTF8(ReadIntPtr(map.Keys, i * IntPtr.Size)) == name)
                return PtrToStructure<Node>(map.Values + i * SizeOf<Node>());
        return default;
    }

    internal static string Get(nint handle, string name)
    {
        nint ptr = mpv_get_property_string(handle, name);
        if (ptr == 0) return "";
        try { return PtrToStringUTF8(ptr) ?? ""; }
        finally { mpv_free(ptr); }
    }

    // Passing an argv array instead of textual commands preserves paths and
    // prevents user-provided file names from being parsed as mpv commands.
    internal static long Command(nint handle, params string[] args)
    {
        var argv = new nint[args.Length + 1];
        try
        {
            for (int i = 0; i < args.Length; i++)
                argv[i] = StringToCoTaskMemUTF8(args[i]);
            Check(mpv_command_ret(handle, argv, out var result), args[0]);
            try
            {
                var entry = Field(result, "playlist_entry_id");
                return entry.Format == 4 ? entry.Value : 0;
            }
            finally { mpv_free_node_contents(ref result); }
        }
        finally { foreach (nint ptr in argv) FreeCoTaskMem(ptr); }
    }
}
