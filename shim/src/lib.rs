//! PKCS#11 shim that shows a "touch your security key" prompt while a signature is in progress.
//!
//! ssh-agent (through ssh-pkcs11-helper) loads this library in place of the real PKCS#11 module.
//! `C_GetFunctionList` loads the real module, copies its function list and swaps in wrappers for
//! `C_Sign` and `C_SignFinal`; every other call goes straight to the real module. Each wrapper
//! starts the notifier, calls through, and kills the notifier when the call returns, which is when
//! the key has been touched.

#![allow(non_snake_case)]

use std::io::{self, Write};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::OnceLock;

use cryptoki_sys::{
    CK_BYTE, CK_FUNCTION_LIST, CK_RV, CK_SESSION_HANDLE, CK_ULONG, CKR_ARGUMENTS_BAD,
    CKR_FUNCTION_NOT_SUPPORTED, CKR_GENERAL_ERROR, CKR_OK,
};

/// The real PKCS#11 module. Fixed at build time on purpose: reading it from the environment or a
/// file would let anything that can reach the agent socket load arbitrary code, which is exactly
/// what ssh-agent's `-P` allowlist is there to stop.
const REAL_MODULE: &str = match option_env!("PKCS11_TOUCH_NOTIFY_MODULE") {
    Some(path) => path,
    None => "/opt/homebrew/lib/libykcs11.dylib",
};

/// The prompt program, fixed at build time for the same reason as `REAL_MODULE`.
const NOTIFIER: &str = match option_env!("PKCS11_TOUCH_NOTIFY_NOTIFIER") {
    Some(path) => path,
    None => concat!(env!("HOME"), "/.local/libexec/pkcs11-touch-notifier"),
};

struct Shim {
    real: &'static CK_FUNCTION_LIST,
    notifier: PathBuf,
    /// The real list with our wrappers swapped in; this is what callers get.
    list: CK_FUNCTION_LIST,
}

static SHIM: OnceLock<Shim> = OnceLock::new();

/// Wraps `real` (once per process; later calls return the first list) and returns the function
/// list to hand to callers. Public only so the integration tests can install a fake module.
#[doc(hidden)]
pub fn install(real: &'static CK_FUNCTION_LIST, notifier: PathBuf) -> &'static CK_FUNCTION_LIST {
    &SHIM
        .get_or_init(|| {
            let mut list = *real;
            list.C_GetFunctionList = Some(C_GetFunctionList);
            if real.C_Sign.is_some() {
                list.C_Sign = Some(sign);
            }
            if real.C_SignFinal.is_some() {
                list.C_SignFinal = Some(sign_final);
            }
            Shim {
                real,
                notifier,
                list,
            }
        })
        .list
}

/// The PKCS#11 entry point ssh-pkcs11-helper looks up with `dlsym`.
///
/// # Safety
///
/// `list` must be null or valid for writes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn C_GetFunctionList(list: *mut *mut CK_FUNCTION_LIST) -> CK_RV {
    if list.is_null() {
        return CKR_ARGUMENTS_BAD;
    }
    let wrapped = catch_unwind(|| match SHIM.get() {
        Some(shim) => Ok(&shim.list),
        None => load_real().map(|real| install(real, PathBuf::from(NOTIFIER))),
    });
    match wrapped {
        Ok(Ok(wrapped)) => {
            // SAFETY: `list` is non-null and the caller guarantees it is valid for writes.
            // PKCS#11 hands the list out as `*mut`, but callers must not modify it.
            unsafe { *list = std::ptr::from_ref(wrapped).cast_mut() };
            CKR_OK
        }
        Ok(Err(err)) => {
            log(&err);
            CKR_GENERAL_ERROR
        }
        Err(_) => CKR_GENERAL_ERROR,
    }
}

