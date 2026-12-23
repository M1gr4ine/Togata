using MonoTorrent;
using MonoTorrent.PiecePicking;
using Togata.Torrent;

internal static class StreamRequesterChecks
{
    private const int PieceBytes=1024*1024;
    private const int BlockBytes=16*1024;
    private const int TotalPieces=112;

    private sealed class File(int start,int end,Priority priority,int pieceBytes):ITorrentManagerFile
    {
        public string Path=>priority==Priority.DoNotDownload?"attachment.txt":"feature.mp4";
        public int StartPieceIndex=>start;
        public int EndPieceIndex=>end;
        public int PieceCount=>end-start+1;
        public long Length=>(long)PieceCount*pieceBytes;
        public long Padding=>0;
        public long OffsetInTorrent=>(long)start*pieceBytes;
        public MerkleRoot PiecesRoot=>default;
        public ReadOnlyBitField BitField {get;}=new(end-start+1);
        public string FullPath=>Path;
        public string DownloadCompleteFullPath=>Path;
        public string DownloadIncompleteFullPath=>Path;
        public Priority Priority=>priority;
    }

    private sealed class Data(int pieceBytes=PieceBytes):IPieceRequesterData
    {
        public IList<ITorrentManagerFile> Files {get;}=[new File(0,1,Priority.DoNotDownload,pieceBytes),
            new File(2,101,Priority.Highest,pieceBytes),new File(102,111,Priority.DoNotDownload,pieceBytes)];
        public int PieceCount=>TotalPieces;
        public int PieceLength=>pieceBytes;
        public int SegmentsPerPiece(int index)=>(pieceBytes+BlockBytes-1)/BlockBytes;
        public int ByteOffsetToPieceIndex(long offset)=>(int)(offset/pieceBytes);
        public int BytesPerPiece(int index)=>pieceBytes;
    }

    private sealed class Peer(int limit=12):IRequester
    {
        public int AmRequestingPiecesCount {get;set;}
        public bool CanRequestMorePieces=>AmRequestingPiecesCount<MaxPendingRequests;
        public long DownloadSpeed {get;set;}=1024*1024;
        public List<int> IsAllowedFastPieces {get;}=[];
        public bool IsChoking=>false;
        public int MaxPendingRequests=>limit;
        public int RepeatedHashFails=>0;
        public List<int> SuggestedPieces {get;}=[];
        public bool SupportsFastPeer=>true;
        public bool CanCancelRequests {get;set;}=true;
        public int PreferredRequestAmount(int pieceLength)=>16;
    }

    private sealed class Messages:IMessageEnqueuer
    {
        public readonly Dictionary<IRequester,List<PieceSegment>> Pending=[];
        public readonly List<(IRequester Peer,PieceSegment Segment)> Cancels=[];
        private List<PieceSegment> Queue(IRequester peer)
        {
            if(!Pending.TryGetValue(peer,out var list))Pending[peer]=list=[];
            return list;
        }
        public void EnqueueRequest(IRequester peer,PieceSegment segment)=>Queue(peer).Add(segment);
        public void EnqueueRequests(IRequester peer,Span<PieceSegment> segments)
        {foreach(var segment in segments)EnqueueRequest(peer,segment);}
        public void EnqueueCancellation(IRequester peer,PieceSegment segment)
        {Cancels.Add((peer,segment));Queue(peer).Remove(segment);}
        public void EnqueueCancellations(IRequester peer,Span<PieceSegment> segments)
        {foreach(var segment in segments)EnqueueCancellation(peer,segment);}
    }

    private sealed class TestTime:TimeProvider
    {
        internal long Now;
        public override long TimestampFrequency=>1000;
        public override long GetTimestamp()=>Now;
    }

