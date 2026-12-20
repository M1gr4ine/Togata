using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace Togata.Torrent;

public sealed class BtSafetyException(string message) : IOException(message);

// One AMSI session belongs to one stream. Scans and disposal are serialized.
internal sealed class BtSafety : IDisposable
{
    private readonly object gate=new();
    private nint context,session;
    private bool disposed;

    public BtSafety()
    {
        if(!OperatingSystem.IsWindows())throw new BtSafetyException("系统防护扫描不可用。");
        try
        {
            int result=AmsiInitialize("Togata BT media",out context);
            if(result!=0 || context==0)throw new BtSafetyException("系统防护初始化失败。");
            result=AmsiOpenSession(context,out session);
            if(result!=0 || session==0)throw new BtSafetyException("系统防护会话不可用。");
            byte[] selfCheck=Encoding.UTF8.GetBytes("Togata local media scanner readiness check");
            Scan(selfCheck,selfCheck.Length,"readiness.txt");
        }
        catch(BtSafetyException){Close();throw;}
        catch(Exception e) when(e is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException or SEHException)
        {Close();throw new BtSafetyException("系统防护组件不可用。");}
    }

    public void Scan(byte[] data,int length,string name)
    {
        if(data==null || length<=0 || length>data.Length || string.IsNullOrWhiteSpace(name))
            throw new BtSafetyException("防护扫描输入无效。");
        string safeName;
        try{safeName=Path.GetFileName(name);}
        catch(ArgumentException){throw new BtSafetyException("防护扫描文件名无效。");}
        if(string.IsNullOrWhiteSpace(safeName) || safeName.IndexOf('\0')>=0)
            throw new BtSafetyException("防护扫描文件名无效。");
        if(safeName.Length>180)safeName=safeName[^180..];
        lock(gate)
        {
            if(disposed || context==0 || session==0)throw new BtSafetyException("防护扫描会话已关闭。");
            try
            {
                int hr=AmsiScanBuffer(context,data,(uint)length,safeName,session,out int result);
                // Providers may return risk scores between the documented clean
                // values and the malware threshold. Fail closed on those scores.
                if(hr!=0 || result is not (0 or 1))throw new BtSafetyException("系统防护拒绝或未能完成扫描。");
            }
            catch(BtSafetyException){throw;}
            catch(Exception e) when(e is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException or SEHException)
            {throw new BtSafetyException("系统防护扫描不可用。");}
        }
    }

    public static void CheckHeader(string name,ReadOnlySpan<byte> data)
    {
        if(string.IsNullOrWhiteSpace(name) || data.Length<12)
            throw new BtSafetyException("视频文件头不完整。");
        // Do not let a forged container marker after an executable preamble
        // turn an executable into an accepted media file.
        if(data.StartsWith("MZ"u8) || data.StartsWith(new byte[]{0x7f,0x45,0x4c,0x46}) ||
           data.StartsWith("#!"u8))
            throw new BtSafetyException("文件以可执行内容开头。");
        string extension;
        try{extension=Path.GetExtension(name).ToLowerInvariant();}
        catch(ArgumentException){throw new BtSafetyException("视频文件名无效。");}
        bool valid=extension switch
        {
            ".mp4" or ".m4v"=>IsoMedia(data,false),
            ".mov"=>IsoMedia(data,true),
            ".mkv" or ".webm"=>Ebml(data),
            ".avi"=>data.StartsWith("RIFF"u8) && data.Slice(8,4).SequenceEqual("AVI "u8),
            ".flv"=>data.StartsWith("FLV"u8) && data[3]==1 && (data[4]&~5)==0 && data[5]==0 && data[6]==0 && data[7]==0 && data[8]>=9,
            ".ts"=>Transport(data,0,188),
            ".m2ts"=>Transport(data,4,192),
            _=>false
        };
        if(!valid)throw new BtSafetyException("视频文件头与所选格式不符。");
    }

    private static bool Transport(ReadOnlySpan<byte> data,int start,int stride)=>
        data.Length>start+stride*2 && data[start]==0x47 && data[start+stride]==0x47 && data[start+stride*2]==0x47;

    private static bool IsoMedia(ReadOnlySpan<byte> data,bool quickTime)
    {
        int offset=0;
        while(offset<=Math.Min(data.Length-8,4096))
        {
            uint size=System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(data.Slice(offset,4));
            var type=data.Slice(offset+4,4);
            if(type.SequenceEqual("ftyp"u8))return size is >=16 and <=65536 && size<=data.Length-offset;
            if(quickTime && type.SequenceEqual("moov"u8))return size>=8;
            if(!type.SequenceEqual("free"u8) && !type.SequenceEqual("skip"u8) && !type.SequenceEqual("wide"u8))return false;
            if(size<8 || size>4096 || offset+size>data.Length)return false;
            offset+=(int)size;
        }
        return false;
    }

    private static bool Ebml(ReadOnlySpan<byte> data)
    {
        if(!data.StartsWith(new byte[]{0x1a,0x45,0xdf,0xa3}) || !ReadVint(data,4,true,out ulong size,out int sizeBytes))
            return false;
        int start=4+sizeBytes;
        if(size>4096 || size>(ulong)(data.Length-start))return false;
        int end=start+(int)size;
        while(start<end)
        {
            if(!ReadVint(data[..end],start,false,out ulong id,out int idBytes))return false;
            start+=idBytes;
            if(!ReadVint(data[..end],start,true,out ulong length,out int lengthBytes))return false;
            start+=lengthBytes;
            if(length>(ulong)(end-start))return false;
            if(id==0x4282)
            {
                var kind=data.Slice(start,(int)length);
                return kind.SequenceEqual("matroska"u8) || kind.SequenceEqual("webm"u8);
            }
            start+=(int)length;
        }
        return false;
    }

    private static bool ReadVint(ReadOnlySpan<byte> data,int offset,bool stripMarker,out ulong value,out int bytes)
    {
        value=0;bytes=0;
        if((uint)offset>=(uint)data.Length || data[offset]==0)return false;
        byte marker=0x80;
        while((data[offset]&marker)==0 && bytes<8){marker>>=1;bytes++;}
        bytes++;
        if(bytes>8 || offset+bytes>data.Length)return false;
        value=stripMarker?(ulong)(data[offset]&(marker-1)):data[offset];
        for(int i=1;i<bytes;i++)value=(value<<8)|data[offset+i];
        return true;
    }

    private void Close()
    {
        if(session!=0 && context!=0){AmsiCloseSession(context,session);session=0;}
        if(context!=0){AmsiUninitialize(context);context=0;}
    }
    public void Dispose(){lock(gate){if(disposed)return;disposed=true;Close();}}

    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("amsi.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
    private static extern int AmsiInitialize(string appName,out nint context);
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("amsi.dll",ExactSpelling=true)]
    private static extern int AmsiOpenSession(nint context,out nint session);
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("amsi.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
    private static extern int AmsiScanBuffer(nint context,[In] byte[] buffer,uint length,string contentName,nint session,out int result);
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("amsi.dll",ExactSpelling=true)]
    private static extern void AmsiCloseSession(nint context,nint session);
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("amsi.dll",ExactSpelling=true)]
    private static extern void AmsiUninitialize(nint context);
}
