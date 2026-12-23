namespace Togata.Speech;

// The positions refer to the incoming 16 kHz stream, even when leading silence
// has been discarded. The returned audio includes context around those positions.
internal sealed class TimedVoiceWindow
{
    private const int Frame=320, LeadFrames=8, LimitFrames=200, PauseFrames=15, MinVoice=8*Frame;
    private const long ThresholdPerSample=32L*32;
    private readonly short[] samples=new short[LimitFrames*Frame];
    private readonly long[] energy=new long[LimitFrames];
    private readonly int[] size=new int[LimitFrames];
    private long origin;
    private int used,voiced,quiet;
    private bool finished;

    public void Push(ReadOnlySpan<short> pcm,Action<float[],long,long> emit)
    {
        if(finished)throw new InvalidOperationException("This audio stream is already finished.");
        while(!pcm.IsEmpty)
        {
            int n=Math.Min(pcm.Length,Frame-used%Frame);
            pcm[..n].CopyTo(samples.AsSpan(used));
            pcm=pcm[n..];
            used+=n;
            if(used%Frame==0)CompleteFrame(emit);
        }
    }

    public void Finish(Action<float[],long,long> emit)
    {
        if(finished)return;
        finished=true;
        if(used%Frame!=0)Measure(used/Frame,used%Frame);
        if(voiced>=MinVoice)Emit(used,emit);
        origin+=used;
        used=voiced=quiet=0;
    }

    private void CompleteFrame(Action<float[],long,long> emit)
    {
        int count=used/Frame;
        Measure(count-1,Frame);
        if(voiced==0 && count>LeadFrames)
        {
            Shift(Frame);
            return;
        }
        if(quiet>=PauseFrames)
        {
            if(voiced>=MinVoice)Emit(used,emit);
            origin+=used;
            used=voiced=quiet=0;
            return;
        }
        if(count==LimitFrames)
        {
            // Select a low-energy boundary within the last 800 ms.
            int cut=160;
            long best=long.MaxValue;
            // Leave at least one minimum-length reply after a forced cut.
            // Otherwise a 4 s utterance can lose its last one or two frames.
            for(int i=160;i<LimitFrames-MinVoice/Frame;i++)
            {
                long score=energy[i]+energy[i+1]+energy[i+2];
                if(score<=best){best=score;cut=i+1;}
            }
            Emit(cut*Frame,emit);
            Shift(cut*Frame);
            Recount();
        }
    }

    private void Measure(int frame,int length)
    {
        long sum=0;
        foreach(int v in samples.AsSpan(frame*Frame,length))sum+=(long)v*v;
        energy[frame]=sum;
        size[frame]=length;
        if(sum>=ThresholdPerSample*length){voiced+=length;quiet=0;}
        else quiet++;
    }

    private void Recount()
    {
        voiced=quiet=0;
        for(int i=0;i<(used+Frame-1)/Frame;i++)
        {
            if(energy[i]>=ThresholdPerSample*size[i]){voiced+=size[i];quiet=0;}
            else quiet++;
        }
    }

    private void Shift(int length)
    {
        int frames=length/Frame, remaining=used-length, remainingFrames=(remaining+Frame-1)/Frame;
        samples.AsSpan(length,remaining).CopyTo(samples);
        Array.Copy(energy,frames,energy,0,remainingFrames);
        Array.Copy(size,frames,size,0,remainingFrames);
        origin+=length;
        used=remaining;
    }

    private void Emit(int length,Action<float[],long,long> emit)
    {
        int first=-1,last=-1,active=0;
        int frames=(length+Frame-1)/Frame;
        for(int i=0;i<frames;i++)
        {
            int n=Math.Min(size[i],length-i*Frame);
            if(n>0 && energy[i]>=ThresholdPerSample*size[i])
            {
                if(first<0)first=i;
                last=i;
                active+=n;
            }
        }
        if(active<MinVoice)return;
        int peak=1;
        for(int i=0;i<length;i++)peak=Math.Max(peak,Math.Abs((int)samples[i]));
        float gain=Math.Min(24f/32768f,.94f/peak);
        var block=new float[Math.Max(3200,length)];
        for(int i=0;i<length;i++)block[i]=samples[i]*gain;
        emit(block,origin+(long)first*Frame,origin+(long)last*Frame+Math.Min(size[last],length-last*Frame));
    }
}
