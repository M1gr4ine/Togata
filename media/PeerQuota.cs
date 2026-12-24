using System.Net;
using MonoTorrent;
using MonoTorrent.Connections;
using MonoTorrent.Connections.Peer;
using ReusableTasks;

namespace Togata.Media;

internal sealed class PeerQuota(long limit, Action exhausted) : IDisposable
{
    private readonly object gate = new();
    private long received, reserved;
    private long sent;
    private TaskCompletionSource available = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly CancellationTokenSource stopReads = new();
    public long Received => Interlocked.Read(ref received);
    public long Sent => Interlocked.Read(ref sent);
    public bool Exhausted => Received == limit;

    public void Dispose()
    {
        stopReads.Cancel();
        stopReads.Dispose();
    }

    public Factories Attach(Factories original) => original
        .WithPeerConnectionCreator("ipv4", uri => new MeteredPeer(original.CreatePeerConnection(uri)!, this))
        .WithPeerConnectionCreator("ipv6", uri => new MeteredPeer(original.CreatePeerConnection(uri)!, this))
        .WithPeerConnectionListenerCreator(endpoint => new MeteredListener(original.CreatePeerConnectionListener(endpoint), this));

    private async ValueTask<int> Reserve(int size, CancellationToken token)
    {
        while (true)
        {
            Task waiting;
            lock (gate)
            {
                token.ThrowIfCancellationRequested();
                if (received == limit) throw new IOException("BT 探测流量已达上限。");
                int grant = (int)Math.Min(size, limit - received - reserved);
                if (grant > 0)
                {
                    reserved += grant;
                    return grant;
                }
                waiting = available.Task;
            }
            await waiting.WaitAsync(token);
        }
    }

    private void Return(int reservedBytes, int newBytes)
    {
        bool atLimit;
        lock (gate)
        {
            reserved -= reservedBytes;
            Interlocked.Add(ref received, newBytes);
            atLimit = received == limit && newBytes > 0;
            var pulse = available;
            available = new(TaskCreationOptions.RunContinuationsAsynchronously);
            pulse.TrySetResult();
        }
        if (atLimit)
        {
            stopReads.Cancel();
            exhausted();
        }
    }

    private sealed class MeteredPeer(IPeerConnection peer, PeerQuota quota) : IPeerConnection
    {
        private readonly CancellationTokenSource invalid = CancellationTokenSource.CreateLinkedTokenSource(quota.stopReads.Token);
        private readonly CancellationToken cancellation = quota.stopReads.Token;
        private int disposed;
        public ReadOnlyMemory<byte> AddressBytes => peer.AddressBytes;
        public bool CanReconnect => peer.CanReconnect;
        public bool Disposed => peer.Disposed;
        public IPEndPoint? EndPoint => peer.EndPoint;
        public bool IsIncoming => peer.IsIncoming;
        public Uri Uri => peer.Uri;
        public ReusableTask ConnectAsync() => peer.ConnectAsync();

        public async ReusableTask<int> ReceiveAsync(Memory<byte> buffer)
        {
            if (buffer.IsEmpty) return 0;
            cancellation.ThrowIfCancellationRequested();
            int limit = await quota.Reserve(buffer.Length, invalid.Token);
            int count = 0;
            try
            {
                count = await peer.ReceiveAsync(buffer[..limit]);
                return count;
            }
            finally { quota.Return(limit, count); }
        }

        public async ReusableTask<int> SendAsync(Memory<byte> buffer)
        {
            int count = await peer.SendAsync(buffer);
            Interlocked.Add(ref quota.sent, count);
            return count;
        }

        public void Dispose()
        {
            if (Interlocked.Exchange(ref disposed, 1) != 0) return;
            invalid.Cancel();
            peer.Dispose();
            invalid.Dispose();
        }
    }

    private sealed class MeteredListener : IPeerConnectionListener
    {
        private readonly IPeerConnectionListener listener;
        public MeteredListener(IPeerConnectionListener listener, PeerQuota quota)
        {
            this.listener = listener;
            listener.ConnectionReceived += (_, args) =>
            {
                var handler = ConnectionReceived;
                if (handler is null || quota.Exhausted) args.Connection.Dispose();
                else handler(this, new PeerConnectionEventArgs(new MeteredPeer(args.Connection, quota), args.InfoHash));
            };
            listener.StatusChanged += (_, args) => StatusChanged?.Invoke(this, args);
        }
        public event EventHandler<PeerConnectionEventArgs>? ConnectionReceived;
        public event EventHandler<EventArgs>? StatusChanged;
        public IPEndPoint? LocalEndPoint => listener.LocalEndPoint;
        public IPEndPoint PreferredLocalEndPoint => listener.PreferredLocalEndPoint;
        public ListenerStatus Status => listener.Status;
        public void Start() => listener.Start();
        public void Stop() => listener.Stop();
    }
}
