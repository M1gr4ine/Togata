pub(crate) mod holepunch;

use std::{
    net::SocketAddr,
    sync::Arc,
    time::{Duration, Instant},
};

use anyhow::{bail, Context};
use buffers::{ByteBuf, ByteBufOwned};
use librqbit_core::{
    hash_id::Id20,
    lengths::{ChunkInfo, ValidPieceIndex},
};
use parking_lot::RwLock;
use peer_binary_protocol::{
    extended::{handshake::ExtendedHandshake, ExtendedMessage, PeerExtendedMessageIds, PeerIP},
    serialize_piece_preamble, Handshake, Message, MessageOwned, PIECE_MESSAGE_DEFAULT_LEN,
};
use serde::{Deserialize, Serialize};
use serde_with::serde_as;
use tokio::time::timeout;
use tracing::{debug, trace};

use crate::{
    handshake::{closed, Failure, StopRetry},
    mse::{self, PeerWriter, Reader, Writer},
    read_buf::ReadBuf,
    spawn_utils::BlockingSpawner,
    stream_connect::StreamConnector,
};
use tokio_util::sync::CancellationToken;

pub trait PeerConnectionHandler {
    fn rolling_playback(&self) -> bool {
        false
    }
    async fn watch_playback(&self, _active: Duration, _idle: Duration) -> anyhow::Result<()> {
        std::future::pending().await
    }
    fn on_connected(&self, _connection_time: Duration, _via_utp: bool) {}
    // Only active, public torrents opt in. Metadata and strict probes use
    // the defaults and cannot request, relay or dial through BEP 55.
    fn holepunch_id(&self) -> Option<u8> {
        None
    }
    fn on_holepunch(&self, _packet: holepunch::Packet) {}
    fn take_holepunch(&self) -> Option<bool> {
        None
    }
    fn should_send_bitfield(&self) -> bool;
    fn serialize_bitfield_message_to_buf(&self, buf: &mut Vec<u8>) -> anyhow::Result<usize>;
    fn on_handshake<B>(&self, handshake: Handshake<B>) -> anyhow::Result<()>;
    fn on_extended_handshake(
        &self,
        extended_handshake: &ExtendedHandshake<ByteBuf>,
    ) -> anyhow::Result<()>;
    async fn on_received_message(&self, msg: Message<ByteBuf<'_>>) -> anyhow::Result<()>;
    fn should_transmit_have(&self, id: ValidPieceIndex) -> bool;
    fn on_uploaded_bytes(&self, bytes: u32);
    fn read_chunk(&self, chunk: &ChunkInfo, buf: &mut [u8]) -> anyhow::Result<()>;
    fn update_my_extended_handshake(
        &self,
        _handshake: &mut ExtendedHandshake<ByteBuf>,
    ) -> anyhow::Result<()> {
        Ok(())
    }
}

/// A previously announced piece left a disposable playback cache while an
/// upload waited for rate limiting. No payload or upload credit is produced.
#[derive(Debug)]
pub(crate) struct RetiredUpload;

impl std::fmt::Display for RetiredUpload {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("piece no longer cached")
    }
}

impl std::error::Error for RetiredUpload {}

#[derive(Debug)]
pub enum WriterRequest {
    Message(MessageOwned),
    Holepunch(holepunch::Packet),
    ReadChunkRequest(ChunkInfo),
    Disconnect(anyhow::Result<()>),
}

#[serde_as]
#[derive(Default, Debug, Copy, Clone, Serialize, Deserialize)]
pub struct PeerConnectionOptions {
    #[serde_as(as = "Option<serde_with::DurationSeconds>")]
    pub connect_timeout: Option<Duration>,

    #[serde_as(as = "Option<serde_with::DurationSeconds>")]
    pub read_write_timeout: Option<Duration>,

    #[serde_as(as = "Option<serde_with::DurationSeconds>")]
    pub keep_alive_interval: Option<Duration>,
}

pub(crate) struct PeerConnection<H> {
    handler: H,
    addr: SocketAddr,
    info_hash: Id20,
    peer_id: Id20,
    options: PeerConnectionOptions,
    spawner: BlockingSpawner,
    connector: Arc<StreamConnector>,
}

