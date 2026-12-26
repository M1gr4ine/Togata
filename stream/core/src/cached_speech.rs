//! A second decoder must never acquire the player’s seek ticket, request
//! another piece, or observe an incomplete piece. Both readers use the same
//! verified storage. A cache miss immediately ends the optional audio read.
use super::{Body, Response, Source, StatusCode, Transfer};
use std::{io, sync::Arc, sync::atomic::Ordering, time::Duration};

pub(super) fn path(extension: &str) -> anyhow::Result<String> {
    let mut bytes = [0; 24];
    getrandom::fill(&mut bytes).map_err(|_| anyhow::anyhow!("无法生成只读会话标识"))?;
    let token: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    Ok(format!("/{token}/speech.{extension}"))
}

async fn chunk(
    source: &Source,
    transfer: &Transfer,
    offset: u64,
    remaining: u64,
) -> Option<Vec<u8>> {
    let limit = remaining.min(128 * 1024) as usize;
    if transfer.scan_declined.load(Ordering::Acquire) || limit == 0 {
        return None;
    }
    let read = async {
        match source {
            Source::V1(torrent, file) => {
                let torrent = torrent.clone();
                let file = *file;
                tokio::task::spawn_blocking(move || {
                    let mut dst = vec![0; limit];
                    let count = torrent.read_verified_at(file, offset, &mut dst).ok()?;
                    dst.truncate(count);
                    Some(dst)
                })
                .await
                .ok()?
            }
            Source::V2(reader) => reader.read_verified_at(offset, limit).await.ok(),
        }
    };
    let bytes = tokio::select! {
        biased;
        _ = transfer.stop.cancelled() => return None,
        next = tokio::time::timeout(Duration::from_millis(900), read) => next.ok()??,
    };
    if transfer.scan_declined.load(Ordering::Acquire) || bytes.is_empty() || bytes.len() > limit {
        return None;
    }
    Some(bytes)
}

pub(super) async fn body(
    transfer: Arc<Transfer>,
    source: Source,
    reply: axum::http::response::Builder,
    start: u64,
    size: u64,
) -> Result<Response, StatusCode> {
    let first = chunk(&source, &transfer, start, size)
        .await
        .ok_or(StatusCode::SERVICE_UNAVAILABLE)?;
    let stream = async_stream::stream! {
        let mut left = size - first.len() as u64;
        yield Ok(first);
        while left > 0 {
            let Some(data) = chunk(&source, &transfer, start + (size - left), left).await else {
                yield Err(io::Error::new(io::ErrorKind::UnexpectedEof, "当前时段尚未缓存"));
                break;
            };
            left -= data.len() as u64;
            yield Ok(data);
        }
    };
    reply.body(Body::from_stream(stream)).map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)
}
