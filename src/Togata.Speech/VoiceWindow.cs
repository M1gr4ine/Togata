namespace Togata.Speech;

// 20 ms frames. The gate is intentionally lightweight and is not a speech classifier.
internal sealed class VoiceWindow
{
    private const int Frame=320, LeadFrames=8, LimitFrames=200, MinFrames=8, PauseFrames=12;
    private const long Threshold=32L*32*Frame;
    private readonly short[] samples=new short[LimitFrames*Frame];
    private readonly long[] energies=new long[LimitFrames];
    private int used,voiced,quiet;
    private bool previewed;

    internal void Clear(){used=voiced=quiet=0;previewed=false;}

    public void Push(ReadOnlySpan<short> data,Action<float[]> emit,Action<float[]>? preview=null)
    {
        while(!data.IsEmpty)
        {
            int n=Math.Min(data.Length,Frame-used%Frame);
            data[..n].CopyTo(samples.AsSpan(used));
            data=data[n..];
            used+=n;
            if(used%Frame!=0)continue;
            int count=used/Frame;
            long energy=0;
            foreach(int v in samples.AsSpan(used-Frame,Frame))energy+=(long)v*v;
            energies[count-1]=energy;
            if(energy>=Threshold){voiced++;quiet=0;}
            else quiet++;
            if(voiced==0 && count>LeadFrames)
            {
                samples.AsSpan(Frame,LeadFrames*Frame).CopyTo(samples);
                Array.Copy(energies,1,energies,0,LeadFrames);
                used=LeadFrames*Frame;
                continue;
            }
            if(quiet>=PauseFrames)
            {
                if(voiced>=MinFrames)Emit(used,emit);
                Clear();
                continue;
            }
            if(!previewed && count>=90 && voiced>=20 && quiet<3 && preview!=null)
            {
                previewed=true;
                preview(CreateBlock(used));
            }
            if(count==LimitFrames)
            {
                // Choose a low-energy boundary in the last 800 ms, keeping both
                // sides. This limits delay without repeatedly decoding the same words.
                int cut=160;
                long best=long.MaxValue;
                for(int i=160;i<LimitFrames-2;i++)
                {
                    long score=energies[i]+energies[i+1]+energies[i+2];
                    if(score<=best){best=score;cut=i+1;}
                }
                if(voiced>=MinFrames)Emit(cut*Frame,emit);
                int left=count-cut;
                samples.AsSpan(cut*Frame,left*Frame).CopyTo(samples);
                Array.Copy(energies,cut,energies,0,left);
                used=left*Frame;
                voiced=quiet=0;
                previewed=false;
                for(int i=0;i<left;i++)
                {
                    if(energies[i]>=Threshold){voiced++;quiet=0;}
                    else quiet++;
                }
            }
        }
    }

    private void Emit(int length,Action<float[]> emit)=>emit(CreateBlock(length));

    private float[] CreateBlock(int length)
    {
        int peak=1;
        for(int i=0;i<length;i++)peak=Math.Max(peak,Math.Abs((int)samples[i]));
        float gain=Math.Min(24f/32768f,.94f/peak);
        var block=new float[Math.Max(3200,length)];
        for(int i=0;i<length;i++)block[i]=samples[i]*gain;
        return block;
    }
}
