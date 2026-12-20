using System.Runtime.InteropServices;
using System.Threading.Channels;
using NAudio.CoreAudioApi;
using NAudio.Wave;

[assembly:System.Runtime.CompilerServices.InternalsVisibleTo("Togata.Speech.Specs")]
namespace Togata.Speech;

// One frame is 20 ms. Keep 160 ms before an onset, stop at a pause, and
// limit continuous dialogue to four seconds. This is an energy gate, not a VAD.
internal sealed class VoiceWindow
{
    private const int Frame=320, Lead=8*Frame, Limit=200*Frame;
    private readonly short[] samples=new short[Limit];
    private int used,voiced,quiet;
    internal void Clear()=>used=voiced=quiet=0;

    public void Push(ReadOnlySpan<short> data,Action<float[]> emit)
    {
        while(!data.IsEmpty)
        {
            int n=Math.Min(data.Length,Frame-used%Frame);
            data[..n].CopyTo(samples.AsSpan(used));
            data=data[n..];
            used+=n;
            if(used%Frame!=0)continue;
            long energy=0;
            foreach(int v in samples.AsSpan(used-Frame,Frame))energy+=v*v;
            if(energy>=32*32*Frame){voiced++;quiet=0;}
            else quiet++;
            if(voiced==0 && used>Lead)
            {
                samples.AsSpan(Frame,Lead).CopyTo(samples);
                used=Lead;
            }
            if(used<Limit && (voiced==0 || quiet<16))continue;
            if(voiced>=10)
            {
                int peak=1;
                for(int i=0;i<used;i++)peak=Math.Max(peak,Math.Abs((int)samples[i]));
                var gain=Math.Min(24f/32768f,.94f/peak);
                var block=new float[used];
                for(int i=0;i<used;i++)block[i]=samples[i]*gain;
                emit(block);
            }
            Clear();
        }
    }
}

public sealed class LiveSpeech
{
    private sealed record Packet(float[] Samples,int Epoch,long End);
    private readonly VoiceWindow window=new();
    private readonly object sync=new();
    private readonly Channel<Packet> work=Channel.CreateBounded<Packet>(new BoundedChannelOptions(1)
        {FullMode=BoundedChannelFullMode.DropOldest});
    private bool listening;
    private int epoch;
    public bool Current(int tag){lock(sync)return listening && tag==epoch;}

    public void Listen(bool enabled)
    {
        lock(sync)
        {
            if(listening==enabled)return;
            listening=enabled;
            ++epoch;
            window.Clear();
            while(work.Reader.TryRead(out _)){}
        }
    }
    internal void Feed(ReadOnlySpan<short> pcm)
    {
        lock(sync)if(listening)
            window.Push(pcm,block=>work.Writer.TryWrite(new Packet(block,epoch,Environment.TickCount64)));
    }
    public async Task RunAsync(string mode,Action ready,Action<SpeechLine,int> report,CancellationToken token)
    {
        if(!OperatingSystem.IsWindowsVersionAtLeast(10,0,20348))throw new PlatformNotSupportedException();
        // No device-wide or microphone fallback. Only the process playing this movie.
        using var recorder=await new WasapiRecorderBuilder()
            .WithProcessLoopback((uint)Environment.ProcessId,ProcessLoopbackMode.IncludeTargetProcessTree)
            .WithFormat(new WaveFormat(16000,16,1)).BuildAsync().ConfigureAwait(false);
        using var decoder=await SpeechDecoder.StartAsync(mode,token).ConfigureAwait(false);
        recorder.DataAvailable+=(buffer,flags,_,_)=>
        {
            if((flags&AudioClientBufferFlags.Silent)!=0)
            {
                Span<short> silence=stackalloc short[320];
                silence.Clear();
                for(int left=buffer.Length/2;left>0;left-=silence.Length)
                    Feed(silence[..Math.Min(left,silence.Length)]);
            }
            else Feed(MemoryMarshal.Cast<byte,short>(buffer));
        };
        recorder.RecordingStopped+=(_,e)=>work.Writer.TryComplete(e.Exception??new IOException("进程音频已停止"));
        token.ThrowIfCancellationRequested();
        recorder.StartRecording();
        try
        {
            ready();
            await foreach(var item in work.Reader.ReadAllAsync(token).ConfigureAwait(false))
            {
                if(!Current(item.Epoch) || Environment.TickCount64-item.End>3500)continue;
                var line=await decoder.ReadAsync(item.Samples,token).ConfigureAwait(false);
                if(Current(item.Epoch) && Environment.TickCount64-item.End<7500 && line.Chinese.Length>0)
                    report(line,item.Epoch);
            }
        }
        finally
        {
            Listen(false);
            recorder.StopRecording();
        }
    }
}
