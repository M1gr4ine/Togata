//! Togata: one peer-wire budget for the entire probe, including retries.
use parking_lot::Mutex;
use std::{
    fmt,
    future::Future,
    io,
    pin::Pin,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
    task::{ready, Context, Poll},
};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio_util::sync::{CancellationToken, WaitForCancellationFutureOwned};

/// A terminal local limit, distinct from EOF, timeouts and bad handshakes.
#[derive(Debug)]
pub struct PeerQuotaExceeded;

impl fmt::Display for PeerQuotaExceeded {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("BT peer receive quota exhausted")
    }
}

impl std::error::Error for PeerQuotaExceeded {}

/// Share one Arc across all sessions and external peer streams in a probe.
/// Counts actual peer I/O before protocol buffering, not tracker or DHT traffic.
#[derive(Debug)]
pub struct PeerQuota {
    limit: u64,
    received: Mutex<u64>,
    sent: AtomicU64,
    stop: CancellationToken,
}

impl PeerQuota {
    pub fn new(limit: u64) -> Self {
        let stop = CancellationToken::new();
        if limit == 0 {
            stop.cancel();
        }
        Self {
            limit,
            received: Mutex::new(0),
            sent: AtomicU64::new(0),
            stop,
        }
    }

    pub fn received(&self) -> u64 {
        *self.received.lock()
    }

    pub fn sent(&self) -> u64 {
        self.sent.load(Ordering::Relaxed)
    }

    pub fn exhausted(&self) -> bool {
        self.received() == self.limit
    }

    /// Also resolves for late subscribers, including a zero-byte budget.
    pub async fn wait_exhausted(&self) {
        self.stop.cancelled().await
    }

    pub(crate) fn check(&self) -> Result<(), PeerQuotaExceeded> {
        if self.exhausted() {
            return Err(PeerQuotaExceeded);
        }
        Ok(())
    }
}

// A separate waiter for each direction: split streams may have distinct wakers.
pub(crate) struct QuotaWatch(Option<Pin<Box<WaitForCancellationFutureOwned>>>);

impl QuotaWatch {
    pub(crate) fn new(quota: Option<&Arc<PeerQuota>>) -> Self {
        Self(quota.map(|q| Box::pin(q.stop.clone().cancelled_owned())))
    }

    pub(crate) fn check(&mut self, cx: &mut Context<'_>) -> io::Result<()> {
        if let Some(wait) = &mut self.0 {
            if wait.as_mut().poll(cx).is_ready() {
                return Err(io::Error::other(PeerQuotaExceeded));
            }
        }
        Ok(())
    }
}

/// Wrap a raw peer socket once, *before* handshake, negotiation and read-ahead.
/// Alternatively wrap each independent half once. None leaves I/O unrestricted.
pub struct PeerIo<T> {
    inner: T,
    quota: Option<Arc<PeerQuota>>,
    read_stop: QuotaWatch,
    write_stop: QuotaWatch,
}

impl<T> PeerIo<T> {
    pub fn new(inner: T, quota: Option<Arc<PeerQuota>>) -> Self {
        Self {
            inner,
            read_stop: QuotaWatch::new(quota.as_ref()),
            write_stop: QuotaWatch::new(quota.as_ref()),
            quota,
        }
    }
}

impl<T: AsyncRead + Unpin> AsyncRead for PeerIo<T> {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        let inner = Pin::new(&mut this.inner);
        let Some(q) = &this.quota else {
            return inner.poll_read(cx, buf);
        };
        if buf.remaining() == 0 {
            return Poll::Ready(Ok(()));
        }
        this.read_stop.check(cx)?;
        // Serialize only one nonblocking poll. Pending, EOF and errors never
        // retain a reservation. Two ready peers cannot spend the same bytes.
        let mut received = q.received.lock();
        let left = q.limit - *received;
        if left == 0 {
            return Poll::Ready(Err(io::Error::other(PeerQuotaExceeded)));
        }
        let grant = buf
            .remaining()
            .min(usize::try_from(left).unwrap_or(usize::MAX));
        let mut limited = ReadBuf::new(buf.initialize_unfilled_to(grant));
        ready!(inner.poll_read(cx, &mut limited))?;
        let count = limited.filled().len();
        buf.advance(count);
        *received += count as u64;
        let exhausted = *received == q.limit;
        drop(received);
        if exhausted {
            q.stop.cancel();
        }
        Poll::Ready(Ok(()))
    }
}

impl<T: AsyncWrite + Unpin> AsyncWrite for PeerIo<T> {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        this.write_stop.check(cx)?;
        let n = ready!(Pin::new(&mut this.inner).poll_write(cx, buf))?;
        if let Some(q) = &this.quota {
            q.sent.fetch_add(n as u64, Ordering::Relaxed);
        }
        Poll::Ready(Ok(n))
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        this.write_stop.check(cx)?;
        Pin::new(&mut this.inner).poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_shutdown(cx)
    }
}
