use std::collections::HashMap;
use std::ffi::c_void;
use std::mem::size_of;
use std::ptr::{null, null_mut};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

use anyhow::{Result, anyhow};
use http::Uri;
use hyper_util::client::proxy::matcher::Matcher;
use tokio::sync::oneshot;
use windows_sys::Win32::Foundation::{ERROR_IO_PENDING, ERROR_SUCCESS, GlobalFree};
use windows_sys::Win32::Networking::WinHttp::*;

pub struct SystemProxy {
    environment: Option<Matcher>,
    windows: Mutex<Configuration>,
    session: Option<Handle>,
}

struct Configuration {
    manual: Matcher,
    auto: Option<AutoConfig>,
    loaded: Instant,
    detect_failed: Option<Instant>,
}

#[derive(Clone, PartialEq, Eq)]
struct AutoConfig {
    script: Option<Vec<u16>>,
    auto_detect: bool,
}

impl Configuration {
    fn read() -> Self {
        let mut proxy = WINHTTP_CURRENT_USER_IE_PROXY_CONFIG::default();
        // WinHTTP fills three separately allocated, NUL-terminated strings.
        // They are initialized to null before the call and freed below.
        let available = unsafe { WinHttpGetIEProxyConfigForCurrentUser(&mut proxy) } != 0;
        let mut auto = None;
        if available {
            let script =
                unsafe { wide_slice(proxy.lpszAutoConfigUrl) }.filter(|path| !path.is_empty());
            let auto_detect = proxy.fAutoDetect != 0;
            if script.is_some() || auto_detect {
                auto = Some(AutoConfig {
                    script: script.map(|path| path.iter().copied().chain([0]).collect()),
                    auto_detect,
                });
            }
        }
        for allocated in [
            proxy.lpszAutoConfigUrl,
            proxy.lpszProxy,
            proxy.lpszProxyBypass,
        ] {
            if !allocated.is_null() {
                // Microsoft documents GlobalFree for all three strings.
                unsafe {
                    GlobalFree(allocated.cast());
                }
            }
        }
        Self {
            manual: Matcher::from_system(),
            auto,
            loaded: Instant::now(),
            detect_failed: None,
        }
    }
}

impl SystemProxy {
    pub fn new() -> Self {
        let has_environment_proxy = [
            "HTTPS_PROXY",
            "https_proxy",
            "HTTP_PROXY",
            "http_proxy",
            "ALL_PROXY",
            "all_proxy",
        ]
        .iter()
        .any(|name| std::env::var_os(name).is_some_and(|value| !value.is_empty()));
        Self {
            environment: has_environment_proxy.then(Matcher::from_env),
            windows: Mutex::new(Configuration::read()),
            session: Handle::open(),
        }
    }

    pub async fn choices(&self, uri: &Uri) -> Result<Vec<Option<Uri>>> {
        if let Some(env) = &self.environment {
            return Ok(vec![env.intercept(uri).map(|choice| choice.uri().clone())]);
        }
        let (auto, manual) = {
            let mut active = self.windows.lock().unwrap();
            let now = Instant::now();
            if now.duration_since(active.loaded) >= Duration::from_secs(5) {
                let mut next = Configuration::read();
                if next.auto == active.auto {
                    next.detect_failed = active.detect_failed;
                }
                *active = next;
            }
            let not_due = active
                .detect_failed
                .is_some_and(|last| now.duration_since(last) < Duration::from_secs(30));
            (
                if not_due { None } else { active.auto.clone() },
                active
                    .manual
                    .intercept(uri)
                    .map(|choice| choice.uri().clone()),
            )
        };
        if let Some(config) = auto {
            let result = if let Some(session) = &self.session {
                tokio::time::timeout(Duration::from_secs(6), query(session, &config, uri)).await
            } else {
                Ok(Err(ERROR_WINHTTP_AUTO_PROXY_SERVICE_ERROR))
            };
            match result {
                Ok(Ok(choices)) => return Ok(choices),
                // When Windows finds no WPAD service, use the manual setting
                // as its normal fallback. Avoid repeating discovery per TS.
                Ok(Err(
                    ERROR_WINHTTP_AUTODETECTION_FAILED | ERROR_WINHTTP_UNABLE_TO_DOWNLOAD_SCRIPT,
                ))
                | Err(_)
                    if config.script.is_none() =>
                {
                    let mut active = self.windows.lock().unwrap();
                    if active.auto.as_ref() == Some(&config) {
                        active.detect_failed = Some(Instant::now());
                    }
                }
                // An explicitly configured script is the user's network policy.
                // Do not silently bypass it when running it failed.
                Ok(Err(code)) if config.script.is_some() && manual.is_none() => {
                    return Err(anyhow!(
                        "Windows 自动代理脚本无法取得可用线路（WinHTTP {code}）。"
                    ));
                }
                Err(_) if config.script.is_some() && manual.is_none() => {
                    return Err(anyhow!("Windows 自动代理脚本解析超时。"));
                }
                _ => {}
            }
        }
        Ok(vec![manual])
    }
}

