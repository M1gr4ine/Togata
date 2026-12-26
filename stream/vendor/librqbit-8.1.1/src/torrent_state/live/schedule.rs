//! Playback scheduling policy. All rates are bytes per second. Keep clocks
//! explicit so the policy can be tested without sleeps or network access.
use std::time::{Duration, Instant};

const MIB: u64 = 1024 * 1024;
const IDLE: Duration = Duration::from_secs(5);
const SAMPLE: Duration = Duration::from_millis(500);

// A local proxy may complete the transport connection almost immediately.
// The BitTorrent handshake includes a real response from the remote peer.
pub(crate) fn response_delay(connect_ms: u64, handshake_ms: u64) -> u64 {
    connect_ms.max(handshake_ms.saturating_mul(3) / 2)
}

// 16 KiB requests. The matching late-cancel history must cover a whole
// window even if the player jumps just as a high-latency batch arrives.
pub(crate) const MAX_REQUESTS: usize = 256;

#[derive(Default)]
pub(crate) struct Rate {
    start: Option<Instant>,
    bytes: u64,
    smoothed: u64,
}

impl Rate {
    // A large first piece already contains many blocks. Use its delivery
    // rate immediately after verification, without charging the initial
    // round trip a second time. Bound an unusually bursty first sample.
    pub(crate) fn first_piece(&mut self, bytes: u64, elapsed: Duration) {
        if bytes >= MIB / 4 && elapsed < IDLE {
            let delivered = bytes.saturating_sub(16 * 1024);
            self.smoothed = (delivered.saturating_mul(1000) / (elapsed.as_millis() as u64).max(60))
                .min(2 * MIB);
        }
    }

    pub(crate) fn add(&mut self, now: Instant, bytes: u64) {
        let elapsed = now.saturating_duration_since(*self.start.get_or_insert(now));
        if elapsed >= IDLE {
            // A paused player or an old transfer is not a current sample.
            *self = Self {
                start: Some(now),
                bytes,
                smoothed: 0,
            };
            return;
        }
        self.bytes = self.bytes.saturating_add(bytes);
        if elapsed >= SAMPLE {
            let sample = self.bytes.saturating_mul(1000) / elapsed.as_millis() as u64;
            self.smoothed = if self.smoothed == 0 {
                sample
            } else {
                (3 * self.smoothed + sample) / 4
            };
            self.start = Some(now);
            self.bytes = 0;
        }
    }

    pub(crate) fn current(&self, now: Instant) -> u64 {
        match self.start {
            Some(t) if now.saturating_duration_since(t) < IDLE => self.smoothed,
            _ => 0,
        }
    }

    // A new peer can finish its entire batch before the first sample. Do
    // not let an otherwise idle requester sleep past that measurement.
    pub(crate) fn first_sample_in(&self, now: Instant) -> Option<Duration> {
        if self.smoothed != 0 || self.bytes == 0 {
            return None;
        }
        Some(SAMPLE.saturating_sub(now.saturating_duration_since(self.start?)))
    }
}

pub(crate) fn lookahead(read: u64, verified: u64, piece: u64, probe: bool) -> u64 {
    if probe {
        // The transport's shared hard quota remains authoritative. Do not
        // spend the rest of it on distant data before the decoder seeks.
        return 2 * MIB;
    }
    let target = if read == 0 {
        // A cold cursor has no demand sample yet. Leave enough parallel work
        // for a large swarm, including while the reader waits on a hole.
        (32 * MIB).max(verified.saturating_mul(3)).min(64 * MIB)
    } else {
        // Keep a larger cushion when verified supply barely covers demand.
        let seconds = if verified == 0 || verified < read.saturating_mul(2) {
            16
        } else {
            8
        };
        // A slow read sample can itself be caused by a hole. Don't idle
        // the other suppliers while the decoder is waiting for that piece.
        let runway = verified.saturating_mul(2).min(48 * MIB);
        read.saturating_mul(seconds)
            .max(runway)
            .clamp(4 * MIB, 96 * MIB)
    };
    target.max(2 * piece)
}

pub(crate) struct Peer {
    pub verified: u64,
    pub queued_bytes: u64,
    pub setbacks: u32,
    pub latency_ms: Option<u64>,
}

impl Peer {
    // Grow only after verified delivery on a connection whose first reply
    // actually incurred latency. No extra requests on probes or on peers
    // that advertised a smaller BEP 10 queue (reqq).
    pub(crate) fn request_window(&self, first_ms: u64, reqq: Option<u32>, probe: bool) -> usize {
        if probe || self.setbacks > 0 || first_ms < 65 || self.verified < 4 * MIB {
            return 128;
        }
        let target = if first_ms >= 100 && self.verified >= 8 * MIB {
            MAX_REQUESTS
        } else {
            192
        };
        target.min(reqq.unwrap_or(u32::MAX) as usize).max(128)
    }

