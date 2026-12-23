using System.Diagnostics;

namespace Togata.Core;

// Scoped to one HttpClient. Entries never retain an individual caller's token.
internal sealed class SharedRequests<TKey,TValue> where TKey:notnull
{
    private sealed class Entry
    {
        internal readonly CancellationTokenSource Stop=new();
        internal readonly TaskCompletionSource<TValue> Result=new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal int Waiters;
        internal bool Complete;
        internal long Expires;
    }
    private readonly object gate=new();
    private readonly Dictionary<TKey,Entry> entries=new();
    private const int Capacity=64;
    private readonly TimeSpan lifetime;
    private readonly Func<TValue,bool> retain;
    internal SharedRequests(TimeSpan lifetime,Func<TValue,bool> retain)
    {
        this.lifetime=lifetime;
        this.retain=retain;
    }
    internal async Task<TValue> Get(TKey key,Func<CancellationToken,Task<TValue>> fetch,CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        Entry? entry;
        bool start=false;
        lock(gate)
        {
            long now=Stopwatch.GetTimestamp();
            foreach(var old in entries.Where(p=>p.Value.Complete && p.Value.Expires<=now).Select(p=>p.Key).ToArray())
                entries.Remove(old);
            if(!entries.TryGetValue(key,out entry))
            {
                if(entries.Count>=Capacity)entry=null;
                else
                {
                    entry=new Entry();
                    entries.Add(key,entry);
                    start=true;
                }
            }
            if(entry!=null)entry.Waiters++;
        }
        if(entry==null)return await fetch(token).ConfigureAwait(false);
        if(start)_=Run(key,entry,fetch);
        try{return await entry.Result.Task.WaitAsync(token).ConfigureAwait(false);}
        finally
        {
            bool cancel=false;
            lock(gate)
            {
                entry.Waiters--;
                if(entry.Waiters==0 && !entry.Complete)
                {
                    if(entries.TryGetValue(key,out var current) && ReferenceEquals(current,entry))entries.Remove(key);
                    cancel=true;
                }
            }
            if(cancel)try{entry.Stop.Cancel();}catch(ObjectDisposedException){}
        }
    }
    private async Task Run(TKey key,Entry entry,Func<CancellationToken,Task<TValue>> fetch)
    {
        try
        {
            var result=await fetch(entry.Stop.Token).ConfigureAwait(false);
            lock(gate)
            {
                entry.Complete=true;
                if(lifetime<=TimeSpan.Zero || !retain(result))
                {
                    if(entries.TryGetValue(key,out var current) && ReferenceEquals(current,entry))entries.Remove(key);
                }
                else entry.Expires=Stopwatch.GetTimestamp()+(long)(lifetime.TotalSeconds*Stopwatch.Frequency);
            }
            entry.Result.TrySetResult(result);
        }
        catch(Exception error)
        {
            lock(gate)
            {
                entry.Complete=true;
                if(entries.TryGetValue(key,out var current) && ReferenceEquals(current,entry))entries.Remove(key);
            }
            entry.Result.TrySetException(error);
            // All callers may already have cancelled.
            _=entry.Result.Task.Exception;
        }
        finally{entry.Stop.Dispose();}
    }
}
