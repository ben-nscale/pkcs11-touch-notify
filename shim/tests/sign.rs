//! Runs the wrappers against a fake module whose signing calls take a while, standing in for a key
//! waiting for a touch. The fake notifier records its pid, so we can check it ran during the call
//! and was gone afterwards, and what its stdin and stdout were connected to.
//!
//! One #[test] runs every case in order: the shim is installed once per process, and the cases
//! share the notifier's pid file.

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use cryptoki_sys::{CK_BYTE, CK_FUNCTION_LIST, CK_RV, CK_SESSION_HANDLE, CK_ULONG, CKR_OK};

const SIGNATURE_LEN: CK_ULONG = 4;

static PID_FILE: OnceLock<PathBuf> = OnceLock::new();
/// Device names of the notifier's stdin and stdout, one per line.
static STDIO_FILE: OnceLock<PathBuf> = OnceLock::new();
/// Set by the fake module if the notifier was running while it "waited for the touch".
static PROMPT_SEEN: AtomicBool = AtomicBool::new(false);

/// Fake signing: a length query returns at once; a real one waits for the notifier to start.
fn fake_signing(signature: *mut CK_BYTE, signature_len: *mut CK_ULONG) -> CK_RV {
    if !signature.is_null() {
        PROMPT_SEEN.store(wait_for_notifier(), Ordering::SeqCst);
    }
    // SAFETY: the test always passes a valid length pointer.
    unsafe { *signature_len = SIGNATURE_LEN };
    CKR_OK
}

unsafe extern "C" fn fake_sign(
    _session: CK_SESSION_HANDLE,
    _data: *mut CK_BYTE,
    _data_len: CK_ULONG,
    signature: *mut CK_BYTE,
    signature_len: *mut CK_ULONG,
) -> CK_RV {
    fake_signing(signature, signature_len)
}

unsafe extern "C" fn fake_sign_final(
    _session: CK_SESSION_HANDLE,
    signature: *mut CK_BYTE,
    signature_len: *mut CK_ULONG,
) -> CK_RV {
    fake_signing(signature, signature_len)
}

fn wait_for_notifier() -> bool {
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if let Some(pid) = notifier_pid() {
            return is_running(&pid);
        }
        thread::sleep(Duration::from_millis(20));
    }
    false
}

fn notifier_pid() -> Option<String> {
    let pid = fs::read_to_string(PID_FILE.get()?).ok()?;
    let pid = pid.trim();
    (!pid.is_empty()).then(|| pid.to_owned())
}

fn is_running(pid: &str) -> bool {
    Command::new("kill")
        .args(["-0", pid])
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

fn reset() {
    let _ = fs::remove_file(PID_FILE.get().unwrap());
    let _ = fs::remove_file(STDIO_FILE.get().unwrap());
    PROMPT_SEEN.store(false, Ordering::SeqCst);
}

/// Installs the shim over the fake module, with a notifier script that records its stdio and pid.
fn setup() -> &'static CK_FUNCTION_LIST {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("sign");
    fs::create_dir_all(&dir).unwrap();
    let pid_file = dir.join("notifier.pid");
    let stdio_file = dir.join("notifier.stdio");
    let notifier = dir.join("notifier.sh");
    // `3>&1` keeps the script's own stdout on fd 3 before stat's stdout goes to the file. The pid
    // is written last, so the stdio file is complete once the pid file exists.
    fs::write(
        &notifier,
        format!(
            "#!/bin/sh\nstat -L -f %Sr /dev/fd/0 /dev/fd/3 3>&1 > '{}'\necho $$ > '{}'\nexec sleep 30\n",
            stdio_file.display(),
            pid_file.display()
        ),
    )
    .unwrap();
    fs::set_permissions(&notifier, fs::Permissions::from_mode(0o755)).unwrap();
    PID_FILE.set(pid_file).unwrap();
    STDIO_FILE.set(stdio_file).unwrap();

    let fake = Box::leak(Box::new(CK_FUNCTION_LIST {
        C_Sign: Some(fake_sign),
        C_SignFinal: Some(fake_sign_final),
        ..Default::default()
    }));
    pkcs11_touch_notify::install(fake, notifier)
}

/// Asserts the notifier ran during the call with stdin and stdout on /dev/null, and was killed
/// when the call returned.
fn assert_prompted() {
    assert!(
        PROMPT_SEEN.load(Ordering::SeqCst),
        "notifier was not running during the call"
    );
    let pid = notifier_pid().expect("notifier never started");
    assert!(
        !is_running(&pid),
        "notifier {pid} still running after the call"
    );
    let stdio = fs::read_to_string(STDIO_FILE.get().unwrap()).unwrap();
    assert_eq!(
        stdio, "null\nnull\n",
        "notifier stdin/stdout are not /dev/null"
    );
}

#[test]
fn signing_shows_the_prompt_only_while_waiting() {
    let list = setup();
    let mut data = *b"data";
    let mut signature = [0u8; SIGNATURE_LEN as usize];
    let mut len = SIGNATURE_LEN;

    // C_Sign with a buffer: prompts.
    reset();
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
    assert_prompted();

    // C_SignFinal with a buffer: prompts.
    reset();
    // SAFETY: valid buffer and length pointer for the fake module.
    let rv = unsafe { list.C_SignFinal.unwrap()(1, signature.as_mut_ptr(), &raw mut len) };
    assert_eq!(rv, CKR_OK);
    assert_prompted();

    // Length query (null buffer): no prompt.
    reset();
    // SAFETY: a null signature buffer is the PKCS#11 length query; the length pointer is valid.
    let rv = unsafe {
        list.C_Sign.unwrap()(1, data.as_mut_ptr(), 4, std::ptr::null_mut(), &raw mut len)
    };
    assert_eq!(rv, CKR_OK);
    assert_eq!(len, SIGNATURE_LEN);
    assert!(
        notifier_pid().is_none(),
        "length query started the notifier"
    );

    // The exported entry point and the list's own C_GetFunctionList both return the wrapped list.
    for get in [
        pkcs11_touch_notify::C_GetFunctionList,
        list.C_GetFunctionList.unwrap(),
    ] {
        let mut got = std::ptr::null_mut();
        // SAFETY: `got` is a valid out-pointer.
        assert_eq!(unsafe { get(&raw mut got) }, CKR_OK);
        assert!(std::ptr::eq(got, list));
    }
}
