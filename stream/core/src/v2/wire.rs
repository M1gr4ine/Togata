//! BitTorrent peer protocol with BEP 10/9 metadata and BEP 52 hash requests.
use super::{BLOCK, Layout, merkle::Window};
use crate::{
    Transfer,
    manifest::{self, Dictionary, Entry, Identity, dictionary, encoding_prefix},
};
use anyhow::{Context, Result, ensure};
use librqbit::{ByteBuf, Session, WireReader, WireSender, WireWriter, dht::Id20};
use librqbit_bencode::dyn_from_bytes;
use serde_json::json;
use std::{
    net::SocketAddr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    time::{timeout, timeout_at},
};

const PROTOCOL: &[u8; 20] = b"\x13BitTorrent protocol";
const METADATA: u8 = 1;
const PIPELINE: usize = 32;

pub(super) struct Peer {
    reader: WireReader,
    writer: WireSender<WireWriter>,
    transfer: Arc<Transfer>,
    session: Arc<Session>,
    pub address: SocketAddr,
    metadata: bool,
    delivered: bool,
    // Only a fully checked and published piece earns reconnect attempts.
    // Receiving a single block or completing the handshake is insufficient.
    pub(super) reconnects: Option<usize>,
    choked: bool,
    bitfield: Option<Vec<u8>>,
}

impl Drop for Peer {
    fn drop(&mut self) {
        if !self.metadata {
            let mut state = self.transfer.state.lock().unwrap();
            state["peers"] = json!(state["peers"].as_u64().unwrap_or(0).saturating_sub(1));
            if !self.delivered {
                state["handshakeNoData"] =
                    json!(state["handshakeNoData"].as_u64().unwrap_or(0) + 1);
            }
        }
    }
}

fn number(dict: &Dictionary<'_>, key: &'static [u8]) -> Result<usize> {
    let Some(Entry::Integer(value)) = dict.get(&ByteBuf(key)) else {
        anyhow::bail!("BT 扩展字段异常")
    };
    Ok(usize::try_from(*value)?)
}

fn integer(data: &[u8]) -> usize {
    u32::from_be_bytes(data[..4].try_into().unwrap()) as usize
}

impl Peer {
    pub async fn connect(
        transfer: Arc<Transfer>,
        session: Arc<Session>,
        address: SocketAddr,
        wire: Id20,
        peer_id: Id20,
        metadata: bool,
    ) -> Result<Self> {
        let event = |key: &str| {
            let mut state = transfer.state.lock().unwrap();
            let counts = if metadata {
                &mut state["metadataStats"]
            } else {
                &mut *state
            };
            counts[key] = json!(counts[key].as_u64().unwrap_or(0) + 1);
            if !metadata {
                if key == "tcpConnections" {
                    state["observedTcp"] = json!(true);
                }
                if key == "handshakes" {
                    state["observedHandshake"] = json!(true);
                }
            }
        };
        let mut hello = [0; 68];
        hello[..20].copy_from_slice(PROTOCOL);
        hello[25] = 0x10; // BEP 10
        hello[28..48].copy_from_slice(&wire.0);
        hello[48..].copy_from_slice(&peer_id.0);

        // The plain connection and optional negotiation share a single
        // deadline and quota. Only an EOF before the first reply is eligible.
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        let mut negotiate = false;
        let (reader, writer, extended) = loop {
            ensure!(
                !transfer.stop.is_cancelled()
                    && !transfer.quota.as_ref().is_some_and(|q| q.exhausted()),
                "BT 会话已结束"
            );
            // Session applies the shared byte quota before any buffering,
            // stream splitting or negotiation, for either transport.
            let (read, mut write, utp) =
                match timeout_at(deadline, session.connect_peer(address)).await {
                    Ok(result) => result?,
                    Err(error) => {
                        if negotiate {
                            event("handshakeTimeout");
                        }
                        return Err(error).context("BT 节点连接超时");
                    }
                };
            event(if utp {
                "utpConnections"
            } else {
                "tcpConnections"
            });
            let mut reply = [0; 68];
            let mut received = 0;
            let mut reading = false;
            let exchange = async {
                let (mut read, write) = if negotiate {
                    librqbit::negotiate_peer(read, write, &wire.0, &hello).await?
                } else {
                    write.write_all(&hello).await?;
                    (read, WireSender::plain(write))
                };
                reading = true;
                while received < reply.len() {
                    let n = read.read(&mut reply[received..]).await?;
                    if n == 0 {
                        return Err(std::io::Error::from(std::io::ErrorKind::UnexpectedEof).into());
                    }
                    received += n;
                }
                Ok::<_, anyhow::Error>((read, write))
            };
            let result = timeout_at(deadline, exchange).await;
            match result {
                Err(error) => {
                    event("handshakeTimeout");
                    return Err(error).context("BT 节点握手超时");
                }
                Ok(Err(error)) => {
                    let closed = error.downcast_ref::<std::io::Error>().is_some_and(|err| {
                        matches!(
                            err.kind(),
                            std::io::ErrorKind::UnexpectedEof
                                | std::io::ErrorKind::ConnectionReset
                                | std::io::ErrorKind::ConnectionAborted
                        )
                    });
                    if reading && closed && received == 0 {
                        event("handshakeEof");
                        if !negotiate
                            && tokio::time::Instant::now() < deadline
                            && !transfer.stop.is_cancelled()
                            && !transfer.quota.as_ref().is_some_and(|q| q.exhausted())
                        {
                            event("negotiationAttempts");
                            negotiate = true;
                            continue;
                        }
                    } else if reading && received > 0 {
                        event("handshakePartial");
                    } else {
                        event("handshakeRejected");
                    }
                    if received == 0 && closed {
                        return Err(error.context("BT 节点握手中断"));
                    }
                    anyhow::bail!("BT 节点握手中断");
                }
                Ok(Ok((read, write))) => {
                    if &reply[..20] != PROTOCOL
                        || reply[28..48] != wire.0
                        || reply[48..] == peer_id.0
                    {
                        event("handshakeRejected");
                        anyhow::bail!("BT 节点握手校验失败");
                    }
                    event("handshakes");
                    if negotiate {
                        event("negotiatedHandshakes");
                    }
                    break (read, write, reply[25] & 0x10 != 0);
                }
            }
        };
        ensure!(!metadata || extended, "节点不支持清单扩展");
        if !metadata {
            let mut state = transfer.state.lock().unwrap();
            state["peers"] = json!(state["peers"].as_u64().unwrap_or(0) + 1);
        }
        let mut peer = Self {
            reader,
            writer,
            transfer,
            session,
            address,
            metadata,
            delivered: false,
            reconnects: None,
            choked: true,
            bitfield: None,
        };
        if extended {
            peer.write(b"\x14\x00d1:md11:ut_metadatai1eee").await?;
        }
        if !metadata {
            peer.write(&[2]).await?;
        }
        Ok(peer)
    }