struct Handle(usize);

impl Handle {
    fn open() -> Option<Self> {
        // The WinHTTP handle is only used by thread-safe WinHTTP APIs, not
        // dereferenced by Rust. One session preserves Windows' PAC cache.
        let handle = unsafe {
            WinHttpOpen(
                null(),
                WINHTTP_ACCESS_TYPE_NO_PROXY,
                null(),
                null(),
                WINHTTP_FLAG_ASYNC,
            )
        };
        (!handle.is_null()).then_some(Self(handle as usize))
    }

    fn ptr(&self) -> *mut c_void {
        self.0 as *mut c_void
    }
}

impl Drop for Handle {
    fn drop(&mut self) {
        unsafe {
            WinHttpCloseHandle(self.ptr());
        }
    }
}

struct Pending(usize);

static NOTIFICATIONS: LazyLock<Mutex<HashMap<usize, oneshot::Sender<u32>>>> =
    LazyLock::new(Mutex::default);
static NEXT: AtomicUsize = AtomicUsize::new(1);

impl Drop for Pending {
    fn drop(&mut self) {
        NOTIFICATIONS.lock().unwrap().remove(&self.0);
    }
}

unsafe extern "system" fn completed(
    _: *mut c_void,
    context: usize,
    status: u32,
    data: *mut c_void,
    size: u32,
) {
    let result = match status {
        WINHTTP_CALLBACK_STATUS_GETPROXYFORURL_COMPLETE => ERROR_SUCCESS,
        WINHTTP_CALLBACK_STATUS_REQUEST_ERROR
            if !data.is_null() && size as usize >= size_of::<WINHTTP_ASYNC_RESULT>() =>
        {
            // The request error record is owned by WinHTTP during this callback.
            unsafe { data.cast::<WINHTTP_ASYNC_RESULT>().read_unaligned().dwError }
        }
        _ => return,
    };
    if let Some(sender) = NOTIFICATIONS.lock().unwrap().remove(&context) {
        let _ = sender.send(result);
    }
}

async fn query(
    session: &Handle,
    config: &AutoConfig,
    uri: &Uri,
) -> std::result::Result<Vec<Option<Uri>>, u32> {
    let resolver = {
        let mut raw = null_mut();
        // WinHttpCreateProxyResolver initializes one independent operation handle.
        let result = unsafe { WinHttpCreateProxyResolver(session.ptr(), &mut raw) };
        if result != ERROR_SUCCESS {
            return Err(result);
        }
        Handle(raw as usize)
    };
    let context = Pending(NEXT.fetch_add(1, Ordering::Relaxed));
    let (send, receive) = oneshot::channel();
    NOTIFICATIONS.lock().unwrap().insert(context.0, send);

    let target = uri
        .to_string()
        .encode_utf16()
        .chain([0])
        .collect::<Vec<_>>();
    let status = {
        let flags =
            WINHTTP_CALLBACK_STATUS_GETPROXYFORURL_COMPLETE | WINHTTP_CALLBACK_FLAG_REQUEST_ERROR;
        let callback =
            unsafe { WinHttpSetStatusCallback(resolver.ptr(), Some(completed), flags, 0) };
        // WinHTTP returns the all-ones sentinel for an invalid callback.
        if callback.map(|address| address as usize) == Some(usize::MAX) {
            return Err(ERROR_WINHTTP_AUTO_PROXY_SERVICE_ERROR);
        }
        let mut options = WINHTTP_AUTOPROXY_OPTIONS {
            dwFlags: WINHTTP_AUTOPROXY_RUN_OUTPROCESS_ONLY,
            ..Default::default()
        };
        if config.auto_detect {
            options.dwFlags |= WINHTTP_AUTOPROXY_AUTO_DETECT;
            options.dwAutoDetectFlags =
                WINHTTP_AUTO_DETECT_TYPE_DHCP | WINHTTP_AUTO_DETECT_TYPE_DNS_A;
        }
        if let Some(script) = &config.script {
            options.dwFlags |= WINHTTP_AUTOPROXY_CONFIG_URL;
            options.lpszAutoConfigUrl = script.as_ptr();
        }
        // The callback carries only the request number, not a Rust pointer.
        // Cancellation unregisters the number and closes the native resolver.
        unsafe { WinHttpGetProxyForUrlEx(resolver.ptr(), target.as_ptr(), &options, context.0) }
    };
    let status = match status {
        ERROR_IO_PENDING => receive
            .await
            .map_err(|_| ERROR_WINHTTP_AUTO_PROXY_SERVICE_ERROR)?,
        other => other,
    };
    if status != ERROR_SUCCESS {
        return Err(status);
    }
    read_choices(&resolver)
}

