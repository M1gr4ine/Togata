//! Ephemeral, per-torrent BEP 55 state. Endpoint permission and peer
//! membership are checked separately against the live torrent.
use std::{
    collections::VecDeque,
    net::SocketAddr,
    time::{Duration, Instant},
};

const WINDOW: Duration = Duration::from_secs(60);
const HINT_TTL: Duration = Duration::from_secs(180);
const REPLY_TTL: Duration = Duration::from_secs(10);
const MAX_HINTS: usize = 256;

#[derive(Debug)]
pub(crate) struct Dial {
    pub prefer_incoming: bool,
    pub expires: Instant,
}

struct Pair {
    relay: SocketAddr,
    target: SocketAddr,
    at: Instant,
}

#[derive(Default)]
struct Budget(VecDeque<Pair>);

impl Budget {
    // Different ports on one host share a budget. All limits are per
    // torrent, so even a stream of changing origins cannot grow the queue.
    fn admit(&mut self, relay: SocketAddr, target: SocketAddr, now: Instant) -> bool {
        while self
            .0
            .front()
            .is_some_and(|p| now.duration_since(p.at) >= WINDOW)
        {
            self.0.pop_front();
        }
        if self.0.len() >= 16
            || self.0.iter().filter(|p| p.relay.ip() == relay.ip()).count() >= 4
            || self.0.iter().any(|p| p.target.ip() == target.ip())
        {
            return false;
        }
        self.0.push_back(Pair {
            relay,
            target,
            at: now,
        });
        true
    }
}

#[derive(Default)]
pub(crate) struct Swarm {
    hints: VecDeque<(Pair, bool)>,
    requests: Budget,
    forwarding: Budget,
    dials: Budget,
    // Consuming or rejecting a reply must not clear its cooldown.
    pending: Vec<Pair>,
}

impl Swarm {
    pub(super) fn hint(
        &mut self,
        relay: SocketAddr,
        target: SocketAddr,
        via_utp: bool,
        now: Instant,
    ) {
        self.hints
            .retain(|(p, _)| p.relay != relay || p.target != target);
        if self.hints.len() == MAX_HINTS {
            self.hints.pop_front();
        }
        self.hints.push_back((
            Pair {
                relay,
                target,
                at: now,
            },
            via_utp,
        ));
    }

    pub(super) fn withdraw(&mut self, relay: SocketAddr, target: SocketAddr) {
        self.hints
            .retain(|(p, _)| p.relay != relay || p.target != target);
        self.reject(relay, target);
    }

    pub(crate) fn forget_relay(&mut self, relay: SocketAddr) {
        self.hints.retain(|(p, _)| p.relay != relay);
        self.pending.retain(|p| p.relay != relay);
    }

    pub(super) fn request(&mut self, target: SocketAddr, now: Instant) -> Option<SocketAddr> {
        // Prefer a relay that has observed the actual UDP endpoint. TCP
        // source ports need not coincide with the local uTP mapping.
        let (hint, _) = self
            .hints
            .iter()
            .rev()
            .filter(|(p, _)| p.target == target && now.duration_since(p.at) < HINT_TTL)
            .min_by_key(|(_, via_utp)| !via_utp)?;
        let relay = hint.relay;
        if !self.requests.admit(relay, target, now) {
            return None;
        }
        self.pending
            .retain(|p| now.duration_since(p.at) < REPLY_TTL);
        self.pending.push(Pair {
            relay,
            target,
            at: now,
        });
        Some(relay)
    }

    pub(super) fn forward(&mut self, from: SocketAddr, to: SocketAddr, now: Instant) -> bool {
        self.forwarding.admit(from, to, now)
    }

    pub(super) fn reject(&mut self, relay: SocketAddr, target: SocketAddr) {
        self.pending
            .retain(|p| p.relay != relay || p.target != target);
    }

