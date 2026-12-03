//! Signing must still work when the notifier can't be started. A separate test binary, because
//! the shim is installed once per process.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};

use cryptoki_sys::{CK_BYTE, CK_FUNCTION_LIST, CK_RV, CK_SESSION_HANDLE, CK_ULONG, CKR_OK};

static SIGNED: AtomicBool = AtomicBool::new(false);

unsafe extern "C" fn fake_sign(
    _session: CK_SESSION_HANDLE,
    _data: *mut CK_BYTE,
    _data_len: CK_ULONG,
    _signature: *mut CK_BYTE,
    _signature_len: *mut CK_ULONG,
) -> CK_RV {
    SIGNED.store(true, Ordering::SeqCst);
    CKR_OK
}

#[test]
fn signing_works_without_a_notifier() {
    let fake = Box::leak(Box::new(CK_FUNCTION_LIST {
        C_Sign: Some(fake_sign),
        ..Default::default()
    }));
    let list = pkcs11_touch_notify::install(fake, PathBuf::from("/nonexistent/notifier"));

    let mut data = *b"data";
    let mut signature = [0u8; 4];
    let mut len: CK_ULONG = 4;
    // SAFETY: valid buffers and length pointer for the fake module.
    let rv = unsafe {
        list.C_Sign.unwrap()(
            1,
            data.as_mut_ptr(),
            4,
            signature.as_mut_ptr(),
            &raw mut len,
        )
    };
    assert_eq!(rv, CKR_OK);
    assert!(SIGNED.load(Ordering::SeqCst), "real C_Sign was not called");
    // A module without C_SignFinal keeps it unset rather than getting a wrapper.
    assert!(list.C_SignFinal.is_none());
}
