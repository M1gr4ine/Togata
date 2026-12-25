#[cfg(windows)]
mod windows {
    use anyhow::{Context, Result, ensure};
    use std::{ffi::c_void, ptr::null_mut, sync::Mutex};
    use windows_sys::{
        Win32::{
            Foundation::{FreeLibrary, HMODULE},
            System::{
                Antimalware::{
                    AMSI_RESULT, AMSI_RESULT_CLEAN, AMSI_RESULT_NOT_DETECTED, HAMSICONTEXT,
                    HAMSISESSION,
                },
                LibraryLoader::{GetProcAddress, LOAD_LIBRARY_SEARCH_SYSTEM32, LoadLibraryExW},
            },
        },
        core::{HRESULT, PCWSTR, w},
    };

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
            ensure!(!module.is_null(), "无法加载系统防护扫描组件");
            let library = Library(module);
            macro_rules! required {
                ($name:literal, $ty:ty) => {{
                    let address = unsafe { GetProcAddress(module, $name.as_ptr().cast()) }
                        .context("系统防护扫描组件缺少必要入口")?;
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
            unsafe {
                ensure!(
                    initialize(w!("Togata media stream"), &mut amsi.context) == 0
                        && !amsi.context.is_null(),
                    "无法初始化系统防护扫描"
                );
                ensure!(
                    open(amsi.context, &mut amsi.session) == 0 && !amsi.session.is_null(),
                    "无法创建系统防护扫描会话"
                );
            }
            let safety = Self(Mutex::new(amsi));
            safety.inspect(b"Togata local buffer scan check", "readiness.txt")?;
            Ok(safety)
        }

        pub fn inspect(&self, bytes: &[u8], name: &str) -> Result<()> {
            let name = name.encode_utf16().chain([0]).collect::<Vec<_>>();
            let amsi = self.0.lock().unwrap();
            let mut result = -1;
            let status = unsafe {
                (amsi.scan)(
                    amsi.context,
                    bytes.as_ptr().cast(),
                    bytes.len().try_into()?,
                    name.as_ptr(),
                    amsi.session,
                    &mut result,
                )
            };
            ensure!(
                status == 0 && matches!(result, AMSI_RESULT_CLEAN | AMSI_RESULT_NOT_DETECTED),
                "系统防护未放行 BT 内容"
            );
            Ok(())
        }
    }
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

    pub fn inspect(&self, _: &[u8], _: &str) -> anyhow::Result<()> {
        Ok(())
    }
}
