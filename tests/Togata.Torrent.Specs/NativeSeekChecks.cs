using System.Diagnostics;
using Togata.Playback;

internal static class NativeSeekChecks
{
    // Use a long high-bitrate fixture, with data available immediately.
    // This is a demuxer capacity test, not a measurement of peer throughput.
    internal static async Task Buffer(string fixture,Action<bool,string> check)
    {
        using var deadline=new CancellationTokenSource(TimeSpan.FromSeconds(35));
        using var file=File.OpenHandle(fixture,FileMode.Open,FileAccess.Read,FileShare.Read,FileOptions.Asynchronous);
        long length=RandomAccess.GetLength(file);
        int budget=new BtBufferPolicy(length,0).ForwardMiB;
        await using var player=new MpvPlayer(0,headless:true,headlessGpu:true);
        player.SetMuted(true);
        long served=0;
        async ValueTask<int> Read(long offset,byte[] data,int count,CancellationToken token)
        {
            int n=await RandomAccess.ReadAsync(file,data.AsMemory(0,count),offset,token);
            Interlocked.Add(ref served,n);
            return n;
        }
        player.LoadTorrent("http://127.0.0.1:1/test-only/video",0,true,length,Read);
        var ct=deadline.Token;
        while(player.State.Duration<=0 || !player.State.IsPaused)await Task.Delay(50,ct);
        double duration=player.State.Duration;
        double target=Math.Min(240,Math.Min(duration,budget*1048576d*duration/length))*.88;
        while(player.State.CacheSeconds<target)await Task.Delay(50,ct);
        check(player.State.IsPaused && player.State.Position<.25,
            $"paused read-ahead budget={budget} MiB, delivered={Interlocked.Read(ref served)/1048576d:F1} MiB, buffered={player.State.CacheSeconds:F2}s of {duration:F2}s");
        double jump=target*.65;
        var watch=Stopwatch.StartNew();
        player.Seek(jump,true);
        while(Math.Abs(player.State.Position-jump)>.25 || player.State.IsBuffering)await Task.Delay(15,ct);
        player.Play();
        while(!player.State.IsPlaying || player.State.Position<jump+.2)await Task.Delay(15,ct);
        check(Math.Abs(player.State.Position-jump)<2,$"cached jump to {jump:F2}s advanced 0.2s in {watch.ElapsedMilliseconds}ms");
    }