fn read_choices(handle: &Handle) -> std::result::Result<Vec<Option<Uri>>, u32> {
    let mut result = WINHTTP_PROXY_RESULT::default();
    let status = unsafe { WinHttpGetProxyResult(handle.ptr(), &mut result) };
    if status != ERROR_SUCCESS {
        return Err(status);
    }
    let routes = if result.cEntries == 0 {
        vec![None]
    } else {
        // These entries and their NUL-terminated names are valid until free.
        let entries =
            unsafe { std::slice::from_raw_parts(result.pEntries, result.cEntries as usize) };
        entries
            .iter()
            .filter_map(|entry| {
                if entry.fProxy == 0 {
                    return Some(None);
                }
                let scheme = match entry.ProxyScheme {
                    WINHTTP_INTERNET_SCHEME_HTTP => "http",
                    WINHTTP_INTERNET_SCHEME_HTTPS => "https",
                    WINHTTP_INTERNET_SCHEME_SOCKS => "socks4",
                    _ => return None,
                };
                let host = String::from_utf16(unsafe { wide_slice(entry.pwszProxy) }?).ok()?;
                let host = if host.parse::<std::net::Ipv6Addr>().is_ok() {
                    format!("[{host}]")
                } else {
                    host
                };
                let uri = format!("{scheme}://{host}:{}", entry.ProxyPort)
                    .parse::<Uri>()
                    .ok()?;
                Some(Some(uri))
            })
            .take(8)
            .collect()
    };
    unsafe {
        WinHttpFreeProxyResult(&mut result);
    }
    if routes.is_empty() {
        return Err(ERROR_WINHTTP_AUTO_PROXY_SERVICE_ERROR);
    }
    Ok(routes)
}

// Call only for WinHTTP's documented NUL-terminated strings while it owns them.
unsafe fn wide_slice<'a>(ptr: *const u16) -> Option<&'a [u16]> {
    if ptr.is_null() {
        return None;
    }
    let mut units = 0;
    while unsafe { ptr.add(units).read() } != 0 {
        units += 1;
    }
    Some(unsafe { std::slice::from_raw_parts(ptr, units) })
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[tokio::test]
    #[ignore = "WinHTTP's system service needs access to the local PAC HTTP fixture"]
    async fn winhttp_runs_a_local_pac_and_preserves_the_result_order() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") {
                request.push(socket.read_u8().await.unwrap());
                assert!(request.len() < 8192);
            }
            let script = "function FindProxyForURL(url, host) { if (host == 'movie.example') return 'PROXY 127.0.0.1:9134; DIRECT'; return 'DIRECT'; }";
            let header = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nContent-Type: application/x-ns-proxy-autoconfig\r\nConnection: close\r\n\r\n",
                script.len()
            );
            socket.write_all(header.as_bytes()).await.unwrap();
            socket.write_all(script.as_bytes()).await.unwrap();
        });
        let config = AutoConfig {
            script: Some(
                format!("http://{address}/proxy.pac")
                    .encode_utf16()
                    .chain([0])
                    .collect(),
            ),
            auto_detect: false,
        };
        let session = Handle::open().unwrap();
        let url = "https://movie.example/sample.mp4".parse::<Uri>().unwrap();
        let selected =
            tokio::time::timeout(Duration::from_secs(10), query(&session, &config, &url))
                .await
                .unwrap()
                .unwrap();
        assert_eq!(
            selected,
            [Some("http://127.0.0.1:9134".parse().unwrap()), None]
        );
        server.await.unwrap();
    }
}
