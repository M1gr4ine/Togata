use serde_json::{Value, json};
use std::sync::OnceLock;

// A storage error can surface as a short HTTP read, a failed torrent or a timeout.
// Publish the original verdict before returning it to the storage caller.
#[derive(Default)]
pub struct ScanBlock {
    failure: OnceLock<ScanFailure>,
    changed: tokio::sync::Notify,
}

impl ScanBlock {
    pub fn get(&self) -> Option<&ScanFailure> {
        self.failure.get()
    }

    pub fn record(&self, error: ScanFailure) {
        if self.failure.set(error).is_ok() {
            // Only the owning transfer waits here. notify_one retains an early wakeup.
            self.changed.notify_one();
        }
    }

    pub async fn wait(&self) -> ScanFailure {
        self.changed.notified().await;
        self.failure.get().unwrap().clone()
    }
}

#[derive(Clone, Debug)]
pub struct ScanFailure {
    code: &'static str,
    stage: &'static str,
    message: String,
    diagnostic: Option<(&'static str, String)>,
}

impl std::fmt::Display for ScanFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for ScanFailure {}

impl ScanFailure {
    pub fn report(&self, state: &mut Value) {
        state["failureCode"] = json!(self.code);
        state["failure"] = json!(self.message);
        self.diagnostics(state);
    }

    pub fn command_error(&self) -> Value {
        let mut reply = json!({"error":self.message, "code":self.code});
        self.diagnostics(&mut reply);
        reply
    }

    fn diagnostics(&self, state: &mut Value) {
        state["scanStage"] = json!(self.stage);
        if let Some((field, value)) = &self.diagnostic {
            state[*field] = json!(value);
        }
    }
}

#[cfg(windows)]
mod windows {
    use super::ScanFailure;
    use std::{ffi::c_void, ptr::null_mut, sync::Mutex};
    use windows_sys::{
        Win32::{
            Foundation::{FreeLibrary, GetLastError, HMODULE},
            System::{
                Antimalware::{
                    AMSI_RESULT, AMSI_RESULT_BLOCKED_BY_ADMIN_END,
                    AMSI_RESULT_BLOCKED_BY_ADMIN_START, AMSI_RESULT_CLEAN, AMSI_RESULT_DETECTED,
                    AMSI_RESULT_NOT_DETECTED, HAMSICONTEXT, HAMSISESSION,
                },
                LibraryLoader::{GetProcAddress, LOAD_LIBRARY_SEARCH_SYSTEM32, LoadLibraryExW},
            },
        },
        core::{HRESULT, PCWSTR, w},
    };

    type Result<T> = std::result::Result<T, ScanFailure>;
    const UNAVAILABLE: &str = "bt-scan-unavailable";
    const CHECK_PROVIDER: &str = "请在 Windows 安全中心查看防病毒提供程序是否正常。";

    impl ScanFailure {
        fn win32(stage: &'static str, summary: &str, error: u32) -> Self {
            Self {
                code: UNAVAILABLE,
                stage,
                message: format!(
                    "{summary}（Win32 0x{error:08X}）。请通过 Windows 更新检查或修复系统组件。"
                ),
                diagnostic: Some(("scanWin32", format!("0x{error:08X}"))),
            }
        }

        fn api(stage: &'static str, summary: &str, status: HRESULT) -> Self {
            let missing = if status == 0 {
                "，未返回有效句柄"
            } else {
                ""
            };
            Self {
                code: UNAVAILABLE,
                stage,
                message: format!("{summary}（HRESULT 0x{status:08X}{missing}）。{CHECK_PROVIDER}"),
                diagnostic: Some(("scanHresult", format!("0x{status:08X}"))),
            }
        }
    }

    #[derive(Clone, Copy, PartialEq)]
    enum Subject {
        Readiness,
        Manifest,
        Media,
    }

    impl Subject {
        fn stage(self) -> &'static str {
            match self {
                Self::Readiness => "readiness",
                Self::Manifest => "manifest",
                Self::Media => "media",
            }
        }

        fn check(self, status: HRESULT, result: AMSI_RESULT) -> Result<()> {
            // The out parameter has no defined verdict if AmsiScanBuffer failed.
            if status != 0 {
                let summary = match self {
                    Self::Readiness => "系统防护自检失败",
                    Self::Manifest => "系统防护无法扫描 BT 清单",
                    Self::Media => "系统防护无法扫描 BT 分片",
                };
                return Err(ScanFailure::api(self.stage(), summary, status));
            }
            if matches!(result, AMSI_RESULT_CLEAN | AMSI_RESULT_NOT_DETECTED) {
                return Ok(());
            }
            let (code, summary, advice) = if self == Self::Readiness {
                // The content here is a fixed local buffer, never the user's file.
                (UNAVAILABLE, "系统防护未放行本机自检", CHECK_PROVIDER)
            } else if result >= AMSI_RESULT_DETECTED {
                (
                    "bt-scan-threat",
                    "系统防护在 BT 内容中检出威胁，已停止传输",
                    "请勿继续使用此资源。",
                )
            } else if (AMSI_RESULT_BLOCKED_BY_ADMIN_START..=AMSI_RESULT_BLOCKED_BY_ADMIN_END)
                .contains(&result)
            {
                (
                    "bt-scan-blocked",
                    "系统安全策略已阻止此 BT 内容",
                    "如有疑问，请联系设备管理员。",
                )
            } else {
                (
                    "bt-scan-blocked",
                    "系统防护未明确放行此 BT 内容，已停止传输",
                    "请查看防病毒软件的扫描记录。",
                )
            };
            Err(ScanFailure {
                code,
                stage: self.stage(),
                message: format!("{summary}（AMSI_RESULT 0x{result:08X}）。{advice}"),
                diagnostic: Some(("scanResult", format!("0x{result:08X}"))),
            })
        }
    }