    async fn write(&mut self, bytes: &[u8]) -> Result<()> {
        let n = u32::try_from(bytes.len())?;
        self.session
            .ratelimits
            .prepare_for_upload((n + 4).try_into()?)
            .await?;
        let mut frame = Vec::with_capacity(4 + bytes.len());
        frame.extend_from_slice(&n.to_be_bytes());
        frame.extend_from_slice(bytes);
        self.writer.send(&mut frame).await?;
        Ok(())
    }

    async fn frame(&mut self) -> Result<Vec<u8>> {
        loop {
            let len = timeout(Duration::from_secs(12), self.reader.read_u32()).await??;
            if len == 0 {
                continue;
            }
            ensure!(len <= 1 << 20, "BT 消息超出限制");
            self.session
                .ratelimits
                .prepare_for_download(len.try_into()?)
                .await?;
            let mut msg = vec![0; len as usize];
            timeout(Duration::from_secs(12), self.reader.read_exact(&mut msg)).await??;
            match msg[0] {
                0 => self.choked = true,
                1 => self.choked = false,
                4 if msg.len() == 5 => {
                    let i = integer(&msg[1..]);
                    if let Some(b) = self.bitfield.as_mut().and_then(|bits| bits.get_mut(i / 8)) {
                        *b |= 0x80 >> (i % 8);
                    }
                }
                5 => self.bitfield = Some(msg[1..].to_vec()),
                _ => (),
            }
            return Ok(msg);
        }
    }

    pub async fn metadata(&mut self, expected: Identity) -> Result<Vec<u8>> {
        let (id, size) = loop {
            let msg = self.frame().await?;
            if !msg.starts_with(&[20, 0]) {
                continue;
            }
            manifest::validate_encoding(&msg[2..])?;
            let handshake = dyn_from_bytes::<ByteBuf>(&msg[2..])?;
            let handshake = dictionary(&handshake)?;
            let map = dictionary(
                handshake
                    .get(&ByteBuf(b"m"))
                    .context("节点不支持 BT 清单")?,
            )?;
            let id = u8::try_from(number(map, b"ut_metadata")?)?;
            let size = number(handshake, b"metadata_size")?;
            ensure!(
                id != 0 && (1..=manifest::MAX_METADATA - 8).contains(&size),
                "BT 清单大小异常"
            );
            break (id, size);
        };
        let mut data = vec![0; size];
        let count = size.div_ceil(BLOCK);
        let mut present = vec![false; count];
        let mut sent = 0;
        for done in 0..count {
            while sent < count.min(done + 8) {
                let mut msg = vec![20, id];
                msg.extend_from_slice(format!("d8:msg_typei0e5:piecei{sent}ee").as_bytes());
                self.write(&msg).await?;
                sent += 1;
            }
            loop {
                let msg = self.frame().await?;
                if !msg.starts_with(&[20, METADATA]) {
                    continue;
                }
                let (header, _) = encoding_prefix(&msg[2..], false)?;
                let fields = dyn_from_bytes::<ByteBuf>(&msg[2..2 + header])?;
                let fields = dictionary(&fields)?;
                let index = number(fields, b"piece")?;
                let kind = number(fields, b"msg_type")?;
                if kind == 0 {
                    continue;
                }
                ensure!(
                    kind == 1
                        && index < sent
                        && !present[index]
                        && number(fields, b"total_size")? == size,
                    "BT 清单分块不匹配"
                );
                let start = index * BLOCK;
                let end = size.min(start + BLOCK);
                let payload = &msg[2 + header..];
                ensure!(payload.len() == end - start, "BT 清单分块大小不符");
                data[start..end].copy_from_slice(payload);
                present[index] = true;
                break;
            }
        }
        ensure!(expected.matches(&data), "BT 清单与磁力链接不一致");
        ensure!(data.first() == Some(&b'd'), "BT 清单格式异常");
        manifest::validate_encoding(&data)?;
        self.delivered = true;
        Ok([b"d4:info".as_slice(), &data, b"e"].concat())
    }

