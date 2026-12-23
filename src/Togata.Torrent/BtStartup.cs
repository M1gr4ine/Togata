using MonoTorrent;

namespace Togata.Torrent;

// A short-lived handoff after a successful probe or playback. No media
// payloads, profile serialization, live connections or background downloads.
public sealed class BtStartup
{
    private readonly long acquired=Environment.TickCount64;
    private readonly InfoHashes identity;
    internal readonly ReadOnlyMemory<byte> Manifest;
    internal readonly PeerInfo[] Peers;
    public bool Fresh=>Environment.TickCount64-acquired<TimeSpan.FromMinutes(10).TotalMilliseconds;

    internal BtStartup(InfoHashes hashes,ReadOnlyMemory<byte> metadata,PeerInfo[] peers)
    {
        identity=hashes;
        Manifest=metadata;
        Peers=peers;
    }

    internal bool Matches(MagnetLink magnet)=>Fresh && identity.Equals(magnet.InfoHashes);
}
