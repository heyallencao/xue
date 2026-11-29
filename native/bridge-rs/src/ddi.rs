//! The developer disk image. The phone serves testmanagerd and dtservicehub
//! only while it is mounted; it stays mounted until the phone restarts.
//! Installed as a Cryptex1 cryptex through cryptexd, which personalizes it
//! with Apple's signing server (TSS) — the first mount after a restart needs
//! the internet. The image files are downloaded separately (Swift side, from
//! the doronz88/DeveloperDiskImage mirror with SHA-384 verification) and are
//! never shipped inside the app.

use crate::device::Device;
use crate::BridgeError;
use idevice::services::cryptexd::{install_ddi, Cryptex1Assets};
use std::path::Path;

pub const DDI_FILES: [&str; 5] = [
    "BuildManifest.plist",
    "Image.dmg",
    "Image.dmg.trustcache",
    "Image.dmg.cryptex_info",
    "Image.dmg.root_hash",
];

pub fn files_present(dir: &str) -> bool {
    !dir.is_empty() && DDI_FILES.iter().all(|name| Path::new(dir).join(name).is_file())
}

/// Personalizes and mounts the image end to end over the open developer
/// tunnel. The caller must re-open its tunnel afterwards: the services list
/// it was opened with is fixed at that moment.
pub async fn mount(device: &mut Device, dir: &str) -> Result<(), BridgeError> {
    if !files_present(dir) {
        return Err(BridgeError {
            stage: "ddi",
            detail: "image files missing; download them first".into(),
        });
    }
    let assets = Cryptex1Assets::load(dir).await.map_err(|e| BridgeError {
        stage: "ddi",
        detail: format!("unreadable image bundle: {e}"),
    })?;
    install_ddi(&mut device.adapter, &mut device.rsd, &assets)
        .await
        .map(|_| ())
        .map_err(|e| BridgeError { stage: "ddi", detail: e.to_string() })
}
