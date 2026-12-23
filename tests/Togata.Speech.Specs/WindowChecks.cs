using Togata.Speech;

internal static class WindowChecks
{
    internal static void Run()
    {
        static void Assert(bool ok,string description)
        {
            if(!ok)throw new Exception("VoiceWindow: "+description);
        }
        var w=new VoiceWindow();
        var blocks=new List<float[]>();
        void Add(float[] p)=>blocks.Add(p);
        void Feed(short[] pcm,int step=320)
        {
            for(int i=0;i<pcm.Length;i+=step)
                w.Push(pcm.AsSpan(i,Math.Min(step,pcm.Length-i)),Add);
        }
        Feed(Enumerable.Repeat((short)20,16000).ToArray(),137);
        Assert(blocks.Count==0,"low-level background produced a caption");
        Feed(Enumerable.Repeat((short)500,3200).ToArray(),137);
        Feed(new short[11*320],137);
        Assert(blocks.Count==0,"emitted before the pause");
        Feed(new short[320],137);
        Assert(blocks.Count==1,"short answer was lost");
        Assert(blocks[0].Length>=3200,"short answer below decoder minimum");
        Assert(blocks[0].All(float.IsFinite) && blocks[0].All(x=>Math.Abs(x)<=1),"invalid samples");
        blocks.Clear();
        w.Clear();
        Feed(Enumerable.Repeat((short)500,5*320).ToArray());
        Feed(new short[12*320]);
        Assert(blocks.Count==0,"short spike generated a caption");
        Feed(Enumerable.Repeat((short)500,3200).ToArray());
        w.Clear();
        Feed(new short[16000]);
        Assert(blocks.Count==0,"seek reset retained old audio");
        Feed(Enumerable.Repeat((short)500,6*16000).ToArray(),137);
        Feed(new short[12*320],137);
        Assert(blocks.Count>=2,"continuous dialogue was not split");
        Assert(blocks.All(p=>p.Length is >=3200 and <=64000),"bad packet size");
        int audible=blocks.Sum(p=>p.Count(x=>Math.Abs(x)>.01f));
        Assert(audible==6*16000,"continuous speech was dropped or repeated");
        var previews=new List<float[]>();
        var finals=new List<float[]>();
        var previewWindow=new VoiceWindow();
        var continuous=Enumerable.Repeat((short)500,16000*3).ToArray();
        for(int i=0;i<continuous.Length;i+=137)
        {
            int n=Math.Min(137,continuous.Length-i);
            previewWindow.Push(continuous.AsSpan(i,n),p=>finals.Add(p),p=>previews.Add(p));
        }
        Assert(previews.Count==1 && finals.Count==0,"continuous speech preview count");
        Assert(previews[0].Length==90*320,"preview timing");
        previewWindow.Clear();
        previewWindow.Push(new short[16000],p=>finals.Add(p),p=>previews.Add(p));
        Assert(previews.Count==1 && finals.Count==0,"reset retained a preview or final");
        Console.WriteLine("PASS short answers, low background, pause latency, fragmented input, seek reset, continuous speech and preview");
    }
}