    fn check_handle(
        stage: &'static str,
        summary: &str,
        status: HRESULT,
        missing: bool,
    ) -> Result<()> {
        if status != 0 || missing {
            return Err(ScanFailure::api(stage, summary, status));
        }
        Ok(())
    }

    type Initialize = unsafe extern "system" fn(PCWSTR, *mut HAMSICONTEXT) -> HRESULT;
    type Open = unsafe extern "system" fn(HAMSICONTEXT, *mut HAMSISESSION) -> HRESULT;
    type Scan = unsafe extern "system" fn(
        HAMSICONTEXT,
        *const c_void,
        u32,
        PCWSTR,
        HAMSISESSION,
        *mut AMSI_RESULT,
    ) -> HRESULT;
    type Close = unsafe extern "system" fn(HAMSICONTEXT, HAMSISESSION);
    type Uninitialize = unsafe extern "system" fn(HAMSICONTEXT);

    struct Library(HMODULE);

    impl Drop for Library {
        fn drop(&mut self) {
            unsafe { FreeLibrary(self.0) };
        }
    }

    struct Amsi {
        _library: Library,
        scan: Scan,
        close: Close,
        uninitialize: Uninitialize,
        context: HAMSICONTEXT,
        session: HAMSISESSION,
    }

    // The handles live for this scanner and are only accessed under MediaSafety's lock.
    unsafe impl Send for Amsi {}

    impl Drop for Amsi {
        fn drop(&mut self) {
            unsafe {
                if !self.session.is_null() {
                    (self.close)(self.context, self.session);
                }
                if !self.context.is_null() {
                    (self.uninitialize)(self.context);
                }
            }
        }
    }

    pub struct MediaSafety(Mutex<Amsi>);

    impl MediaSafety {
        pub fn new() -> Result<Self> {
            let module =
                unsafe { LoadLibraryExW(w!("amsi.dll"), null_mut(), LOAD_LIBRARY_SEARCH_SYSTEM32) };
            if module.is_null() {
                return Err(ScanFailure::win32(
                    "load",
                    "无法加载系统防护扫描组件",
                    unsafe { GetLastError() },
                ));
            }
            let library = Library(module);
            macro_rules! required {
                ($name:literal, $ty:ty) => {{
                    let address = unsafe { GetProcAddress(module, $name.as_ptr().cast()) }
                        .ok_or_else(|| {
                            ScanFailure::win32(
                                "entry",
                                "系统防护扫描组件缺少必要入口",
                                unsafe { GetLastError() },
                            )
                        })?;
                    // Each literal is the export matching the ABI in its named alias above.
                    unsafe {
                        std::mem::transmute::<unsafe extern "system" fn() -> isize, $ty>(address)
                    }
                }};
            }
            let initialize = required!(c"AmsiInitialize", Initialize);
            let open = required!(c"AmsiOpenSession", Open);
            let mut amsi = Amsi {
                scan: required!(c"AmsiScanBuffer", Scan),
                close: required!(c"AmsiCloseSession", Close),
                uninitialize: required!(c"AmsiUninitialize", Uninitialize),
                _library: library,
                context: null_mut(),
                session: null_mut(),
            };
            // Commit handles to the RAII owner only after a successful API call.
            let mut context = null_mut();
            let status = unsafe { initialize(w!("Togata media stream"), &mut context) };
            check_handle(
                "initialize",
                "无法初始化系统防护扫描",
                status,
                context.is_null(),
            )?;
            amsi.context = context;
            let mut session = null_mut();
            let status = unsafe { open(amsi.context, &mut session) };
            check_handle(
                "session",
                "无法创建系统防护扫描会话",
                status,
                session.is_null(),
            )?;
            amsi.session = session;
            let safety = Self(Mutex::new(amsi));
            safety.scan(
                b"Togata local buffer scan check",
                "readiness.txt",
                Subject::Readiness,
            )?;
            Ok(safety)
        }

        pub fn inspect_manifest(&self, bytes: &[u8]) -> Result<()> {
            self.scan(bytes, "metadata.torrent", Subject::Manifest)
        }

        pub fn inspect(&self, bytes: &[u8], name: &str) -> Result<()> {
            self.scan(bytes, name, Subject::Media)
        }

        fn scan(&self, bytes: &[u8], name: &str, subject: Subject) -> Result<()> {
            let len = u32::try_from(bytes.len()).map_err(|_| ScanFailure {
                stage: subject.stage(),
                code: "bt-scan-blocked",
                message: "待扫描数据超过系统防护的长度上限，已停止传输。".into(),
                diagnostic: None,
            })?;
            let name = name.encode_utf16().chain([0]).collect::<Vec<_>>();
            let amsi = self.0.lock().unwrap();
            let mut result = -1;
            let status = unsafe {
                (amsi.scan)(
                    amsi.context,
                    bytes.as_ptr().cast(),
                    len,
                    name.as_ptr(),
                    amsi.session,
                    &mut result,
                )
            };
            subject.check(status, result)
        }
    }

    #[cfg(test)]
    mod tests;
}

#[cfg(windows)]
pub use windows::MediaSafety;

#[cfg(not(windows))]
pub struct MediaSafety;

#[cfg(not(windows))]
impl MediaSafety {
    pub fn new() -> anyhow::Result<Self> {
        Ok(Self)
    }

    pub fn inspect_manifest(&self, _: &[u8]) -> Result<(), ScanFailure> {
        Ok(())
    }

    pub fn inspect(&self, _: &[u8], _: &str) -> Result<(), ScanFailure> {
        Ok(())
    }
}
