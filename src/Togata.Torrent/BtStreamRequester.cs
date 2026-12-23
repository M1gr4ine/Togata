using MonoTorrent;
using MonoTorrent.PiecePicking;
using System.Runtime.CompilerServices;

namespace Togata.Torrent;

// Keep MonoTorrent's picker, block accounting, priority masks and verification.
// Its default streaming requester normally caps each peer at four blocks,
// leaving a high-latency connection idle between replies. Fill the negotiated
// queue around the first hole in front of the demuxer instead.
internal sealed class BtStreamRequester(TimeProvider? clock=null) : IStreamingPieceRequester
{
    // A faster established peer can keep a larger bandwidth-delay product in
    // flight. The per-peer advertised limit remains authoritative.
    private const int BasePipeline=64, MaxPipeline=128;
    // At 500 ms round trip the original 1 MiB queue tops out near 2 MiB/s.
    // A higher threshold could never expand that connection's window.
    private const long FastPeerBytesPerSecond=1536L*1024;
    private readonly TimeProvider time=clock??TimeProvider.System;
    private sealed record Cursor(int First,int Last,int Generation,int FarGeneration);
    private volatile Cursor? cursor;
    private sealed class PeerGeneration { internal int Value,FarValue; }
    private ConditionalWeakTable<IRequester,PeerGeneration> handled=new();
    private IPieceRequesterData? data;
    private IMessageEnqueuer? queue;
    private IPiecePicker? picker;
    private ReadOnlyBitField[] ignored=[];
    private BitField? skip,usable;
    private PieceSegment[] cancellations=[];
    private int window;
    private int urgent=-1;
    private long urgentSince;
    internal Func<ITorrentManagerFile?>? Feature {get;init;}

    public bool InEndgameMode=>false;

    public void Initialise(IPieceRequesterData torrentData,IMessageEnqueuer enqueuer,
        ReadOnlySpan<ReadOnlyBitField> ignorableBitfields)
    {
        data=torrentData;
        queue=enqueuer;
        ignored=ignorableBitfields.ToArray();
        picker=IgnoringPicker.Wrap(new PriorityPicker(new StandardPicker()),ignored);
        picker.Initialise(torrentData);
        skip=new(torrentData.PieceCount);
        usable=new(torrentData.PieceCount);
        window=Math.Clamp(32*1024*1024/torrentData.PieceLength,4,128);
        cursor=null;
        handled=new();
        urgent=-1;
    }

    // Only publish an immutable position on the stream's reader thread.
    // All mutations of the picker belong to MonoTorrent's scheduler thread.
    public void SeekToPosition(ITorrentManagerFile file,long position)=>Move(file,position,true);
    public void ReadToPosition(ITorrentManagerFile file,long position)=>Move(file,position,false);
    private void Move(ITorrentManagerFile file,long position,bool seek)
    {
        if(data==null)return;
        int first=position>=file.Length ? file.EndPieceIndex :
            data.ByteOffsetToPieceIndex(file.OffsetInTorrent+Math.Max(position,0));
        var old=cursor;
        if(old!=null && old.First==first && old.Last==file.EndPieceIndex)return;
        // A cross-piece seek should release requests behind the target, even
        // when it remains in the old window. Keep useful requests ahead unless
        // a distant or backward seek requires pruning the far end as well.
        bool distant=seek && (old==null || first<old.First ||
            first>Math.Min(old.Last,(long)old.First+window-1));
        cursor=new(first,file.EndPieceIndex,(old?.Generation??0)+(seek?1:0),
            (old?.FarGeneration??0)+(distant?1:0));
    }

    private Cursor? Position()
    {
        var current=cursor;
        if(current!=null)return current;
        var file=Feature?.Invoke();
        return file==null ? null : new(file.StartPieceIndex,file.EndPieceIndex,0,0);
    }

    private int FirstMissing(Cursor current)
    {
        skip!.SetAll(false);
        foreach(var bits in ignored)skip.Or(bits);
        int first=skip.FirstFalse(current.First,current.Last);
        if(first!=urgent)
        {
            urgent=first;
            urgentSince=time.GetTimestamp();
        }
        return first;
    }

    public void AddRequests(ReadOnlySpan<(IRequester Peer,ReadOnlyBitField Available)> peers)
    {
        if(data==null || peers.IsEmpty || Position() is not {} current)return;
        foreach(var (peer,_) in peers)Reposition(peer,current);
        int first=FirstMissing(current);
        if(first<0)return;
        foreach(var (peer,bits) in peers)Fill(peer,bits,first,current.Last);
    }