pub(crate) async fn with_timeout<T, E>(
    timeout_value: Duration,
    fut: impl std::future::Future<Output = Result<T, E>>,
) -> anyhow::Result<T>
where
    E: Into<anyhow::Error>,
{
    match timeout(timeout_value, fut).await {
        Ok(v) => v.map_err(Into::into),
        Err(_) => anyhow::bail!("timeout at {timeout_value:?}"),
    }
}

struct ManagePeerArgs<R, W> {
    video: bool,
    handshake_supports_extended: bool,
    read_buf: ReadBuf,
    write_buf: Vec<u8>,
    read: R,
    write: PeerWriter<W>,
    outgoing_chan: tokio::sync::mpsc::UnboundedReceiver<WriterRequest>,
    have_broadcast: tokio::sync::broadcast::Receiver<ValidPieceIndex>,
}

impl<H: PeerConnectionHandler> PeerConnection<H> {
    pub fn new(
        addr: SocketAddr,
        info_hash: Id20,
        peer_id: Id20,
        handler: H,
        options: Option<PeerConnectionOptions>,
        spawner: BlockingSpawner,
        connector: Arc<StreamConnector>,
    ) -> Self {
        PeerConnection {
            handler,
            addr,
            info_hash,
            peer_id,
            spawner,
            options: options.unwrap_or_default(),
            connector,
        }
    }

    // By the time this is called:
    // read_buf should start with valuable data. The handshake should be removed from it.
    pub async fn manage_peer_incoming(
        &self,
        outgoing_chan: tokio::sync::mpsc::UnboundedReceiver<WriterRequest>,
        read_buf: ReadBuf,
        handshake: Handshake<ByteBufOwned>,
        mut conn: crate::PeerIo<tokio::net::TcpStream>,
        have_broadcast: tokio::sync::broadcast::Receiver<ValidPieceIndex>,
    ) -> anyhow::Result<()> {
        use tokio::io::AsyncWriteExt;

        let rwtimeout = self
            .options
            .read_write_timeout
            .unwrap_or_else(|| Duration::from_secs(10));

        if handshake.info_hash != self.info_hash.0 {
            anyhow::bail!("wrong info hash");
        }

        if handshake.peer_id == self.peer_id.0 {
            bail!("looks like we are connecting to ourselves");
        }

        let handshake_supports_extended = handshake.supports_extended();
        let mut write_buf = Vec::<u8>::with_capacity(PIECE_MESSAGE_DEFAULT_LEN);
        Handshake::new(self.info_hash, self.peer_id).serialize(&mut write_buf);
        with_timeout(rwtimeout, conn.write_all(&write_buf))
            .await
            .context("error writing handshake")?;
        write_buf.clear();

        self.handler.on_handshake(handshake)?;

        let (read, write) = tokio::io::split(conn);

        self.manage_peer(ManagePeerArgs {
            video: true,
            handshake_supports_extended,
            read_buf,
            write_buf,
            read,
            write: PeerWriter::plain(write),
            outgoing_chan,
            have_broadcast,
        })
        .await
    }

    // Togata: one plain attempt and at most one MSE/PE attempt. Never
    // negotiate after a partial frame, protocol/identity rejection or timeout.
    async fn exchange(
        &self,
        read: Reader,
        mut write: Writer,
        request: &[u8],
        negotiate: bool,
        counts: &parking_lot::Mutex<crate::HandshakeCounts>,
    ) -> anyhow::Result<(Reader, PeerWriter<Writer>, ReadBuf, bool)> {
        use tokio::io::AsyncWriteExt;
        let (mut read, write) = if negotiate {
            mse::negotiate(read, write, &self.info_hash.0, request).await?
        } else {
            write.write_all(request).await?;
            (read, PeerWriter::plain(write))
        };
        let mut buf = ReadBuf::new();
        let h = buf.read_handshake(&mut read).await?;
        if h.info_hash != self.info_hash.0 || h.peer_id == self.peer_id.0 {
            return Err(Failure::Rejected.into());
        }
        let extended = h.supports_extended();
        // Extension support may still be insufficient for a metadata peer,
        // even though the base BT handshake and identity are valid.
        {
            let mut stats = counts.lock();
            stats.handshakes += 1;
            stats.negotiated_handshakes += u64::from(negotiate);
        }
        self.handler.on_handshake(h)?;
        Ok((read, write, buf, extended))
    }