    pub(super) fn dial(
        &mut self,
        relay: SocketAddr,
        target: SocketAddr,
        now: Instant,
    ) -> Option<Dial> {
        // An outstanding request binds the response to the exact relay,
        // target and time window. A late or failed reply cannot be replayed
        // as a fresh, unsolicited introduction.
        let requested = self
            .requests
            .0
            .iter()
            .any(|p| p.target == target && now.duration_since(p.at) < WINDOW);
        if requested
            && !self.pending.iter().any(|p| {
                p.relay == relay && p.target == target && now.duration_since(p.at) < REPLY_TTL
            })
        {
            return None;
        }
        if !self.dials.admit(relay, target, now) {
            return None;
        }
        self.reject(relay, target);
        Some(Dial {
            prefer_incoming: !requested,
            expires: now + REPLY_TTL,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn addr(last: u8) -> SocketAddr {
        ([192, 0, 2, last], 6881).into()
    }

    #[test]
    fn exact_relay_and_target_bind_the_reply_once() {
        let t = Instant::now();
        let mut swarm = Swarm::default();
        assert_eq!(swarm.request(addr(2), t), None);
        swarm.hint(addr(1), addr(2), true, t);
        swarm.hint(addr(3), addr(2), false, t);
        assert_eq!(swarm.request(addr(2), t), Some(addr(1)));
        swarm.hint(addr(1), addr(2), true, t);
        assert_eq!(swarm.request(addr(2), t), None);
        assert!(swarm.dial(addr(3), addr(2), t).is_none());
        let dial = swarm.dial(addr(1), addr(2), t).unwrap();
        assert!(!dial.prefer_incoming);
        assert_eq!(dial.expires, t + REPLY_TTL);
        assert!(swarm.dial(addr(1), addr(2), t).is_none());
        let mut other = Swarm::default();
        assert!(other.dial(addr(1), addr(2), t).unwrap().prefer_incoming);
    }

    #[test]
    fn stale_rejected_and_disconnected_introductions_cannot_be_replayed() {
        let t = Instant::now();
        let mut swarm = Swarm::default();
        for i in 2..=5 {
            swarm.hint(addr(1), addr(i), false, t);
            assert_eq!(swarm.request(addr(i), t), Some(addr(1)));
        }
        swarm.reject(addr(1), addr(2));
        swarm.withdraw(addr(1), addr(3));
        assert!(swarm.dial(addr(1), addr(2), t).is_none());
        assert!(swarm.dial(addr(1), addr(3), t).is_none());
        assert!(swarm.dial(addr(1), addr(4), t + REPLY_TTL).is_none());
        swarm.forget_relay(addr(1));
        assert!(swarm.dial(addr(1), addr(5), t + REPLY_TTL).is_none());
        assert_eq!(swarm.request(addr(5), t + WINDOW), None);
        swarm.hint(addr(1), addr(5), false, t);
        assert_eq!(swarm.request(addr(5), t + HINT_TTL), None);
    }

    #[test]
    fn per_ip_and_global_bounds_hold_across_ports_and_expire() {
        let mut swarm = Swarm::default();
        let t = Instant::now();
        for i in 0..16 {
            let source = addr(i / 4 + 1);
            let target = addr(64 + i);
            assert!(swarm.forward(source, target, t));
            let mut duplicate = target;
            duplicate.set_port(6882);
            assert!(!swarm.forward(addr(7), duplicate, t));
            if i == 3 {
                let mut other_port = source;
                other_port.set_port(6882);
                assert!(!swarm.forward(other_port, addr(90), t));
            }
        }
        assert!(!swarm.forward(addr(9), addr(90), t));
        assert!(swarm.forward(addr(1), addr(64), t + WINDOW));
        for port in 1..=1000 {
            let mut target = addr(64);
            target.set_port(port);
            swarm.hint(addr(1), target, false, t);
        }
        assert_eq!(swarm.hints.len(), MAX_HINTS);
    }
}