    // Supply a high bitrate MP4 or MKV with distant keyframes and audio.
    // Block the original read indefinitely: only actual seek cancellation can
    // make this test pass. The destination bytes themselves are already local.
    internal static async Task Run(string fixture,Action<bool,string> check)
    {
        using var deadline=new CancellationTokenSource(TimeSpan.FromSeconds(25));
        var ct=deadline.Token;
        using var file=File.OpenHandle(fixture,FileMode.Open,FileAccess.Read,FileShare.Read,FileOptions.Asynchronous);
        long length=RandomAccess.GetLength(file);
        check(length>=32*1024*1024,"large video fixture");
        const string url="http://127.0.0.1:1/test-only/video";
        await using var player=new MpvPlayer(0,headless:true,headlessGpu:true);
        player.SetMuted(true);
        var blocked=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var interrupted=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int ended=0;
        string? error=null;
        player.Ended+=()=>Interlocked.Increment(ref ended);
        player.Error+=message=>Volatile.Write(ref error,message);
        async Task Wait(Func<bool> ready)
        {
            while(!ready())
            {
                if(Volatile.Read(ref error) is {} why)throw new Exception(why);
                await Task.Delay(15,ct);
            }
        }
        async ValueTask<int> Read(long offset,byte[] data,int count,CancellationToken token)
        {
            if(offset>=8*1024*1024 && offset<9*1024*1024)
            {
                blocked.TrySetResult();
                try{await Task.Delay(Timeout.Infinite,token);}
                finally{interrupted.TrySetResult();}
            }
            return await RandomAccess.ReadAsync(file,data.AsMemory(0,count),offset,token);
        }

        player.LoadTorrent(url,0,false,length,Read);
        await blocked.Task.WaitAsync(ct);
        await Wait(()=>player.State.Position>.2 && player.State.Duration>0);
        double duration=player.State.Duration;
        double target=duration*.55;
        var watch=Stopwatch.StartNew();
        player.Seek(target,true);
        await interrupted.Task.WaitAsync(ct);
        await Wait(()=>player.State.IsPlaying && player.State.Position>target+.6 && player.State.Position<target+2);
        check(ended==0 && player.State.Source==url,$"blocked read interrupted, target advances without EOF in {watch.ElapsedMilliseconds} ms");
        check(player.State.BtResumeSeconds==12,"steady playback restores a larger reserve after seeking");

        player.Pause();
        await Wait(()=>player.State.IsPaused);
        var landed=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        double final=duration*.82;
        player.SeekCompleted+=_=>{if(Math.Abs(player.State.Position-final)<.25)landed.TrySetResult();};
        foreach(double part in new[]{.30,.77,.14})
        {
            player.Seek(duration*part,true);
            await Task.Delay(55,ct);
        }
        player.Seek(final,true);
        await landed.Task.WaitAsync(ct);
        await Task.Delay(250,ct);
        check(player.State.IsPaused && Math.Abs(player.State.Position-final)<.25 && player.State.BtResumeSeconds==.5,
            "rapid paused seeks keep the final frame and fast recovery");
        player.Play();
        await Wait(()=>player.State.IsPlaying && player.State.Position>final+.7 && player.State.Position<final+2);
        check(ended==0 && error==null,"resume at last destination with audio and video");

        // Simulate an in-flight remote piece while the user briefly points
        // elsewhere and then returns to the same destination.
        var atStart=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var fetching=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var available=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int cancelledTargets=0;
        player.LoadTorrent(url,0,false,length,async (offset,data,count,token)=>
        {
            if(offset>=8*1024*1024 && offset<9*1024*1024)
            {
                atStart.TrySetResult();
                await Task.Delay(Timeout.Infinite,token);
            }
            if(offset>length*.35 && offset<length*.65 && !available.Task.IsCompleted)
            {
                fetching.TrySetResult();
                try{await available.Task.WaitAsync(token);}
                catch(OperationCanceledException){Interlocked.Increment(ref cancelledTargets);throw;}
            }
            return await RandomAccess.ReadAsync(file,data.AsMemory(0,count),offset,token);
        });
        await atStart.Task.WaitAsync(ct);
        await Wait(()=>player.State.IsPlaying && player.State.Position>.2 && player.State.Position<2);
        player.Seek(target,true);
        await fetching.Task.WaitAsync(ct);
        player.Seek(final,true);
        await Task.Delay(95,ct);
        player.Seek(target,true);
        await Task.Delay(220,ct);
        available.SetResult();
        await Wait(()=>player.State.IsPlaying && player.State.Position>target+.3 && player.State.Position<target+2);
        check(cancelledTargets==0 && ended==0,"coalesced return to pending target keeps its in-flight piece");

        var pending=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var cancelled=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        player.LoadTorrent(url,0,false,length,async (_,_,_,token)=>
        {
            pending.TrySetResult();
            try{await Task.Delay(Timeout.Infinite,token);return 0;}
            finally{cancelled.TrySetResult();}
        });
        await pending.Task.WaitAsync(ct);
        GC.Collect();
        player.Load(Path.GetFullPath(fixture));
        await cancelled.Task.WaitAsync(ct);
        await Wait(()=>player.State.Source==Path.GetFullPath(fixture) && player.State.IsPlaying && player.State.Position>.2);
        check(error==null && ended==0 && player.State.BtResumeSeconds==0,
            "replacing blocked BT input leaves ordinary playback intact");

        player.LoadTorrent(url,0,false,length,(_,_,_,_)=>throw new IOException("simulated read failure"));
        await Wait(()=>Volatile.Read(ref error)!=null);
        check(ended==0 && error!.Contains("BT 视频读取中断"),"read failure is not reported as end of movie");
    }
}