    pub async fn manage_peer_outgoing(
        &self,
        outgoing_chan: tokio::sync::mpsc::UnboundedReceiver<WriterRequest>,
        have_broadcast: tokio::sync::broadcast::Receiver<ValidPieceIndex>,
        video_stop: Option<&CancellationToken>,
    ) -> anyhow::Result<()> {
        let rwtimeout = self
            .options
            .read_write_timeout
            .unwrap_or_else(|| Duration::from_secs(10));

        let connect_timeout = self
            .options
            .connect_timeout
            .unwrap_or_else(|| Duration::from_secs(10));

        let (counts, stop) = match video_stop {
            Some(token) => (&self.connector.stats.video, token),
            None => (&self.connector.stats.metadata, &self.connector.stop),
        };
        let mut write_buf = Vec::<u8>::with_capacity(PIECE_MESSAGE_DEFAULT_LEN);
        Handshake::new(self.info_hash, self.peer_id).serialize(&mut write_buf);
        let deadline = tokio::time::Instant::now() + rwtimeout;
        let mut negotiate = false;
        let mut retry_video_tcp_eof = false;
        let punch = self.handler.take_holepunch();
        let (read, write, read_buf, handshake_supports_extended) = loop {
            let now = Instant::now();
            let connect = async {
                match punch {
                    Some(prefer_incoming) => self.connector.connect_utp(self.addr, prefer_incoming).await,
                    None => self.connector.connect_for_handshake(self.addr, retry_video_tcp_eof).await,
                }
            };
            let (read, write, is_utp) = tokio::select! {
                biased;
                _ = stop.cancelled() => return Err(anyhow::anyhow!("cancelled").context(StopRetry)),
                _ = tokio::time::sleep_until(deadline) => {
                    if negotiate {
                        counts.lock().handshake_timeout += 1;
                        return Err(anyhow::Error::new(Failure::Timeout).context(StopRetry));
                    }
                    bail!("connection deadline reached")
                }
                connection = with_timeout(connect_timeout, connect) =>
                    connection.context("error connecting")
                        .map_err(|e| if negotiate { e.context(StopRetry) } else { e })?,
            };
            if is_utp {
                counts.lock().utp_connections += 1;
            } else {
                counts.lock().tcp_connections += 1;
            }
            self.handler.on_connected(now.elapsed(), is_utp);
            let result = tokio::select! {
                biased;
                _ = stop.cancelled() => return Err(anyhow::anyhow!("cancelled").context(StopRetry)),
                _ = tokio::time::sleep_until(deadline) => Err(Failure::Timeout.into()),
                result = self.exchange(read, write, &write_buf, negotiate, counts) => result,
            };
            let mut stats = counts.lock();
            match result {
                Ok(peer) => break peer,
                Err(e) => {
                    let Some(failure) = e.downcast_ref::<Failure>() else {
                        return Err(e.context(StopRetry));
                    };
                    stats.failed(failure);
                    if negotiate || *failure != Failure::Eof || stop.is_cancelled()
                        || tokio::time::Instant::now() >= deadline
                    {
                        return Err(e.context(StopRetry));
                    }
                    stats.negotiation_attempts += 1;
                    negotiate = true;
                    retry_video_tcp_eof = video_stop.is_some() && !is_utp;
                }
            }
        };
        write_buf.clear();

        self.manage_peer(ManagePeerArgs {
            video: video_stop.is_some(),
            handshake_supports_extended,
            read_buf,
            write_buf,
            read,
            write,
            outgoing_chan,
            have_broadcast,
        })
        .await
    }

    async fn manage_peer(
        &self,
        args: ManagePeerArgs<
            impl tokio::io::AsyncRead + Send + Unpin,
            impl tokio::io::AsyncWrite + Send + Unpin,
        >,
    ) -> anyhow::Result<()> {
        let mut received_piece = false;
        let video = args.video;
        let result = self.run_peer(args, &mut received_piece).await;
        // Include a close during our first extended handshake write. A
        // cancelled future, timeout or deliberate local disconnect is not EOF.
        if video && !received_piece && result.as_ref().is_err_and(|e| {
            e.downcast_ref::<std::io::Error>().is_some_and(closed)
        }) {
            self.connector.stats.video.lock().handshake_no_data += 1;
        }
        result
    }

