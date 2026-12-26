//! Live BEP 55 wiring. Never add a peer from a connect message. A PEX
//! hint can select a relay but cannot authorize the target address.
mod policy;
#[cfg(test)]
mod tests;
pub(crate) use policy::{Dial, Swarm};

use super::super::{PeerHandler, PeerState, PeerTx, TorrentStateLive};
use crate::peer_connection::{
    holepunch::{Kind, Packet, NAME},
    WriterRequest,
};
use buffers::ByteBuf;
use peer_binary_protocol::extended::{handshake::ExtendedHandshake, ut_pex::UtPex};
use std::{net::SocketAddr, time::Instant};

impl TorrentStateLive {
    fn punch_allowed(&self, addr: SocketAddr) -> bool {
        let connector = &self.shared.connector;
        connector.enable_holepunch
            && connector.quota.is_none()
            && connector.proxy_config.is_none()
            && !self.metadata.info.private
            && !self.cancellation_token.is_cancelled()
            && !connector.stop.is_cancelled()
            && addr.port() != 0
            && !matches!(addr, SocketAddr::V6(a) if a.scope_id() != 0 || a.ip().to_ipv4_mapped().is_some())
            && connector
                .peer_allowed
                .is_some_and(|allowed| allowed(addr.ip()))
            && self
                .shared
                .session
                .upgrade()
                .is_some_and(|s| !s.blocklist.is_blocked(addr.ip()))
            && connector.utp_available(addr)
    }

    fn request_from_relay(&self, addr: SocketAddr) {
        if !self.punch_allowed(addr)
            || !self
                .peers
                .with_peer(addr, |p| {
                    p.discovered && !p.rejected && matches!(p.get_state(), PeerState::Dead)
                })
                .unwrap_or(false)
        {
            return;
        }
        let relay = self.peers.holepunch.lock().request(addr, Instant::now());
        let Some(relay) = relay else { return };
        if !self.punch_allowed(relay) {
            return;
        }
        if let Some(Some(tx)) = self
            .peers
            .with_live(relay, |p| p.holepunch_id.map(|_| p.tx.clone()))
        {
            send(&tx, Kind::Rendezvous, addr);
        }
    }
}

fn send(tx: &PeerTx, kind: Kind, addr: SocketAddr) {
    let _ = tx.send(WriterRequest::Holepunch(Packet { kind, addr }));
}

impl PeerHandler {
    pub(crate) fn punch_allowed(&self, addr: SocketAddr) -> bool {
        self.state.punch_allowed(addr)
    }

    pub(crate) fn negotiated_holepunch(&self) -> Option<u8> {
        if !self.punch_allowed(self.addr) {
            return None;
        }
        self.state
            .peers
            .with_live(self.addr, |p| {
                p.holepunch_id.filter(|_| p.tx.same_channel(&self.tx))
            })
            .flatten()
    }

    pub(crate) fn negotiate_holepunch(&self, hs: &ExtendedHandshake<ByteBuf>) {
        if !self.punch_allowed(self.addr) {
            return;
        }
        let peers = &self.state.peers;
        peers.with_live_mut(self.addr, "negotiate_holepunch", |p| {
            // BEP 10 updates are additive. Zero withdraws support. A
            // colliding mapping is ambiguous and therefore unusable.
            let id = hs.m.get(NAME).copied().or(p.holepunch_id);
            p.holepunch_id =
                id.filter(|&id| id != 0 && !hs.m.iter().any(|(key, v)| key.0 != NAME && *v == id));
        });
        if self.negotiated_holepunch().is_none() {
            peers.holepunch.lock().forget_relay(self.addr);
        }
    }

    pub(crate) fn remember_pex<B: AsRef<[u8]>>(&self, msg: &UtPex<B>) {
        if self.negotiated_holepunch().is_none() {
            return;
        }
        let control = &self.state.peers.holepunch;
        let now = Instant::now();
        let via_utp = self.locked.read().via_utp;
        for peer in msg.added_peers().take(50) {
            // PEX flags are optional. A flagless advertisement (including
            // librqbit 8's) only qualifies as a hint, never as permission.
            if (peer.flags == 0 || peer.flags & 0x08 != 0) && self.valid_target(peer.addr) {
                control.lock().hint(self.addr, peer.addr, via_utp, now);
                // A PEX hint may arrive after the direct attempt failed.
                self.state.request_from_relay(peer.addr);
            }
        }
        for peer in msg.dropped_peers().take(50) {
            control.lock().withdraw(self.addr, peer.addr);
        }
    }

    fn valid_target(&self, addr: SocketAddr) -> bool {
        addr.ip() != self.addr.ip()
            && addr.is_ipv4() == self.addr.is_ipv4()
            && self.punch_allowed(addr)
    }

    pub(crate) fn request_rendezvous(&self) {
        self.state.request_from_relay(self.addr);
    }

    pub(crate) fn receive_holepunch(&self, packet: Packet) {
        if self.negotiated_holepunch().is_none() {
            return;
        }
        let peers = &self.state.peers;
        let addr = packet.addr;
        let now = Instant::now();
        match packet.kind {
            Kind::Rendezvous => {
                if !peers.holepunch.lock().forward(self.addr, addr, now) {
                    return;
                }
                // Relay only between two established connections in this
                // torrent. Use the observed endpoints, never a claimed IP.
                let result = if addr == self.addr {
                    Err(4)
                } else if !self.valid_target(addr) {
                    Err(1)
                } else {
                    peers
                        .with_live(addr, |p| p.holepunch_id.map(|_| p.tx.clone()))
                        .ok_or(2)
                        .and_then(|tx| tx.ok_or(3))
                };
                match result {
                    Ok(tx) => {
                        send(&tx, Kind::Connect, self.addr);
                        send(&self.tx, Kind::Connect, addr);
                    }
                    Err(code) => send(&self.tx, Kind::Error(code), addr),
                }
            }
            Kind::Error(_) => peers.holepunch.lock().reject(self.addr, addr),
            Kind::Connect => {
                if !self.valid_target(addr) || self.state.is_finished_and_no_active_streams() {
                    return;
                }
                // Claim the existing queue slot or supersede a failed
                // connection's backoff. Never create a second active dial.
                let requeue = peers.with_peer_mut(addr, "schedule_holepunch", |p| {
                    if !p.discovered
                        || p.rejected
                        || p.punch.is_some()
                        || !matches!(p.get_state(), PeerState::Queued | PeerState::Dead)
                    {
                        return false;
                    }
                    let Some(dial) = peers.holepunch.lock().dial(self.addr, addr, now) else {
                        return false;
                    };
                    p.punch = Some(dial);
                    if matches!(p.get_state(), PeerState::Dead) {
                        p.set_state(PeerState::Queued, peers);
                        return true;
                    }
                    false
                });
                if requeue == Some(true) {
                    let _ = self.state.peer_queue_tx.send(addr);
                }
            }
        }
    }

    pub(crate) fn take_punch_dial(&self) -> Option<bool> {
        if !self.punch_allowed(self.addr) {
            return None;
        }
        self.state
            .peers
            .with_peer_mut(self.addr, "take_holepunch", |p| {
                let dial = p.punch.take()?;
                (dial.expires > Instant::now()).then_some(dial.prefer_incoming)
            })
            .flatten()
    }
}
