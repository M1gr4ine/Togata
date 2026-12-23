namespace Togata.Playback;

// mpv remuxes its selected streams to 188-byte TS packets. This preserves
// ADTS audio in HLS where writing the same packets to Matroska can fail.
internal static class SpeechTransportStream
{
    private const int Packet=188;
    internal static bool LooksLikeTs(ReadOnlySpan<byte> data)=>data.Length>=Packet*3 &&
        data.Length%Packet==0 && data[0]==0x47 && data[Packet]==0x47 && data[Packet*2]==0x47;

    internal static bool TryAudioOffset(ReadOnlySpan<byte> data,out double seconds)
    {
        seconds=0;
        if(!LooksLikeTs(data))return false;
        long? audio=null,video=null;
        for(int i=0;i+Packet<=data.Length && i<2*1024*1024;i+=Packet)
        {
            var packet=data.Slice(i,Packet);
            if(packet[0]!=0x47 || (packet[1]&0x80)!=0 || (packet[3]&0xc0)!=0)return false;
            if((packet[1]&0x40)==0 || (packet[3]&0x10)==0)continue;
            bool adaptation=(packet[3]&0x20)!=0;
            int pos=adaptation?5+packet[4]:4;
            if(pos>=Packet)return false;
            var pes=packet[pos..];
            if(pes.Length<4 || pes[0]!=0 || pes[1]!=0 || pes[2]!=1)continue;
            int id=pes[3];
            if(id is <0xc0 or >0xef)continue;
            bool picture=id>=0xe0;
            if(picture?video!=null:audio!=null)continue;
            // The first video timestamp must be for the aligned keyframe.
            if(picture && (!adaptation || packet[4]==0 || (packet[5]&0x40)==0))return false;
            if(pes.Length<14 || (pes[6]&0xc0)!=0x80 || (pes[7]&0x80)==0 || pes[8]<5)return false;
            var p=pes[9..14];
            if((p[0]&0xf1)!=((pes[7]>>6)<<4|1) || (p[2]&1)==0 || (p[4]&1)==0)return false;
            long pts=((long)(p[0]&14)<<29) | ((long)p[1]<<22) | ((long)(p[2]&254)<<14) |
                ((long)p[3]<<7) | (long)(p[4]>>1);
            if(picture)video=pts;else audio=pts;
            if(audio!=null && video!=null)
            {
                // PTS wraps after 2^33 ticks of the 90 kHz clock.
                const long half=1L<<32;
                long delta=audio.Value-video.Value;
                if(delta>half)delta-=2*half;
                if(delta< -half)delta+=2*half;
                seconds=delta/90000d;
                return Math.Abs(seconds)<=60;
            }
        }
        return false;
    }
}
