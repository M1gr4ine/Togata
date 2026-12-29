Togata modifications to librqbit 8.1.1 (Apache-2.0)

Upstream crate SHA-256
dadca8f521242010a4c846ef5f224c217009c92e272709cdc08ba9cdabe62983
https://github.com/ikatson/rqbit/tree/00b97485160ff5b5aa2b379ea0815d568ec665f0/crates/librqbit

This copy uses the crates.io manifest and Rust sources. The optional web UI
and upstream workspace lock file are omitted. See stream/licenses/rqbit-LICENSE
and stream/licenses/Apache-2.0.txt for attribution and license terms.

Togata changed the handshake reader, session and peer connection handling
to support fragmented frames, aggregate per-stage events and one bounded
outgoing MSE/PE negotiation after a peer closes without replying. The new
MSE module implements the protocol framing and uses AWS-LC for the legacy
DH and RC4 operations. The manifest and build script link the same AWS-LC
as the shared core. No cryptographic implementation is copied from peers.
Peer and metadata traces have been reduced to avoid recording endpoints
or wire data. The offline seeder can bind its existing listener to loopback.

The legacy wire modes are for BitTorrent compatibility only. They provide
no authenticated channel. The torrent identity and piece checks still apply.

Strict probes can set `SessionOptions::peer_quota` to the same
`Arc<PeerQuota>` across metadata, retries, replacement sessions and playback.
Wrap each external peer connection once in `PeerIo::new(socket, quota)`
before any peer I/O, negotiation or buffering. The optional budget caps
bytes actually read from peer streams, including inbound handshakes, MSE,
control frames, rejected data and piece payloads. It counts writes separately.
It excludes tracker, DHT and proxy setup traffic, network overhead and bytes
still queued in the OS. Normal playback leaves the option unset.

At the limit, pending peer I/O and file reads wake, affected sessions stop,
and the owner can observe `wait_exhausted()` or `exhausted()`. The owner
must stop its own external tasks and local media endpoints. The local
`PeerQuotaExceeded` error is distinct from a peer closing the connection.

Streaming requests use the current file-relative cursor, including after
seeks. The request window adapts to verified throughput and reader demand.
Stalled pieces near the cursor can move to another peer advertising them.
Ordinary playback allows a second rescue by a different proven supplier.
Probes allow one handoff. A seek can release a full request window. Cancellation
returns request slots, and disconnects release only the departing peer's
reservations. A piece stays protected against reassignment until its checksum
has been checked.

Multiple active suppliers start with short queues. A measured fast peer with
high latency can grow from 128 to 192 or 256 requests during playback. A CHOKE
releases outstanding reservations. A connection that supplied verified data
can idle for up to 150 seconds while the playback buffer is full. Outstanding
requests still use the active read timeout. A late upload request for a
verified piece evicted from rolling storage is skipped without terminating
the connection. Other malformed requests and storage errors remain errors.

`ManagedTorrent::read_verified_at` synchronously copies cached bytes from
one verified piece without registering a stream, scheduling work or changing
the player cursor. A cache miss is an error. It can be called on a blocking
worker for a separate audio reader. The optional rolling cache pins the
piece during reads and clears availability before reusing a storage slot.
WebSeed injection uses whole pieces, validates the data before and after
storage, and shares the normal publication and request cancellation paths.

Sessions can share a foreground DHT and merge an additional peer stream.
The outgoing connector prefers TCP and can fall back to librqbit-utp.
Automatic V1 playback can give outgoing uTP a 250 ms head start on the
single negotiation retry after TCP closes before any handshake bytes.
Both transports share the original deadline. Only the winner negotiates.
Strict peer quotas and proxies disable uTP. Optional inbound TCP, limited
gateway leases and BEP 55 support are controlled independently by the core.
Inbound checks and hole punching use the supplied peer address policy.

The `togata` integration test target uses synthetic data and loopback peers
with DHT and trackers disabled. With the crate's dependencies cached, run
`cargo test --offline --no-default-features --features rust-tls --test togata --test utp_swarm`.