    pub(super) fn may_supply(&self, layout: &Layout, index: u32) -> bool {
        let piece = layout.first + index;
        self.bitfield.as_ref().is_none_or(|bits| {
            bits.len() == layout.total.div_ceil(8) as usize
                && bits[(piece / 8) as usize] & (0x80 >> (piece % 8)) != 0
        })
    }

    pub async fn download(
        &mut self,
        layout: Arc<Layout>,
        window: &Mutex<Window>,
        index: u32,
        received: &AtomicBool,
    ) -> Result<Vec<u8>> {
        let piece = layout.first + index;
        // Copy the authenticated hash before yielding. Another socket may
        // replace this proof window while we receive the actual blocks.
        let known = window.lock().unwrap().known(&layout, index);
        let expected = if let Some(hash) = known {
            hash
        } else {
            let mut msg = vec![21];
            msg.extend_from_slice(&Window::request(&layout, index));
            self.write(&msg).await?;
            loop {
                let response = self.frame().await?;
                match response[0] {
                    22 => {
                        let mut proof = window.lock().unwrap();
                        proof.accept(&layout, index, &response[1..])?;
                        break proof.known(&layout, index).context("缺少 V2 哈希证明")?;
                    }
                    23 => anyhow::bail!("节点拒绝 V2 哈希请求"),
                    _ => {}
                }
            }
        };
        while self.choked {
            self.frame().await?;
        }
        ensure!(self.may_supply(&layout, index), "节点缺少所需分片");
        let size = layout.size(index);
        let mut data = vec![0; size];
        let count = size.div_ceil(BLOCK);
        let mut present = vec![false; count];
        let mut sent = 0;
        for done in 0..count {
            while sent < count.min(done + PIPELINE) {
                let offset = sent * BLOCK;
                let mut request = [6; 13];
                request[1..5].copy_from_slice(&piece.to_be_bytes());
                request[5..9].copy_from_slice(&(offset as u32).to_be_bytes());
                request[9..].copy_from_slice(&((size - offset).min(BLOCK) as u32).to_be_bytes());
                self.write(&request).await?;
                sent += 1;
            }
            loop {
                let frame = self.frame().await?;
                if frame == [0] {
                    // A valid choke is temporary. A malformed frame, wrong
                    // piece, invalid handshake or failed proof never is.
                    return Err(std::io::Error::from(std::io::ErrorKind::Interrupted))
                        .context("节点暂停分片传输");
                }
                ensure!(!self.choked && frame[0] != 16, "节点中断分片传输");
                if frame[0] != 7 {
                    continue;
                }
                ensure!(
                    frame.len() > 9 && integer(&frame[1..]) == piece as usize,
                    "V2 分片序号不符"
                );
                let offset = integer(&frame[5..]);
                let block = offset / BLOCK;
                ensure!(
                    offset % BLOCK == 0
                        && block < sent
                        && !present[block]
                        && frame.len() - 9 == (size - offset).min(BLOCK),
                    "V2 数据块与请求不符"
                );
                data[offset..offset + frame.len() - 9].copy_from_slice(&frame[9..]);
                present[block] = true;
                if done == 0 {
                    received.store(true, Ordering::Relaxed);
                }
                self.delivered = true;
                let mut state = self.transfer.state.lock().unwrap();
                let payload = state["payload"].as_u64().unwrap_or(0) + (frame.len() - 9) as u64;
                state["payload"] = json!(payload);
                state["received"] = json!(payload);
                break;
            }
        }
        // Large pieces must not stall the shared runtime or its cancellation
        // and quota watchers while hashing.
        tokio::task::spawn_blocking(move || {
            layout.verify(index, &data, expected)?;
            Ok(data)
        })
        .await?
    }
}