    // Soft limit for admitting another whole piece. A large piece can still
    // use the entire hard request window, including on the very first read.
    pub(crate) fn can_prefetch(&self, peers: u32) -> bool {
        // Never bootstrap a high-RTT connection from a half-empty pipe.
        // With no alternative suppliers, keep all 128 request slots usable.
        if peers <= 2 {
            return true;
        }
        // Keep cold peers from claiming several seconds of adjacent small
        // pieces. Refill continuously, with ~250 ms of verified work per
        // supplier, but keep a full pipe for high-bandwidth connections.
        let ceiling = if self.verified == 0 && self.latency_ms.is_some() {
            // One foreground piece followed by more distant work. Don't
            // make a remote supplier wait another RTT after its first block.
            if self.latency_ms == Some(0) {
                MIB / 2
            } else {
                MIB
            }
        } else if self.verified == 0 {
            128 * 1024
        } else if self.verified >= 4 * MIB {
            4 * MIB
        } else if let Some(ms) = self.latency_ms.filter(|_| self.verified >= MIB / 2) {
            // A ~250 ms budget can starve a fast peer on a 200+ ms
            // link. Cover two round trips plus refill jitter, only for
            // verified suppliers of larger pieces in a playback swarm.
            let horizon = (2 * ms.min(350) + 150).max(500);
            (self.verified * horizon / 1000).clamp(MIB / 2, 4 * MIB)
        } else {
            (self.verified / 4).max(96 * 1024)
        };
        let budget = ceiling >> self.setbacks.min(2);
        self.queued_bytes < budget
    }

    pub(crate) fn proven(&self) -> bool {
        self.verified >= MIB / 4
            && self.setbacks == 0
            && self.queued_bytes <= (self.verified / 3).max(MIB)
    }

