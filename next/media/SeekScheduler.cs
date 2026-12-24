using System.Runtime.CompilerServices;
using MonoTorrent;
using MonoTorrent.PiecePicking;

namespace Togata.Media;

// The request window follows the demuxer's file offset, not the rest of the torrent.
// MonoTorrent owns the picker, request accounting and hash validation.
internal sealed class SeekScheduler(Func<ITorrentManagerFile?> selected) : IStreamingPieceRequester
{
    private sealed record Cursor(int Position, int End, long Seek);
    private sealed class ObservedSeek { public long Value; }
    private readonly ConditionalWeakTable<IRequester, ObservedSeek> observed = new();
    private IPieceRequesterData data = null!;
    private IMessageEnqueuer messages = null!;
    private IPiecePicker picker = null!;
    private ReadOnlyBitField[] completed = [];
    private BitField holes = null!;
    private BitField choices = null!;
    private Cursor? cursor;
    private int window;
    private int urgent = -1;
    private long urgentSince;
    private long sequence;

    public bool InEndgameMode => false;

    public void Initialise(IPieceRequesterData source, IMessageEnqueuer sender, ReadOnlySpan<ReadOnlyBitField> ignored)
    {
        data = source;
        messages = sender;
        completed = ignored.ToArray();
        picker = IgnoringPicker.Wrap(new PriorityPicker(new StandardPicker()), completed);
        picker.Initialise(source);
        holes = new BitField(source.PieceCount);
        choices = new BitField(source.PieceCount);
        window = Math.Clamp((24 << 20) / source.PieceLength, 4, 128);
        Volatile.Write(ref cursor, null);
    }

    public void SeekToPosition(ITorrentManagerFile file, long position) => Move(file, position, true);
    public void ReadToPosition(ITorrentManagerFile file, long position) => Move(file, position, false);

    private void Move(ITorrentManagerFile file, long offset, bool seeking)
    {
        int index = offset >= file.Length ? file.EndPieceIndex : data.ByteOffsetToPieceIndex(file.OffsetInTorrent + offset);
        var previous = Volatile.Read(ref cursor);
        if (previous?.Position == index) return;
        long revision = seeking ? Interlocked.Increment(ref sequence) : previous?.Seek ?? 0;
        Volatile.Write(ref cursor, new(index, file.EndPieceIndex, revision));
    }

    private Cursor? Current() => Volatile.Read(ref cursor) ??
        (selected() is { } file ? new Cursor(file.StartPieceIndex, file.EndPieceIndex, 0) : null);

    public void AddRequests(ReadOnlySpan<(IRequester Peer, ReadOnlyBitField Available)> peers)
    {
        if (Current() is not { } location) return;
        int first = Scan(location);
        foreach (var (peer, available) in peers) Dispatch(peer, available, location, first);
    }

    public void AddRequests(IRequester peer, ReadOnlyBitField available, ReadOnlySpan<ReadOnlyBitField> allPeers)
    {
        if (Current() is { } location) Dispatch(peer, available, location, Scan(location));
    }

    private int Scan(Cursor location)
    {
        holes.SetAll(false);
        foreach (var bitmap in completed) holes.Or(bitmap);
        int needed = holes.FirstFalse(location.Position, location.End);
        if (needed != urgent)
        {
            urgent = needed;
            urgentSince = Environment.TickCount64;
        }
        return needed;
    }

    private void Dispatch(IRequester peer, ReadOnlyBitField available, Cursor position, int first)
    {
        if (position.Seek > 0 && peer.CanCancelRequests)
        {
            var state = observed.GetValue(peer, static _ => new ObservedSeek());
            if (state.Value != position.Seek)
            {
                state.Value = position.Seek;
                if (first == position.Position)
                {
                    int keepThrough = Math.Min(position.End, position.Position + window - 1);
                    if (position.Position > 0) CancelRequests(peer, 0, position.Position - 1);
                    if (keepThrough + 1 < data.PieceCount) CancelRequests(peer, keepThrough + 1, data.PieceCount - 1);
                }
            }
        }

        if (first < 0 || !peer.CanRequestMorePieces || peer.IsChoking && (!peer.SupportsFastPeer || peer.IsAllowedFastPieces.Count == 0)) return;
        int budget = data.PieceLength >= (4 << 20) && peer.DownloadSpeed >= (1536 << 10) ? 128 : 64;
        int free = Math.Min(budget, peer.MaxPendingRequests) - peer.AmRequestingPiecesCount;
        if (free <= 0) return;
        int end = Math.Min(position.End, first + window - 1);
        choices.SetAll(false).SetTrue((first, end)).And(available).NAnd(holes);
        if (choices.AllFalse && end < position.End)
        {
            int previous = end;
            end = Math.Min(position.End, first + window * 4 - 1);
            choices.SetTrue((previous + 1, end)).And(available).NAnd(holes);
        }
        if (choices.AllFalse) return;

        int copies = Environment.TickCount64 - urgentSince >= 1500 ? 2 : 1;
        while (free > 0 && !peer.IsChoking && choices[first] &&
               picker.ContinueAnyExistingRequest(peer, choices, first, first, copies, out var request))
        {
            messages.EnqueueRequest(peer, request);
            free--;
        }
        if (free == 0) return;
        Span<PieceSegment> slots = stackalloc PieceSegment[free];
        int count = picker.PickPiece(peer, choices, [], first, end, slots);
        if (count > 0) messages.EnqueueRequests(peer, slots[..count]);
    }

    public void CancelRequests(IRequester peer, int startIndex, int endIndex)
    {
        if (peer.AmRequestingPiecesCount == 0) return;
        var canceled = new PieceSegment[peer.AmRequestingPiecesCount];
        int count = picker.CancelRequests(peer, startIndex, endIndex, canceled);
        if (count != 0) messages.EnqueueCancellations(peer, canceled.AsSpan(0, count));
    }

    public int CurrentRequestCount() => picker?.CurrentRequestCount() ?? 0;
    public bool IsInteresting(IRequester peer, ReadOnlyBitField available) => picker?.IsInteresting(peer, available) == true;
    public void RequestRejected(IRequester peer, PieceSegment pieceSegment) => picker.RequestRejected(peer, pieceSegment);
    public bool ValidatePiece(IRequester peer, PieceSegment pieceSegment, out bool pieceComplete, HashSet<IRequester> peersInvolved) =>
        picker.ValidatePiece(peer, pieceSegment, out pieceComplete, peersInvolved);
}