    private sealed class Fixture
    {
        public readonly Data Data;
        public readonly Messages Messages=new();
        public readonly BitField Downloaded=new(TotalPieces);
        public readonly TestTime Time=new();
        public readonly IStreamingPieceRequester Requester;
        public ITorrentManagerFile Feature=>Data.Files[1];
        public Fixture(int pieceBytes=PieceBytes)
        {
            Data=new Data(pieceBytes);
            Requester=new BtStreamRequester(Time);
            Requester.Initialise(Data,Messages,[Downloaded]);
            Requester.SeekToPosition(Feature,0);
        }
        public static ReadOnlyBitField Available(params int[] pieces)=>new BitField(TotalPieces).SetTrue(pieces);
        public void Add(Peer peer,ReadOnlyBitField bits)=>Requester.AddRequests(peer,bits,[]);
        public void Refresh(params (IRequester,ReadOnlyBitField)[] peers)=>Requester.AddRequests(peers);
        public List<PieceSegment> Pending(Peer peer)=>Messages.Pending.TryGetValue(peer,out var list)?list:[];
    }

    internal static void Run(Action<bool,string> check)
    {
        var f=new Fixture();
        var peer=new Peer();
        var have=Fixture.Available(Enumerable.Range(0,TotalPieces).ToArray());
        for(int i=0;i<5;i++)f.Add(peer,have);
        check(f.Pending(peer).Count>4 && f.Pending(peer).Count<=peer.MaxPendingRequests &&
            peer.AmRequestingPiecesCount<=peer.MaxPendingRequests,
            "BT requester pipelines more than four blocks without exceeding the peer limit");
        check(f.Pending(peer).All(s=>s.PieceIndex is >=2 and <=101),
            "BT requester excludes files marked DoNotDownload");

        const int largePiece=4*1024*1024;
        var fast=new Fixture(largePiece);
        var fastPeer=new Peer(128){DownloadSpeed=1536L*1024};
        fast.Add(fastPeer,have);
        check(fast.Pending(fastPeer).Count==128 && fastPeer.AmRequestingPiecesCount==128,
            "established fast peer fills the larger bounded request window");
        var fastOriginal=fast.Pending(fastPeer).ToArray();
        fastPeer.DownloadSpeed=0;
        fast.Add(fastPeer,have);
        check(fastOriginal.SequenceEqual(fast.Pending(fastPeer)) && fast.Messages.Cancels.Count==0,
            "rate changes do not discard already requested blocks");
        fastPeer.DownloadSpeed=4L*1024*1024;
        fast.Requester.SeekToPosition(fast.Feature,50L*largePiece);
        fast.Add(fastPeer,have);
        check(fast.Messages.Cancels.Count==fastOriginal.Length &&
            fast.Pending(fastPeer).Count==128 && fast.Pending(fastPeer).All(s=>s.PieceIndex>=52),
            "large pipeline still cancels stale blocks on a distant seek");
        var capped=new Fixture(largePiece);
        var highLimit=new Peer(256){DownloadSpeed=16L*1024*1024};
        capped.Add(highLimit,have);
        check(capped.Pending(highLimit).Count==128,
            "fast peer is capped even when the negotiated limit is larger");
        var limited=new Fixture(largePiece);
        var smallLimit=new Peer(20){DownloadSpeed=16L*1024*1024};
        limited.Add(smallLimit,have);
        check(limited.Pending(smallLimit).Count==20 && smallLimit.AmRequestingPiecesCount<=smallLimit.MaxPendingRequests,
            "fast peer never exceeds its advertised request limit");
        var cold=new Fixture(largePiece);
        var unproven=new Peer(128){DownloadSpeed=1536L*1024-1};
        cold.Add(unproven,have);
        check(cold.Pending(unproven).Count==64,
            "slow or newly connected peer keeps the original bounded pipeline");

        var small=new Fixture(2471936);
        var smallPeer=new Peer(128){DownloadSpeed=16L*1024*1024};
        small.Add(smallPeer,have);
        check(small.Pending(smallPeer).Count==64,
            "smaller unaligned pieces keep the original window even for a fast peer");

        var x=new Fixture();
        var a=new Peer();var b=new Peer();
        x.Add(a,Fixture.Available(2));
        x.Add(b,Fixture.Available(3));
        check(x.Pending(a).Any(s=>s.PieceIndex==2) && x.Pending(b).Any(s=>s.PieceIndex==3),
            "BT requester uses peers holding complementary nearby pieces");

        var reject=new Fixture();
        var p=new Peer(6);
        reject.Add(p,have);
        var rejected=reject.Pending(p).First();
        reject.Pending(p).Remove(rejected);
        reject.Requester.RequestRejected(p,rejected);
        reject.Add(p,have);
        check(reject.Pending(p).Count==p.MaxPendingRequests && p.AmRequestingPiecesCount<=p.MaxPendingRequests,
            "BT requester replenishes the queue after a rejected block");
        reject.Requester.CancelRequests(p,2,2);
        check(reject.Messages.Cancels.Count>0 && reject.Pending(p).All(s=>s.PieceIndex!=2),
            "explicit cancellation removes the requested piece from the peer queue");
        reject.Add(p,have);
        check(reject.Pending(p).Count>0 && p.AmRequestingPiecesCount<=p.MaxPendingRequests,
            "BT requester refills after explicit cancellation");

        var before=f.Pending(peer).ToArray();
        f.Requester.SeekToPosition(f.Feature,50L*PieceBytes);
        f.Refresh((peer,have));
        f.Add(peer,have);
        check(before.Length>0 && f.Messages.Cancels.Any(c=>before.Contains(c.Segment)) &&
            f.Pending(peer).Count>0 && f.Pending(peer).All(s=>s.PieceIndex>=52 && s.PieceIndex<=101) &&
            peer.AmRequestingPiecesCount<=peer.MaxPendingRequests,
            "BT requester cancels stale requests and refills around a distant seek");
        check(f.Pending(peer).All(s=>s.PieceIndex is >=2 and <=101),
            "BT requester never schedules attachments after a seek");

        // A single-peer callback must clean a saturated old queue before
        // checking whether the peer is able to accept new requests.
        var single=new Fixture();
        var lone=new Peer(8);
        single.Add(lone,have);
        var oldBlocks=single.Pending(lone).ToArray();
        check(oldBlocks.Length==lone.MaxPendingRequests && !lone.CanRequestMorePieces,
            "single-peer fixture begins with a full old queue");
        single.Requester.SeekToPosition(single.Feature,50L*PieceBytes);
        single.Add(lone,have);
        check(single.Messages.Cancels.Count==oldBlocks.Length &&
            single.Pending(lone).Count==lone.MaxPendingRequests &&
            single.Pending(lone).All(s=>s.PieceIndex>=52),
            "single full peer cancels old blocks and immediately requests the new window");
        int singleCancels=single.Messages.Cancels.Count;
        single.Add(lone,have);single.Refresh((lone,have));
        check(single.Messages.Cancels.Count==singleCancels,
            "repeated single and batch callbacks do not cancel the same generation twice");

        var nearby=new Fixture();
        var nearPeer=new Peer(8);
        nearby.Add(nearPeer,have);
        var nearBlocks=nearby.Pending(nearPeer).ToArray();
        nearby.Requester.SeekToPosition(nearby.Feature,PieceBytes/2);
        nearby.Add(nearPeer,have);
        nearby.Requester.ReadToPosition(nearby.Feature,PieceBytes);
        nearby.Refresh((nearPeer,have));
        check(nearby.Messages.Cancels.Count==0 && nearBlocks.SequenceEqual(nearby.Pending(nearPeer)),
            "same-piece seek and sequential read retain in-flight blocks");

        var probe=new Fixture();
        var probingPeer=new Peer(8);
        probe.Add(probingPeer,have);
        var probeBlocks=probe.Pending(probingPeer).ToArray();
        probe.Downloaded[4]=true;
        probe.Requester.SeekToPosition(probe.Feature,2L*PieceBytes);
        probe.Add(probingPeer,have);
        probe.Requester.SeekToPosition(probe.Feature,0);
        probe.Add(probingPeer,have);
        check(probe.Messages.Cancels.Count==0 && probeBlocks.SequenceEqual(probe.Pending(probingPeer)),
            "a demuxer probe of a nearby cached piece and return preserves the original requests");

        var forward=new Fixture();
        var forwardPeer=new Peer(64);
        forward.Add(forwardPeer,have);
        var earlier=forward.Pending(forwardPeer).Take(60).ToArray();
        foreach(var segment in earlier)
        {
            forward.Pending(forwardPeer).Remove(segment);
            if(!forward.Requester.ValidatePiece(forwardPeer,segment,out _,[]))throw new Exception("invalid fixture block");
        }
        forward.Add(forwardPeer,have);
        var useful=forward.Pending(forwardPeer).Where(x=>x.PieceIndex==3).ToArray();
        check(useful.Length>0 && forward.Pending(forwardPeer).Any(x=>x.PieceIndex==2),
            "forward-seek fixture has both old and useful requests");
        forward.Requester.SeekToPosition(forward.Feature,PieceBytes);
        forward.Add(forwardPeer,have);
        check(forward.Messages.Cancels.Count>0 && forward.Messages.Cancels.All(x=>x.Segment.PieceIndex==2) &&
            useful.All(forward.Pending(forwardPeer).Contains) &&
            forward.Pending(forwardPeer).Count==64 && forward.Pending(forwardPeer).All(x=>x.PieceIndex>=3),
            "cross-piece forward seek cancels only obsolete blocks and preserves useful requests");
        int forwardCancels=forward.Messages.Cancels.Count;
        forward.Add(forwardPeer,have);
        forward.Requester.ReadToPosition(forward.Feature,2L*PieceBytes);
        forward.Refresh((forwardPeer,have));
        check(forward.Messages.Cancels.Count==forwardCancels,
            "repeat callbacks and sequential reads do not recancel after a forward seek");

        var combined=new Fixture();
        var combinedPeer=new Peer(8);
        combined.Add(combinedPeer,have);
        combined.Requester.SeekToPosition(combined.Feature,90L*PieceBytes);
        combined.Add(combinedPeer,have);
        combined.Requester.SeekToPosition(combined.Feature,0);
        combined.Requester.SeekToPosition(combined.Feature,2L*PieceBytes);
        combined.Add(combinedPeer,have);
        check(combined.Pending(combinedPeer).Count>0 && combined.Pending(combinedPeer).All(x=>x.PieceIndex is >=4 and <=35) &&
            combined.Messages.Cancels.Any(x=>x.Segment.PieceIndex>=92),
            "a near seek cannot hide an earlier unprocessed distant seek");

        var late=new Fixture();
        var earlyPeer=new Peer(8);var latePeer=new Peer(8);
        late.Add(earlyPeer,Fixture.Available(2));
        late.Add(latePeer,Fixture.Available(3));
        late.Requester.SeekToPosition(late.Feature,50L*PieceBytes);
        late.Refresh((earlyPeer,have));
        int earlyCancelled=late.Messages.Cancels.Count;
        late.Add(latePeer,have);
        check(earlyCancelled>0 && late.Messages.Cancels.Count>earlyCancelled &&
            late.Pending(earlyPeer).Count>0 && late.Pending(latePeer).Count>0 &&
            late.Pending(earlyPeer).All(s=>s.PieceIndex>=52) &&
            late.Pending(latePeer).All(s=>s.PieceIndex>=52),
            "a peer absent from the batch still applies the seek on its own later callback");

        var rapid=new Fixture();
        var rapidPeer=new Peer(8);
        rapid.Add(rapidPeer,have);
        rapid.Requester.SeekToPosition(rapid.Feature,50L*PieceBytes);
        rapid.Requester.SeekToPosition(rapid.Feature,80L*PieceBytes);
        rapid.Requester.SeekToPosition(rapid.Feature,0);
        rapid.Add(rapidPeer,have);
        check(rapid.Pending(rapidPeer).Count>0 &&
            rapid.Pending(rapidPeer).All(s=>s.PieceIndex is >=2 and <=33),
            "several seeks before the peer callback use the final target");

        var cannot=new Fixture();
        var hesitant=new Peer(8);
        cannot.Add(hesitant,have);
        hesitant.CanCancelRequests=false;
        cannot.Requester.SeekToPosition(cannot.Feature,50L*PieceBytes);
        cannot.Add(hesitant,have);
        check(cannot.Messages.Cancels.Count==0 && cannot.Pending(hesitant).All(s=>s.PieceIndex<52),
            "peers that cannot cancel keep their existing requests");
        hesitant.CanCancelRequests=true;
        cannot.Add(hesitant,have);
        check(cannot.Messages.Cancels.Count>0 && cannot.Pending(hesitant).All(s=>s.PieceIndex>=52),
            "seek cleanup remains pending until cancellation becomes available");

        var shared=new Fixture();
        var first=new Peer();var second=new Peer();
        shared.Add(first,Fixture.Available(2));
        shared.Add(second,Fixture.Available(2));
        check(shared.Pending(first).Count>0 && shared.Pending(second).Count>0 &&
            shared.Pending(first).All(s=>s.PieceIndex==2) && shared.Pending(second).All(s=>s.PieceIndex==2) &&
            !shared.Pending(first).Intersect(shared.Pending(second)).Any(),
            "two peers share one urgent piece without immediately duplicating blocks");

        var completed=new Fixture();
        var worker=new Peer();
        bool pieceDone=false,allValid=true;
        for(int round=0;round<20 && !pieceDone;round++)
        {
            completed.Add(worker,Fixture.Available(2,3));
            foreach(var segment in completed.Pending(worker).ToArray())
            {
                completed.Pending(worker).Remove(segment);
                allValid&=completed.Requester.ValidatePiece(worker,segment,out bool pieceComplete,[]);
                if(pieceComplete && segment.PieceIndex==2)
                {
                    pieceDone=true;
                    completed.Downloaded[2]=true;
                }
            }
        }
        completed.Add(worker,Fixture.Available(2,3));
        check(allValid && pieceDone && completed.Pending(worker).Any(s=>s.PieceIndex==3) &&
            completed.Pending(worker).All(s=>s.PieceIndex!=2),
            "validated complete piece is ignored and the next missing piece advances");

        var tail=new Fixture();
        var tailPeer=new Peer();
        tail.Requester.SeekToPosition(tail.Feature,99L*PieceBytes);
        tail.Refresh((tailPeer,have));
        tail.Add(tailPeer,have);
        check(tail.Pending(tailPeer).Count>0 && tail.Pending(tailPeer).All(s=>s.PieceIndex==101),
            "last feature piece is requested without crossing into the trailing attachment");

        var slow=new Fixture();
        var holder=new Peer(64);
        var helper=new Peer(8);
        var onlyHead=Fixture.Available(2);
        slow.Add(holder,onlyHead);
        var head=slow.Pending(holder).ToArray();
        check(head.Length==64,"all urgent blocks are in flight under the peer limit");
        foreach(var segment in head.Skip(1))
            if(!slow.Requester.ValidatePiece(holder,segment,out _,[]))throw new Exception("invalid block");
        slow.Time.Now=1499;
        slow.Add(helper,onlyHead);
        check(slow.Pending(helper).Count==0,"do not duplicate recent in-flight data");
        slow.Time.Now=1500;
        slow.Add(helper,onlyHead);
        check(slow.Pending(helper).SequenceEqual(head.Take(1)) &&
            slow.Requester.ValidatePiece(helper,head[0],out bool done,[]) && done &&
            !slow.Requester.ValidatePiece(holder,head[0],out _,[]),
            "another peer can complete a stalled tail block, and its late copy is not accepted twice");

        var sparse=new Fixture();
        sparse.Downloaded[2]=true;
        sparse.Downloaded[3]=true;
        sparse.Downloaded[5]=true;
        var rare=new Peer();
        sparse.Add(rare,Fixture.Available(0,1,2,3,5,89,110));
        check(sparse.Pending(rare).Count>0 && sparse.Pending(rare).All(s=>s.PieceIndex==89),
            "sparse peers contribute later pieces without requesting completed data or attachments");
        var close=new Peer();
        sparse.Add(close,have);
        check(sparse.Pending(close).Count>0 && sparse.Pending(close).All(s=>s.PieceIndex==4),
            "first missing piece wins over scattered pieces ahead");
    }
}
