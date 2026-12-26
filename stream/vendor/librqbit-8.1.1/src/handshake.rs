// Togata: one set of counters per transfer, independent of peer lifetimes.
use parking_lot::Mutex;
use serde::Serialize;
use std::{fmt, io};

#[derive(Debug, Default)]
pub struct HandshakeStats {
    pub(crate) metadata: Mutex<HandshakeCounts>,
    pub(crate) video: Mutex<HandshakeCounts>,
}

impl HandshakeStats {
    pub fn metadata(&self) -> HandshakeCounts {
        *self.metadata.lock()
    }

    pub fn video(&self) -> HandshakeCounts {
        *self.video.lock()
    }
}

#[derive(Clone, Copy, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HandshakeCounts {
    pub tcp_connections: u64,
    pub utp_connections: u64,
    pub handshakes: u64,
    pub handshake_eof: u64,
    pub handshake_partial: u64,
    pub handshake_timeout: u64,
    pub handshake_rejected: u64,
    pub handshake_no_data: u64,
    pub negotiation_attempts: u64,
    pub negotiated_handshakes: u64,
}

impl HandshakeCounts {
    pub(crate) fn failed(&mut self, failure: &Failure) {
        match failure {
            Failure::Eof => self.handshake_eof += 1,
            Failure::Partial => self.handshake_partial += 1,
            Failure::Timeout => self.handshake_timeout += 1,
            Failure::Rejected => self.handshake_rejected += 1,
        }
    }
}

#[derive(Debug, Eq, PartialEq)]
pub(crate) enum Failure {
    Eof,
    Partial,
    Timeout,
    Rejected,
}

impl fmt::Display for Failure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "peer handshake failed ({self:?})")
    }
}

impl std::error::Error for Failure {}

// Preserve the cause chain while preventing the torrent's normal backoff
// scheduler from starting another handshake after a terminal decision.
#[derive(Debug)]
pub(crate) struct StopRetry;

impl fmt::Display for StopRetry {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("peer handshake ended")
    }
}

pub(crate) fn closed(e: &io::Error) -> bool {
    matches!(
        e.kind(),
        io::ErrorKind::UnexpectedEof
            | io::ErrorKind::ConnectionReset
            | io::ErrorKind::ConnectionAborted
            | io::ErrorKind::BrokenPipe
    )
}

// Preserve unrelated IO failures. Only a remote close before any reply may
// qualify a plain handshake for a second connection.
pub(crate) fn read_error(e: io::Error, received: usize) -> anyhow::Error {
    if matches!(e.kind(), io::ErrorKind::UnexpectedEof | io::ErrorKind::ConnectionReset) {
        Failure::disconnected(received).into()
    } else if e.kind() == io::ErrorKind::TimedOut {
        Failure::Timeout.into()
    } else {
        e.into()
    }
}

impl Failure {
    pub(crate) fn disconnected(received: usize) -> Self {
        if received == 0 { Self::Eof } else { Self::Partial }
    }
}