    public void AddRequests(IRequester peer,ReadOnlyBitField available,ReadOnlySpan<ReadOnlyBitField> allPeers)
    {
        if(data==null || Position() is not {} current)return;
        // Even a full queue must discard obsolete requests before the
        // CanRequestMorePieces check in Fill.
        Reposition(peer,current);
        int first=FirstMissing(current);
        if(first>=0)Fill(peer,available,first,current.Last);
    }

    private void Reposition(IRequester peer,Cursor current)
    {
        var state=handled.GetValue(peer,static _=>new PeerGeneration());
        if(state.Value==current.Generation && state.FarValue==current.FarGeneration)return;
        if(peer.AmRequestingPiecesCount>0 && !peer.CanCancelRequests)return;
        bool pruneFar=state.FarValue!=current.FarGeneration;
        state.Value=current.Generation;
        state.FarValue=current.FarGeneration;
        if(peer.AmRequestingPiecesCount==0)return;
        // Demuxers can probe a nearby cached piece and immediately return.
        // Such a probe needs no new blocks, so keep the earlier queue intact.
        if(!pruneFar)
            foreach(var bits in ignored)if(bits[current.First])return;
        if(current.First>0)CancelRequests(peer,0,current.First-1);
        if(pruneFar)
        {
            int last=(int)Math.Min(current.Last,(long)current.First+window-1);
            if(last<data!.PieceCount-1)CancelRequests(peer,last+1,data.PieceCount-1);
        }
    }

    private void Fill(IRequester peer,ReadOnlyBitField available,int first,int end)
    {
        if(!peer.CanRequestMorePieces || peer.IsChoking &&
            (!peer.SupportsFastPeer || peer.IsAllowedFastPieces.Count==0))return;
        int target=data!.PieceLength>=4*1024*1024 && peer.DownloadSpeed>=FastPeerBytesPerSecond
            ?MaxPipeline:BasePipeline;
        int limit=Math.Min(target,peer.MaxPendingRequests);
        if(peer.AmRequestingPiecesCount>=limit)return;
        int last=Math.Min(end,first+window-1);
        // Never edit a peer bitfield. Restrict suggestions and allowed-fast
        // pieces too. A peer with only later pieces can still help ahead.
        usable!.SetAll(false).SetTrue((first,last)).And(available).NAnd(skip!);
        if(usable.AllFalse && last<end)
        {
            int farther=Math.Min(end,first+window*4-1);
            usable.SetTrue((last+1,farther)).And(available).NAnd(skip!);
            last=farther;
        }
        if(usable.AllFalse)return;
        int copies=time.GetElapsedTime(urgentSince).TotalMilliseconds>=1500?2:1;
        Span<PieceSegment> blocks=stackalloc PieceSegment[MaxPipeline];
        while(peer.CanRequestMorePieces && peer.AmRequestingPiecesCount<limit)
        {
            // Share the urgent piece across peers. A slow last block can be
            // retried by one other peer after a delay, not on every read.
            if(!peer.IsChoking && usable[first] &&
                picker!.ContinueAnyExistingRequest(peer,usable,first,first,copies,out var next))
            {
                queue!.EnqueueRequest(peer,next);
                continue;
            }
            var space=blocks[..(limit-peer.AmRequestingPiecesCount)];
            int n=picker!.PickPiece(peer,usable,[],first,last,space);
            if(n==0)break;
            queue!.EnqueueRequests(peer,space[..n]);
        }
    }

    public bool ValidatePiece(IRequester peer,PieceSegment pieceSegment,out bool pieceComplete,
        HashSet<IRequester> peersInvolved)
    {
        pieceComplete=false;
        return picker!=null && picker.ValidatePiece(peer,pieceSegment,out pieceComplete,peersInvolved);
    }
    public bool IsInteresting(IRequester peer,ReadOnlyBitField available)=>
        picker?.IsInteresting(peer,available)==true;
    public void CancelRequests(IRequester peer,int startIndex,int endIndex)
    {
        int count=peer.AmRequestingPiecesCount;
        if(picker==null || count<=0)return;
        if(cancellations.Length<count)cancellations=new PieceSegment[count];
        int n=picker.CancelRequests(peer,startIndex,endIndex,cancellations.AsSpan(0,count));
        if(n!=0)queue!.EnqueueCancellations(peer,cancellations.AsSpan(0,n));
    }
    public void RequestRejected(IRequester peer,PieceSegment pieceSegment)=>picker?.RequestRejected(peer,pieceSegment);
    public int CurrentRequestCount()=>picker?.CurrentRequestCount()??0;
}
