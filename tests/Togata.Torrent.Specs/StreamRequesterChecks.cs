using MonoTorrent;
using MonoTorrent.PiecePicking;
using Togata.Torrent;

internal static class StreamRequesterChecks
{
    private const int PieceBytes=1024*1024;
    private const int BlockBytes=16*1024;
    private const int TotalPieces=112;

    private sealed class File(int start,int end,Priority priority):ITorrentManagerFile
    {
        public string Path=>priority==Priority.DoNotDownload?"attachment.txt":"feature.mp4";
        public int StartPieceIndex=>start;
        public int EndPieceIndex=>end;
        public int PieceCount=>end-start+1;
        public long Length=>(long)PieceCount*PieceBytes;
        public long Padding=>0;
        public long OffsetInTorrent=>(long)start*PieceBytes;
        public MerkleRoot PiecesRoot=>default;
        public ReadOnlyBitField BitField {get;}=new(end-start+1);
        public string FullPath=>Path;
        public string DownloadCompleteFullPath=>Path;
        public string DownloadIncompleteFullPath=>Path;
        public Priority Priority=>priority;
    }

    private sealed class Data:IPieceRequesterData
    {
        public IList<ITorrentManagerFile> Files {get;}=[new File(0,1,Priority.DoNotDownload),
            new File(2,101,Priority.Highest),new File(102,111,Priority.DoNotDownload)];
        public int PieceCount=>TotalPieces;
        public int PieceLength=>PieceBytes;
        public int SegmentsPerPiece(int index)=>PieceBytes/BlockBytes;
        public int ByteOffsetToPieceIndex(long offset)=>(int)(offset/PieceBytes);
        public int BytesPerPiece(int index)=>PieceBytes;
    }

    private sealed class Peer(int limit=12):IRequester
    {
        public int AmRequestingPiecesCount {get;set;}
        public bool CanRequestMorePieces=>AmRequestingPiecesCount<MaxPendingRequests;
        public long DownloadSpeed=>1024*1024;
        public List<int> IsAllowedFastPieces {get;}=[];
        public bool IsChoking=>false;
        public int MaxPendingRequests=>limit;
        public int RepeatedHashFails=>0;
        public List<int> SuggestedPieces {get;}=[];
        public bool SupportsFastPeer=>true;
        public bool CanCancelRequests=>true;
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
        public readonly Data Data=new();
        public readonly Messages Messages=new();
        public readonly BitField Downloaded=new(TotalPieces);
        public readonly TestTime Time=new();
        public readonly IStreamingPieceRequester Requester;
        public ITorrentManagerFile Feature=>Data.Files[1];
        public Fixture()
        {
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
