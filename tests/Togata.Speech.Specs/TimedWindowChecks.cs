using Togata.Speech;

internal static class TimedWindowChecks
{
    internal static void Run()
    {
        static void Check(bool ok,string message)
        {
            if(!ok)throw new Exception("TimedVoiceWindow: "+message);
        }
        static void Feed(TimedVoiceWindow w,short[] data,List<(float[] Audio,long Start,long End)> result,int step=137)
        {
            for(int i=0;i<data.Length;i+=step)
                w.Push(data.AsSpan(i,Math.Min(step,data.Length-i)),(a,s,e)=>result.Add((a,s,e)));
        }
        static void Done(TimedVoiceWindow w,List<(float[] Audio,long Start,long End)> result)=>
            w.Finish((a,s,e)=>result.Add((a,s,e)));

        var packets=new List<(float[] Audio,long Start,long End)>();
        var w=new TimedVoiceWindow();
        Feed(w,new short[16000],packets);
        Feed(w,Enumerable.Repeat((short)500,3200).ToArray(),packets);
        Feed(w,new short[15*320],packets);
        Check(packets.Count==1,"pause did not emit exactly one packet");
        Check(packets[0].Start==16000 && packets[0].End==19200,"silence contaminated speech timestamps");
        Check(packets[0].Audio.Length==8*320+3200+15*320,"missing audio context");
        Check(packets[0].Audio.Take(8*320).All(x=>x==0) && packets[0].Audio.Skip(8*320+3200).All(x=>x==0),"context did not contain silence");
        Feed(w,new short[16000],packets);
        Feed(w,Enumerable.Repeat((short)500,9*320+137).ToArray(),packets);
        Done(w,packets);
        Check(packets.Count==2,"finish lost partial final frame");
        Check(packets[1].Start==40000 && packets[1].End==40000+9*320+137,"finish timestamps");
        Check(packets.All(p=>p.Audio.Length is >=3200 and <=64000 && p.Audio.All(float.IsFinite)),"invalid decoder input");
        Done(w,packets);
        Check(packets.Count==2,"finish emitted twice");

        packets.Clear();
        w=new TimedVoiceWindow();
        Feed(w,Enumerable.Repeat((short)500,7*320).ToArray(),packets);
        Feed(w,new short[15*320],packets);
        Done(w,packets);
        Check(packets.Count==0,"140 ms pulse was emitted");

        packets.Clear();
        w=new TimedVoiceWindow();
        Feed(w,Enumerable.Repeat((short)500,7*16000+4000).ToArray(),packets);
        Done(w,packets);
        Check(packets.Count==2,"continuous speech did not split");
        Check(packets[0].Start==0 && packets[0].End==packets[1].Start && packets[1].End==7*16000+4000,"continuous speech timeline");
        Check(packets.Sum(p=>p.Audio.Count(x=>Math.Abs(x)>.01f))==7*16000+4000,"continuous speech was dropped or repeated");

        packets.Clear();
        w=new TimedVoiceWindow();
        Feed(w,Enumerable.Repeat((short)500,64000).ToArray(),packets);
        Feed(w,new short[15*320],packets);
        Done(w,packets);
        Check(packets[^1].End==64000 && packets.Sum(p=>p.End-p.Start)==64000,"forced split lost the final syllable");

        packets.Clear();
        w=new TimedVoiceWindow();
        var valley=Enumerable.Repeat((short)500,64000).ToArray();
        Array.Clear(valley,175*320,320);
        Feed(w,valley,packets);
        Done(w,packets);
        Check(packets.Count==2,"valley split count");
        Check(packets[0].End<=176*320 && packets[1].Start>=175*320,"split ignored quiet valley");
        Console.WriteLine("PASS timed silence, context, partial finish, noise rejection, exact continuous timeline and quiet boundary");
    }
}
