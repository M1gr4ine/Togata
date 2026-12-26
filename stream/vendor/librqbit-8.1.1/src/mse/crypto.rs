// Togata: opaque, exclusively owned AWS-LC handles. Keep the native crate
// linked even when the only functions used here are in the C adapter.
use aws_lc_sys as _;
use std::{ffi::c_void, ptr::NonNull};

unsafe extern "C" {
    fn rqbit_dh_start(public: *mut u8) -> *mut c_void;
    fn rqbit_dh_finish(dh: *mut c_void, peer: *const u8, shared: *mut u8) -> i32;
    fn rqbit_dh_free(dh: *mut c_void);
    fn rqbit_rc4_start(key: *const u8) -> *mut c_void;
    fn rqbit_rc4_apply(cipher: *mut c_void, data: *mut u8, len: usize);
    fn rqbit_rc4_free(cipher: *mut c_void);
}

pub(super) struct Exchange(NonNull<c_void>);
pub(super) struct Cipher(NonNull<c_void>);

// SAFETY: neither handle is thread-affine. They are moved between tasks,
// never cloned or shared. Only the owner can mutate or destroy the state.
unsafe impl Send for Exchange {}
unsafe impl Send for Cipher {}

impl Exchange {
    pub fn start(public: &mut [u8; 96]) -> Option<Self> {
        // SAFETY: the caller supplies the full fixed-width output buffer.
        NonNull::new(unsafe { rqbit_dh_start(public.as_mut_ptr()) }).map(Self)
    }

    pub fn finish(self, peer: &[u8; 96], shared: &mut [u8; 96]) -> bool {
        // SAFETY: both buffers have the required width and the handle is live.
        unsafe { rqbit_dh_finish(self.0.as_ptr(), peer.as_ptr(), shared.as_mut_ptr()) == 1 }
    }
}

impl Drop for Exchange {
    fn drop(&mut self) {
        // SAFETY: uniquely owned, non-null result of rqbit_dh_start.
        unsafe { rqbit_dh_free(self.0.as_ptr()) }
    }
}

impl Cipher {
    pub fn new(key: &[u8; 20]) -> Option<Self> {
        // SAFETY: the adapter reads exactly one 20-byte digest.
        NonNull::new(unsafe { rqbit_rc4_start(key.as_ptr()) }).map(Self)
    }

    pub fn apply(&mut self, bytes: &mut [u8]) {
        if !bytes.is_empty() {
            // SAFETY: exclusively borrowed state and writable in-place buffer.
            unsafe { rqbit_rc4_apply(self.0.as_ptr(), bytes.as_mut_ptr(), bytes.len()) }
        }
    }
}

impl Drop for Cipher {
    fn drop(&mut self) {
        // SAFETY: uniquely owned, non-null result of rqbit_rc4_start.
        unsafe { rqbit_rc4_free(self.0.as_ptr()) }
    }
}
