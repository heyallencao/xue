//! USB developer-service helpers. The launcher design references Poki.
//! Device protocol support comes from idevice.

pub mod ddi;
pub mod device;

/// One failed step of opening the phone's developer tunnel, with the stage
/// name so callers can tell a refused pairing from a dead tunnel.
#[derive(Debug)]
pub struct BridgeError {
    pub stage: &'static str,
    pub detail: String,
}

impl std::fmt::Display for BridgeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} failed: {}", self.stage, self.detail)
    }
}

use std::ffi::{c_char, CStr, CString};

pub fn version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}

/// C-ABI: component version string (leaked; called once).
#[no_mangle]
pub extern "C" fn xue_bridge_version() -> *const c_char {
    CString::new(version()).expect("version is ASCII").into_raw()
}

/// C-ABI: reports whether the mounted developer services are served.
/// `services_json` is a newline-separated list of service names.
#[no_mangle]
pub extern "C" fn xue_services_offer_mounted(services_json: *const c_char) -> bool {
    if services_json.is_null() {
        return false;
    }
    let text = unsafe { CStr::from_ptr(services_json) }.to_string_lossy();
    for marker in device::MOUNTED_MARKERS {
        if !text.lines().any(|line| line.trim() == marker) {
            return false;
        }
    }
    true
}
