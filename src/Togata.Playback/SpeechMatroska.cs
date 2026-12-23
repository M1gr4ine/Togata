using System.Buffers.Binary;

namespace Togata.Playback;

// Reads only enough Matroska metadata and blocks to relate the first selected
// audio packet to the first video keyframe. The dump may be a streaming prefix.
internal static class SpeechMatroska
{
    private const int MaxBytes=2*1024*1024, MaxElements=32768;
    private const uint Ebml=0x1A45DFA3, Segment=0x18538067, Info=0x1549A966,
        Scale=0x2AD7B1, Tracks=0x1654AE6B, Entry=0xAE, Number=0xD7, Type=0x83,
        TrackScale=0x23314F, TrackOffset=0x537F, Cluster=0x1F43B675, ClusterTime=0xE7, SimpleBlock=0xA3, Group=0xA0,
        Block=0xA1, Reference=0xFB;

    internal static bool TryAudioOffset(ReadOnlySpan<byte> data,out double seconds)
    {
        seconds=0;
        if(data.Length>MaxBytes)data=data[..MaxBytes];
        int position=0, count=0;
        if(!Element(data,ref position,data.Length,ref count,out uint id,out _,out _,out bool complete) ||
            id!=Ebml || !complete)return false;
        while(position<data.Length)
        {
            if(!Element(data,ref position,data.Length,ref count,out id,out int start,out int end,out complete))return false;
            if(id==Segment)return ReadSegment(data,start,end,ref count,out seconds);
            if(!complete)return false;
        }
        return false;
    }

    private static bool ReadSegment(ReadOnlySpan<byte> data,int pos,int end,ref int count,out double seconds)
    {
        seconds=0;
        ulong scale=1_000_000,video=0,audio=0;
        bool tracks=false,hasVideo=false,hasAudio=false;
        long videoTime=0,audioTime=0;
        while(pos<end)
        {
            if(!Element(data,ref pos,end,ref count,out uint id,out int start,out int stop,out bool complete))return false;
            if(id==Info)
            {
                if(!complete || tracks && (hasVideo || hasAudio) || !ReadInfo(data,start,stop,ref count,ref scale))return false;
            }
            else if(id==Tracks)
            {
                if(!complete || tracks || !ReadTracks(data,start,stop,ref count,out video,out audio))return false;
                tracks=true;
            }
            else if(id==Cluster)
            {
                if(!tracks || !ReadCluster(data,start,stop,ref count,video,audio,
                    ref hasVideo,ref videoTime,ref hasAudio,ref audioTime))return false;
                if(hasVideo && hasAudio)
                {
                    seconds=((double)audioTime-videoTime)*scale/1_000_000_000d;
                    return double.IsFinite(seconds) && Math.Abs(seconds)<=60;
                }
            }
            else if(!complete)return false;
        }
        return false;
    }

    private static bool ReadInfo(ReadOnlySpan<byte> data,int pos,int end,ref int count,ref ulong scale)
    {
        while(pos<end)
        {
            if(!Element(data,ref pos,end,ref count,out uint id,out int start,out int stop,out bool complete) || !complete)return false;
            if(id==Scale && (!Unsigned(data[start..stop],out scale) || scale is 0 or >1_000_000_000))return false;
        }
        return true;
    }

    private static bool ReadTracks(ReadOnlySpan<byte> data,int pos,int end,ref int count,out ulong video,out ulong audio)
    {
        video=audio=0;
        while(pos<end)
        {
            if(!Element(data,ref pos,end,ref count,out uint id,out int start,out int stop,out bool complete) || !complete)return false;
            if(id!=Entry)continue;
            ulong number=0,type=0;
            int p=start;
            while(p<stop)
            {
                if(!Element(data,ref p,stop,ref count,out uint field,out int a,out int b,out complete) || !complete)return false;
                if(field==TrackOffset)return false;
                if(field==TrackScale && !UnitScale(data[a..b]))return false;
                if(field==Number && !Unsigned(data[a..b],out number))return false;
                if(field==Type && !Unsigned(data[a..b],out type))return false;
            }
            if(number==0 || type==0)return false;
            if(type==1) { if(video!=0)return false; video=number; }
            if(type==2) { if(audio!=0)return false; audio=number; }
        }
        return video!=0 && audio!=0 && video!=audio;
    }