fn load_real() -> Result<&'static CK_FUNCTION_LIST, String> {
    // SAFETY: loading runs the module's initialisers. REAL_MODULE is fixed at build time and is
    // the module ssh-agent would otherwise load directly, so it is trusted to the same degree.
    let lib = unsafe { libloading::Library::new(REAL_MODULE) }
        .map_err(|err| format!("loading {REAL_MODULE}: {err}"))?;
    // Never unloaded: the function list we return points into the module.
    let lib: &'static libloading::Library = Box::leak(Box::new(lib));

    type GetFunctionList = unsafe extern "C" fn(*mut *mut CK_FUNCTION_LIST) -> CK_RV;
    // SAFETY: every PKCS#11 module exports C_GetFunctionList with this signature.
    let get = unsafe { lib.get::<GetFunctionList>(b"C_GetFunctionList\0") }
        .map_err(|err| format!("{REAL_MODULE}: {err}"))?;
    let mut real = std::ptr::null_mut();
    // SAFETY: `real` is a valid out-pointer for the call.
    let rv = unsafe { (*get)(&raw mut real) };
    if rv != CKR_OK || real.is_null() {
        return Err(format!("{REAL_MODULE}: C_GetFunctionList returned {rv:#x}"));
    }
    // SAFETY: the module returned a non-null pointer to its function list, which stays valid while
    // the module is loaded, and the module is never unloaded (leaked above).
    Ok(unsafe { &*real })
}

unsafe extern "C" fn sign(
    session: CK_SESSION_HANDLE,
    data: *mut CK_BYTE,
    data_len: CK_ULONG,
    signature: *mut CK_BYTE,
    signature_len: *mut CK_ULONG,
) -> CK_RV {
    let Some(shim) = SHIM.get() else {
        return CKR_GENERAL_ERROR;
    };
    let Some(real) = shim.real.C_Sign else {
        return CKR_FUNCTION_NOT_SUPPORTED;
    };
    let _prompt = shim.prompt(signature);
    // SAFETY: the arguments pass through unchanged, so the caller's guarantees carry over.
    unsafe { real(session, data, data_len, signature, signature_len) }
}

unsafe extern "C" fn sign_final(
    session: CK_SESSION_HANDLE,
    signature: *mut CK_BYTE,
    signature_len: *mut CK_ULONG,
) -> CK_RV {
    let Some(shim) = SHIM.get() else {
        return CKR_GENERAL_ERROR;
    };
    let Some(real) = shim.real.C_SignFinal else {
        return CKR_FUNCTION_NOT_SUPPORTED;
    };
    let _prompt = shim.prompt(signature);
    // SAFETY: the arguments pass through unchanged, so the caller's guarantees carry over.
    unsafe { real(session, signature, signature_len) }
}

impl Shim {
    /// Starts the prompt for a signing call, unless it only asks for the signature length (null
    /// buffer), which never touches the key. Signing goes ahead even if the prompt can't start.
    fn prompt(&self, signature: *mut CK_BYTE) -> Option<Prompt> {
        if signature.is_null() {
            return None;
        }
        catch_unwind(AssertUnwindSafe(|| Prompt::start(&self.notifier)))
            .ok()
            .flatten()
    }
}

/// A running notifier; killed and reaped when dropped.
struct Prompt(Child);

impl Prompt {
    fn start(notifier: &Path) -> Option<Self> {
        // stdin and stdout are ssh-pkcs11-helper's channel to ssh-agent: the notifier must not
        // inherit them. stderr is kept so its errors land in the agent's log.
        let child = Command::new(notifier)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .spawn();
        match child {
            Ok(child) => Some(Self(child)),
            Err(err) => {
                log(&format!("starting {}: {err}", notifier.display()));
                None
            }
        }
    }
}

impl Drop for Prompt {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// Writes to stderr without `eprintln!`, which panics if the write fails.
fn log(msg: &str) {
    let _ = writeln!(io::stderr(), "pkcs11-touch-notify: {msg}");
}
