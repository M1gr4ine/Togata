//! BEP 55 uses a binary payload inside the BEP 10 envelope. It cannot go
//! through peer_binary_protocol's bencoded ExtendedMessage::Dyn.
use std::net::{IpAddr, SocketAddr};

pub(crate) const NAME: &[u8] = b"ut_holepunch";
pub(crate) const LOCAL_ID: u8 = 4; // librqbit reserves 1 for PEX and 3 for metadata.
pub(crate) const EXTENDED: u8 = 20;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Kind {
    Rendezvous,
    Connect,
    Error(u32),
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct Packet {
    pub kind: Kind,
    pub addr: SocketAddr,
}

impl std::fmt::Debug for Packet {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("Holepunch").field(&self.kind).finish()
    }
}

impl Packet {
    pub fn decode(payload: &[u8]) -> Option<Self> {
        let (&tag, rest) = payload.split_first()?;
        let (&family, rest) = rest.split_first()?;
        let (ip, rest) = match family {
            0 => (IpAddr::from(*rest.first_chunk::<4>()?), &rest[4..]),
            1 => (IpAddr::from(*rest.first_chunk::<16>()?), &rest[16..]),
            _ => return None,
        };
        let port = u16::from_be_bytes(*rest.first_chunk()?);
        // Some peers (including libtorrent) omit the zero error word on
        // successful messages. An error always requires the full word.
        let status = match &rest[2..] {
            [] if tag != 2 => 0,
            bytes => u32::from_be_bytes(bytes.try_into().ok()?),
        };
        let kind = match (tag, status) {
            (0, 0) => Kind::Rendezvous,
            (1, 0) => Kind::Connect,
            (2, 1..=4) => Kind::Error(status),
            _ => return None,
        };
        Some(Self {
            kind,
            addr: SocketAddr::new(ip, port),
        })
    }

    pub fn encode(self, remote_id: u8, out: &mut Vec<u8>) -> usize {
        let (tag, status) = match self.kind {
            Kind::Rendezvous => (0, 0),
            Kind::Connect => (1, 0),
            Kind::Error(code) => (2, code),
        };
        out.clear();
        let v6 = self.addr.is_ipv6();
        out.extend_from_slice(&[
            0,
            0,
            0,
            if v6 { 26 } else { 14 },
            EXTENDED,
            remote_id,
            tag,
            v6 as u8,
        ]);
        match self.addr.ip() {
            IpAddr::V4(ip) => out.extend_from_slice(&ip.octets()),
            IpAddr::V6(ip) => out.extend_from_slice(&ip.octets()),
        }
        out.extend_from_slice(&self.addr.port().to_be_bytes());
        out.extend_from_slice(&status.to_be_bytes());
        out.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bep55_vectors_and_libtorrent_short_forms() {
        let mut buf = vec![0xff; 80];
        let rendezvous = Packet {
            kind: Kind::Rendezvous,
            addr: "192.0.2.3:4660".parse().unwrap(),
        };
        assert_eq!(rendezvous.encode(17, &mut buf), 18);
        assert_eq!(
            buf,
            [0, 0, 0, 14, 20, 17, 0, 0, 192, 0, 2, 3, 0x12, 0x34, 0, 0, 0, 0]
        );
        for addr in [rendezvous.addr, "[2001:db8::ff]:65535".parse().unwrap()] {
            for kind in [Kind::Rendezvous, Kind::Connect, Kind::Error(3)] {
                let msg = Packet { kind, addr };
                let len = msg.encode(231, &mut buf);
                assert_eq!(len, if addr.is_ipv4() { 18 } else { 30 });
                assert_eq!(buf[5], 231);
                assert_eq!(Packet::decode(&buf[6..]), Some(msg));
                let short = Packet::decode(&buf[6..len - 4]);
                assert_eq!(short, (!matches!(kind, Kind::Error(_))).then_some(msg));
                assert!(!format!("{msg:?}").contains(&addr.ip().to_string()));
            }
        }
    }

    #[test]
    fn rejects_bad_lengths_families_types_and_error_words() {
        let valid = [0, 0, 192, 0, 2, 1, 0x1a, 0xe1, 0, 0, 0, 0];
        for n in 0..valid.len() {
            if n != 8 {
                assert!(Packet::decode(&valid[..n]).is_none());
            }
        }
        for (i, v) in [(0, 3), (1, 2), (11, 1), (0, 2)] {
            let mut invalid = valid;
            invalid[i] = v;
            assert!(Packet::decode(&invalid).is_none());
        }
        assert!(Packet::decode(&[0; 13]).is_none());
    }
}