    private static bool ReadCluster(ReadOnlySpan<byte> data,int pos,int end,ref int count,ulong video,ulong audio,
        ref bool hasVideo,ref long videoTime,ref bool hasAudio,ref long audioTime)
    {
        bool haveClock=false;
        long clock=0;
        while(pos<end)
        {
            if(!Element(data,ref pos,end,ref count,out uint id,out int start,out int stop,out bool complete))return false;
            if(id==ClusterTime)
            {
                if(!complete || !Unsigned(data[start..stop],out ulong time) || time>long.MaxValue)return false;
                clock=(long)time;
                haveClock=true;
            }
            else if(id==SimpleBlock || id==Group)
            {
                if(!haveClock || !complete)return false;
                ulong track; short relative; bool key;
                if(id==SimpleBlock)
                {
                    if(!ReadBlock(data[start..stop],out track,out relative,out byte flags))return false;
                    key=(flags&0x80)!=0;
                }
                else
                {
                    int p=start; bool found=false,reference=false;
                    track=0; relative=0;
                    while(p<stop)
                    {
                        if(!Element(data,ref p,stop,ref count,out uint child,out int a,out int b,out bool childComplete) || !childComplete)return false;
                        if(child==Reference)reference=true;
                        if(child==Block)
                        {
                            if(found || !ReadBlock(data[a..b],out track,out relative,out _))return false;
                            found=true;
                        }
                    }
                    if(!found)return false;
                    key=!reference;
                }
                if(relative>0 && clock>long.MaxValue-relative)return false;
                long time=clock+relative;
                if(track==video && !hasVideo)
                {
                    if(!key)return false;
                    hasVideo=true;videoTime=time;
                }
                if(track==audio && !hasAudio){hasAudio=true;audioTime=time;}
                if(hasVideo && hasAudio)return true;
            }
            else if(!complete)return false;
        }
        return true;
    }

    private static bool ReadBlock(ReadOnlySpan<byte> data,out ulong track,out short time,out byte flags)
    {
        track=0;time=0;flags=0;
        int p=0;
        if(!Vint(data,ref p,8,false,out track,out bool unknown) || unknown || track==0 || data.Length-p<4)return false;
        time=BinaryPrimitives.ReadInt16BigEndian(data.Slice(p,2));
        flags=data[p+2];
        return true;
    }

    private static bool UnitScale(ReadOnlySpan<byte> data) => data.Length switch
    {
        4 => BitConverter.Int32BitsToSingle(BinaryPrimitives.ReadInt32BigEndian(data))==1f,
        8 => BitConverter.Int64BitsToDouble(BinaryPrimitives.ReadInt64BigEndian(data))==1d,
        _ => false
    };

    private static bool Unsigned(ReadOnlySpan<byte> data,out ulong value)
    {
        value=0;
        if(data.Length is <1 or >8)return false;
        foreach(byte b in data)value=(value<<8)|b;
        return true;
    }

    // Declared Segment and Cluster lengths may extend beyond a captured prefix.
    private static bool Element(ReadOnlySpan<byte> data,ref int p,int limit,ref int count,
        out uint id,out int start,out int end,out bool complete)
    {
        id=0;start=end=0;complete=false;
        if(++count>MaxElements || p>=limit)return false;
        var bounded=data[..limit];
        if(!Vint(bounded,ref p,4,true,out ulong raw,out _) || raw>uint.MaxValue ||
            !Vint(bounded,ref p,8,false,out ulong length,out bool unknown))return false;
        id=(uint)raw;start=p;
        if(unknown || length>(ulong)(limit-p))
        {
            if(id is not (Segment or Cluster))return false;
            end=limit;
        }
        else {end=p+(int)length;complete=true;}
        p=end;
        return true;
    }

    private static bool Vint(ReadOnlySpan<byte> data,ref int p,int maximum,bool keepMarker,
        out ulong value,out bool unknown)
    {
        value=0;unknown=false;
        if(p>=data.Length || data[p]==0)return false;
        int bytes=1; byte marker=0x80;
        while((data[p]&marker)==0){marker>>=1;bytes++;}
        if(bytes>maximum || bytes>data.Length-p)return false;
        value=keepMarker?data[p]:(ulong)(data[p]&(marker-1));
        p++;
        for(int i=1;i<bytes;i++)value=(value<<8)|data[p++];
        if(!keepMarker)unknown=value==((1UL<<(7*bytes))-1);
        return true;
    }
}
