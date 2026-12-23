using Togata.Playback;

internal static class MatroskaChecks
{
    internal static void Run()
    {
        static void Check(bool ok,string message)
        {
            if(!ok)throw new InvalidDataException("Matroska: "+message);
        }
        static byte[] Join(params byte[][] arrays)=>arrays.SelectMany(a=>a).ToArray();
        static byte[] Element(string id,params byte[][] parts)
        {
            byte[] body=Join(parts);
            if(body.Length>=127)throw new InvalidDataException("test fixture too long");
            return Join(Convert.FromHexString(id),[(byte)(0x80|body.Length)],body);
        }
        static byte[] Track(byte number,byte type)=>Element("AE",Element("D7",[number]),Element("83",[type]));
        static byte[] Block(byte track,short time,bool key=true)
            =>Element("A3",[(byte)(0x80|track),(byte)(time>>8),(byte)time,key?(byte)0x80:(byte)0x00,0x01]);
        static byte[] Movie(byte[][] tracks,params byte[][] blocks)
            =>Join(Element("1A45DFA3"),[0x18,0x53,0x80,0x67,0xff],
                Element("1654AE6B",tracks),Element("1F43B675",
                    [Element("E7",[0x20]),..blocks]));
        byte[] tracks=[..Join(Track(1,1),Track(2,2))];
        byte[] valid=Movie([tracks],Block(2,-10),Block(1,25));
        Check(SpeechMatroska.TryAudioOffset(valid,out double offset) && Math.Abs(offset+.035)<1e-9,"audio minus video");
        var reverse=Movie([tracks],Block(1,0),Block(2,15));
        Check(SpeechMatroska.TryAudioOffset(reverse,out offset) && Math.Abs(offset-.015)<1e-9,"video first");
        Check(!SpeechMatroska.TryAudioOffset(Movie([tracks],Block(2,0),Block(1,0,false)),out _),"video must begin with a keyframe");
        Check(!SpeechMatroska.TryAudioOffset(Movie([tracks,Track(3,2)],Block(2,0),Block(1,0)),out _),"ambiguous audio tracks");
        Check(!SpeechMatroska.TryAudioOffset(Movie([Track(1,1)],Block(1,0)),out _),"missing audio");
        Check(!SpeechMatroska.TryAudioOffset(Movie([tracks],Block(2,0)),out _),"missing video block");
        Check(!SpeechMatroska.TryAudioOffset([],out _),"empty");
        for(int i=0;i<valid.Length;i++)
            Check(!SpeechMatroska.TryAudioOffset(valid.AsSpan(0,i),out _),"truncated fixture "+i);
        var corrupt=(byte[])valid.Clone();corrupt[0]=0;
        Check(!SpeechMatroska.TryAudioOffset(corrupt,out _),"invalid element ID");
        var unknownSize=(byte[])valid.Clone();unknownSize[5]=0xff;
        Check(!SpeechMatroska.TryAudioOffset(unknownSize.AsSpan(0,6),out _),"truncated segment");
        Console.WriteLine("PASS Matroska audio/video offset and malformed inputs");

        var ts=new byte[188*3];
        ts[0]=0x47;
        Convert.FromHexString("474100300140000001E0000080C00A31000138411100010001").CopyTo(ts,188);
        Convert.FromHexString("474101300140000001C0001380800521000130C1").CopyTo(ts,376);
        Check(SpeechTransportStream.TryAudioOffset(ts,out offset) && Math.Abs(offset+960/90000d)<1e-9,"TS PTS");
        Check(!SpeechTransportStream.TryAudioOffset(ts.AsSpan(0,ts.Length-1),out _),"TS partial packet");
        ts[193]=0;
        Check(!SpeechTransportStream.TryAudioOffset(ts,out _),"TS missing keyframe");
        ts[193]=0x40;
        ts[380]=0xff;
        Check(!SpeechTransportStream.TryAudioOffset(ts,out _),"TS invalid adaptation");
        Console.WriteLine("PASS cached TS audio/video timestamp offset and malformed packets");
    }
}