    async fn run_peer(
        &self,
        args: ManagePeerArgs<
            impl tokio::io::AsyncRead + Send + Unpin,
            impl tokio::io::AsyncWrite + Send + Unpin,
        >,
        received_piece: &mut bool,
    ) -> anyhow::Result<()> {
        let ManagePeerArgs {
            video: _,
            handshake_supports_extended,
            mut read_buf,
            mut write_buf,
            mut read,
            mut write,
            mut outgoing_chan,
            mut have_broadcast,
        } = args;

        let rwtimeout = self
            .options
            .read_write_timeout
            .unwrap_or_else(|| Duration::from_secs(10));

        // Playback can fill the entire lookahead then legitimately wait much
        // longer than the ordinary I/O deadline. A separate progress deadline
        // below covers the wait for the first piece and every pending batch.
        let playback = self.connector.quota.is_none() && self.handler.rolling_playback();
        let read_timeout = if playback {
            rwtimeout.saturating_mul(15).min(Duration::from_secs(150)).max(rwtimeout)
        } else {
            rwtimeout
        };
        let ids = RwLock::new(PeerExtendedMessageIds::default());
        let remote_ids = &ids;
        let supports_extended = handshake_supports_extended;

        if supports_extended {
            let mut my_extended = ExtendedHandshake::new();
            my_extended.v = Some(ByteBuf(crate::client_name_and_version().as_bytes()));
            my_extended.yourip = Some(PeerIP(self.addr.ip()));
            self.handler
                .update_my_extended_handshake(&mut my_extended)?;
            let my_extended = Message::Extended(ExtendedMessage::Handshake(my_extended));
            my_extended
                .serialize(&mut write_buf, &Default::default)
                .unwrap();
            with_timeout(rwtimeout, write.send(&mut write_buf))
                .await
                .context("error writing extended handshake")?;
            write_buf.clear();
        }

        let writer = async move {
            let keep_alive_interval = self
                .options
                .keep_alive_interval
                .unwrap_or_else(|| Duration::from_secs(120));

            if self.handler.should_send_bitfield() {
                let len = self
                    .handler
                    .serialize_bitfield_message_to_buf(&mut write_buf)?;
                with_timeout(rwtimeout, write.send(&mut write_buf[..len]))
                    .await
                    .context("error writing bitfield to peer")?;
                trace!("sent bitfield");
            }

            let len = MessageOwned::Unchoke.serialize(&mut write_buf, &Default::default)?;
            with_timeout(rwtimeout, write.send(&mut write_buf[..len]))
                .await
                .context("error writing unchoke")?;
            trace!("sent unchoke");

            let mut broadcast_closed = false;

            loop {
                let req = loop {
                    break tokio::select! {
                        r = have_broadcast.recv(), if !broadcast_closed => match r {
                            Ok(id) => {
                                if self.handler.should_transmit_have(id) {
                                     WriterRequest::Message(MessageOwned::Have(id.get()))
                                } else {
                                    continue
                                }
                            },
                            Err(tokio::sync::broadcast::error::RecvError::Closed) => {
                                broadcast_closed = true;
                                debug!("broadcast channel closed, will not poll it anymore");
                                continue
                            },
                            _ => continue
                        },
                        r = timeout(keep_alive_interval, outgoing_chan.recv()) => match r {
                            Ok(Some(msg)) => msg,
                            Ok(None) => {
                                anyhow::bail!("closing writer, channel closed");
                            }
                            Err(_) => WriterRequest::Message(MessageOwned::KeepAlive),
                        }
                    };
                };

                let mut uploaded_add = None;

                let len = match req {
                    WriterRequest::Holepunch(packet) => {
                        // Re-check the current mapping: BEP 10 allows a peer
                        // to change the extension ID or disable it mid-stream.
                        let Some(id) = self.handler.holepunch_id() else { continue };
                        packet.encode(id, &mut write_buf)
                    }
                    WriterRequest::Message(msg) => {
                        if matches!(msg, Message::Extended(ExtendedMessage::UtPex(_)))
                            && remote_ids.read().ut_pex.is_none()
                        {
                            continue;
                        }
                        msg.serialize(&mut write_buf, &|| {
                            let ids = remote_ids.read();
                            PeerExtendedMessageIds {
                                ut_pex: ids.ut_pex,
                                ut_metadata: ids.ut_metadata,
                            }
                        })?
                    }
                    WriterRequest::ReadChunkRequest(chunk) => {
                        #[allow(unused_mut)]
                        let mut skip_reading_for_e2e_tests = false;

                        #[cfg(test)]
                        {
                            use tracing::warn;
                            // This is poor-mans fault injection for running e2e tests.
                            use crate::tests::test_util::TestPeerMetadata;
                            let tpm = TestPeerMetadata::from_peer_id(self.peer_id);
                            use rand::Rng;
                            if rand::rng().random_bool(tpm.disconnect_probability()) {
                                bail!("disconnecting, to simulate failure in tests");
                            }

                            #[allow(clippy::cast_possible_truncation)]
                            let sleep_ms = (rand::rng().random::<f64>()
                                * (tpm.max_random_sleep_ms as f64))
                                as u64;
                            tokio::time::sleep(Duration::from_millis(sleep_ms)).await;

                            if rand::rng().random_bool(tpm.bad_data_probability()) {
                                warn!("will NOT actually read the data to simulate a malicious peer that sends garbage");
                                write_buf.fill(0);
                                skip_reading_for_e2e_tests = true;
                            }
                        }

                        // this whole section is an optimization
                        write_buf.resize(PIECE_MESSAGE_DEFAULT_LEN, 0);
                        let preamble_len = serialize_piece_preamble(&chunk, &mut write_buf);
                        let full_len = preamble_len + chunk.size as usize;
                        write_buf.resize(full_len, 0);
                        if !skip_reading_for_e2e_tests {
                            let result = self.spawner
                                .spawn_block_in_place(|| {
                                    self.handler
                                        .read_chunk(&chunk, &mut write_buf[preamble_len..])
                                });
                            if result.as_ref().is_err_and(|e| e.is::<RetiredUpload>()) {
                                continue;
                            }
                            result.with_context(|| format!("error reading chunk {chunk:?}"))?;
                        }

                        uploaded_add = Some(chunk.size);
                        full_len
                    }
                    WriterRequest::Disconnect(res) => {
                        trace!("disconnect requested, closing writer");
                        return res;
                    }
                };

                with_timeout(rwtimeout, write.send(&mut write_buf[..len]))
                    .await
                    .context("error writing the message to peer")?;

                if let Some(uploaded_add) = uploaded_add {
                    self.handler.on_uploaded_bytes(uploaded_add)
                }
            }

            // For type inference.
            #[allow(unreachable_code)]
            Ok::<_, anyhow::Error>(())
        };

        let reader = async move {
            loop {
                let message = read_buf
                    .read_message(&mut read, read_timeout, |packet| {
                        if supports_extended {
                            self.handler.on_holepunch(packet);
                        }
                    })
                    .await
                    .context("error reading message")?;
                *received_piece |= matches!(&message, Message::Piece(_));

                if let Message::Extended(ExtendedMessage::Handshake(h)) = &message {
                    // BEP 10 updates are additive. Renegotiating holepunch
                    // alone must not discard the PEX or metadata mapping.
                    {
                        let mut ids = remote_ids.write();
                        if let Some(id) = h.ut_pex() {
                            ids.ut_pex = (id != 0).then_some(id);
                        }
                        if let Some(id) = h.ut_metadata() {
                            ids.ut_metadata = (id != 0).then_some(id);
                        }
                    }
                    self.handler.on_extended_handshake(h)?;
                } else {
                    self.handler
                        .on_received_message(message)
                        .await
                        .context("error in handler.on_received_message()")?;
                }
            }

            // For type inference.
            #[allow(unreachable_code)]
            Ok::<_, anyhow::Error>(())
        };

        tokio::select! {
            r = reader => r,
            r = writer => r,
            r = self.handler.watch_playback(rwtimeout, read_timeout), if playback => r,
        }
    }
}