    // Return zero only when a handoff is due. A poorly performing replacement
    // gets less priority, but is still allowed to rescue a truly stuck read.
    pub(crate) fn takeover_delay(
        &self,
        stalled: Duration,
        age: Duration,
        received: u64,
        size: u64,
        connect_ms: u64,
        probe: bool,
    ) -> Duration {
        let penalty = if self.setbacks > 0 || (self.queued_bytes > MIB && !self.proven()) {
            400
        } else {
            0
        };
        let grace = if probe || received > 0 {
            (900 + penalty + connect_ms.min(500) * 2).min(1500)
        } else {
            let base = if self.proven() { 140 } else { 175 };
            base + penalty + connect_ms.min(400)
        };
        let wait = Duration::from_millis(grace).saturating_sub(stalled);
        if wait.is_zero()
            || probe
            || self.verified == 0
            || self.setbacks > 0
            || received == 0
            || received >= size / 2
        {
            return wait;
        }
        // A trickling peer may never time out. Only discard partial progress
        // if a measured replacement can redo the whole piece and its queue
        // in less than half the predicted remaining time.
        let earliest = Duration::from_millis(600);
        if age < earliest {
            return wait.min(earliest - age);
        }
        let remaining_ms =
            age.as_millis().saturating_mul((size - received) as u128) / received as u128;
        let redo_ms = (size + self.queued_bytes) as u128 * 1000 / self.verified as u128 + 200;
        if remaining_ms > 2 * redo_ms + 500 {
            Duration::ZERO
        } else {
            wait
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sampling_ignores_bursts_and_expires_after_pause() {
        let t = Instant::now();
        let mut rate = Rate::default();
        rate.add(t, MIB / 2);
        assert_eq!(rate.current(t), 0);
        assert_eq!(rate.first_sample_in(t), Some(SAMPLE));
        rate.add(t + Duration::from_millis(500), MIB / 2);
        assert_eq!(rate.first_sample_in(t + SAMPLE), None);
        assert_eq!(rate.current(t + Duration::from_secs(1)), 2 * MIB);
        rate.add(t + Duration::from_millis(1500), 6 * MIB);
        assert_eq!(rate.current(t + Duration::from_secs(2)), 3 * MIB);
        let resumed = t + Duration::from_secs(12);
        assert_eq!(rate.current(resumed), 0);
        rate.add(resumed, 8192);
        assert_eq!(rate.current(resumed), 0);
    }

    #[test]
    fn remote_handshake_protects_a_healthy_first_supplier() {
        let mut peer = Peer {
            verified: 0,
            queued_bytes: MIB / 4,
            setbacks: 0,
            latency_ms: Some(0),
        };
        let ms = Duration::from_millis;
        assert!(peer.can_prefetch(12));
        let wait = |age, handshake| {
            peer.takeover_delay(
                ms(age),
                ms(age),
                0,
                MIB / 4,
                response_delay(2, handshake),
                false,
            )
        };
        assert!(wait(225, 4).is_zero());
        assert!(!wait(420, 300).is_zero());
        assert!(wait(650, 300).is_zero());
        peer.queued_bytes = MIB / 2;
        assert!(!peer.can_prefetch(12));
        peer.latency_ms = Some(200);
        assert!(peer.can_prefetch(12));
        peer.queued_bytes = MIB;
        assert!(!peer.can_prefetch(12));
    }

    #[test]
    fn large_verified_pieces_fill_a_long_link_before_the_first_tick() {
        let now = Instant::now();
        let mut rate = Rate::default();
        rate.add(now, 0);
        rate.add(now + Duration::from_millis(310), MIB / 4);
        rate.first_piece(MIB / 4, Duration::from_millis(110));
        let mut peer = Peer {
            verified: rate.current(now + Duration::from_millis(310)),
            queued_bytes: MIB,
            setbacks: 0,
            latency_ms: Some(200),
        };
        assert_eq!(peer.verified, 2 * MIB);
        assert!(peer.can_prefetch(12));
        peer.queued_bytes = 2 * MIB;
        assert!(!peer.can_prefetch(12));
        peer.queued_bytes = MIB;
        peer.latency_ms = None;
        assert!(!peer.can_prefetch(12));
        let mut small = Rate::default();
        small.add(now, 0);
        small.first_piece(64 * 1024, Duration::from_millis(1));
        assert_eq!(small.current(now), 0);
    }

    #[test]
    fn adaptive_window_is_bounded_and_probe_has_no_speed_bonus() {
        assert_eq!(lookahead(0, 0, MIB, false), 32 * MIB);
        assert_eq!(lookahead(1, 20 * MIB, MIB, false), 40 * MIB);
        assert_eq!(lookahead(0, 20 * MIB, MIB, false), 60 * MIB);
        assert_eq!(lookahead(1, 1, MIB, false), 4 * MIB);
        assert_eq!(lookahead(MIB, 4 * MIB, MIB, false), 8 * MIB);
        assert_eq!(lookahead(MIB, MIB, MIB, false), 16 * MIB);
        assert_eq!(lookahead(9 * MIB, MIB, MIB, false), 96 * MIB);
        assert_eq!(lookahead(1, 1, 64 * MIB, false), 128 * MIB);
        assert_eq!(lookahead(9 * MIB, MIB, 64 * MIB, true), 2 * MIB);
    }

    #[test]
    fn high_latency_growth_needs_verified_data_and_respects_the_peer() {
        let mut peer = Peer {
            verified: 0,
            queued_bytes: 0,
            setbacks: 0,
            latency_ms: None,
        };
        assert_eq!(peer.request_window(140, None, false), 128);
        peer.verified = 6 * MIB;
        assert_eq!(peer.request_window(140, None, false), 192);
        peer.verified = 11 * MIB;
        assert_eq!(peer.request_window(140, None, false), 256);
        assert_eq!(peer.request_window(140, Some(150), false), 150);
        assert_eq!(peer.request_window(140, Some(128), false), 128);
        assert_eq!(peer.request_window(140, None, true), 128);
        assert_eq!(peer.request_window(30, None, false), 128);
        peer.setbacks = 1;
        assert_eq!(peer.request_window(140, None, false), 128);
    }

    #[test]
    fn queue_pressure_and_setbacks_reduce_extra_claims() {
        let mut peer = Peer {
            verified: 0,
            queued_bytes: 64 * 1024,
            setbacks: 0,
            latency_ms: None,
        };
        assert!(peer.can_prefetch(30));
        peer.queued_bytes = 128 * 1024;
        assert!(!peer.can_prefetch(30));
        assert!(!peer.proven());
        peer.verified = MIB / 4;
        assert!(!peer.can_prefetch(30));
        assert!(peer.can_prefetch(1));
        peer.queued_bytes = 384 * 1024;
        peer.verified = 2 * MIB;
        assert!(peer.can_prefetch(30));
        assert!(peer.proven());
        peer.setbacks = 1;
        assert!(!peer.can_prefetch(30));
        assert!(peer.can_prefetch(2));
        peer.queued_bytes = 0;
        assert!(peer.can_prefetch(30));
        peer.setbacks = 0;
        peer.verified = 5 * MIB;
        peer.queued_bytes = 2 * MIB;
        assert!(peer.can_prefetch(30));
    }

    #[test]
    fn stalled_head_is_bounded_even_for_new_and_high_latency_peers() {
        let peer = Peer {
            verified: 0,
            queued_bytes: 0,
            setbacks: 0,
            latency_ms: None,
        };
        let ms = Duration::from_millis;
        let wait = |stall, rtt| peer.takeover_delay(ms(stall), ms(stall), 0, MIB, rtt, false);
        assert!(wait(100, 1) > Duration::ZERO);
        assert!(wait(400, 1).is_zero());
        assert!(wait(400, 600) > Duration::ZERO);
        assert!(wait(1500, 600).is_zero());
    }

    #[test]
    fn only_a_proven_fast_peer_can_replace_a_trickling_owner() {
        let ms = Duration::from_millis;
        let wait = |speed, received, probe| {
            let peer = Peer {
                verified: speed,
                queued_bytes: MIB / 4,
                setbacks: 0,
                latency_ms: None,
            };
            peer.takeover_delay(ms(10), ms(700), received, 2 * MIB, 0, probe)
        };
        assert!(wait(8 * MIB, MIB / 8, false).is_zero());
        assert!(!wait(0, MIB / 8, false).is_zero());
        assert!(!wait(MIB / 4, MIB / 8, false).is_zero());
        assert!(!wait(8 * MIB, MIB, false).is_zero());
        assert!(!wait(8 * MIB, MIB / 8, true).is_zero());
    }
}
