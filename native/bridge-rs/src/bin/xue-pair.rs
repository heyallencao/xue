//! xue Mac-side pairing CLI. Reads the trust the iPhone already has with
//! this computer through usbmuxd (user space, no sudo), verifies it against
//! lockdown, and writes the pairing record for import into the app.
//! Falls back to an interactive pair (the phone shows the Trust dialog) only
//! when no existing record verifies.
//!
//! Mechanism reference: Poki Setup's pairing flow (AGPL) — this
//! implementation is original, built on the MIT idevice library.

use idevice::{
    pairing_file::PairingFile,
    provider::UsbmuxdProvider,
    services::lockdown::LockdownClient,
    usbmuxd::UsbmuxdAddr,
    IdeviceService,
};

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let mut args = std::env::args().skip(1);
    let udid = args.next().expect("usage: xue-pair <udid> <output.plist>");
    let output = args.next().expect("usage: xue-pair <udid> <output.plist>");

    let mut mux = UsbmuxdAddr::default()
        .connect(1)
        .await
        .expect("usbmuxd connect failed (is a device plugged in?)");
    let devices = mux
        .get_devices()
        .await
        .expect("usbmuxd device listing failed");
    let device = devices
        .iter()
        .find(|device| device.udid == udid)
        .unwrap_or_else(|| panic!("device {udid} not attached via usbmuxd"));

    let provider = UsbmuxdProvider {
        addr: UsbmuxdAddr::default(),
        tag: 2,
        udid: device.udid.clone(),
        device_id: device.device_id,
        label: "xue".to_string(),
    };

    // The phone usually already trusts this computer (created by Xcode
    // pairing). usbmuxd hands that record to any user-space client.
    if let Ok(record) = mux.get_pair_record(&udid).await {
        match LockdownClient::connect(&provider).await {
            Ok(mut lockdown) => match lockdown.start_session(&record).await {
                Ok(_) => {
                    save(record, &output, &udid, "existing trust verified");
                    return;
                }
                Err(error) => eprintln!("existing record did not verify ({error}); pairing anew"),
            },
            Err(error) => eprintln!("lockdown connect failed ({error}); pairing anew"),
        }
    }

    let system_buid = mux
        .get_buid()
        .await
        .expect("usbmuxd BUID request failed");
    let host_id = format!("xue-{}", std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .expect("clock before epoch")
        .as_millis());
    let mut lockdown = LockdownClient::connect(&provider)
        .await
        .expect("lockdown connect failed");
    println!("Waiting for the iPhone: tap Trust, then enter the passcode.");
    let mut record = lockdown
        .pair(host_id, system_buid, Some("xue"))
        .await
        .expect("pairing failed (Trust dialog declined or timed out)");
    record.udid = Some(udid.clone());
    let mut check = LockdownClient::connect(&provider)
        .await
        .expect("lockdown connect failed");
    check
        .start_session(&record)
        .await
        .expect("fresh record did not verify");
    save(record, &output, &udid, "new pairing created");
}

fn save(record: PairingFile, output: &str, udid: &str, note: &str) {
    let bytes = record.serialize().expect("record serialization failed");
    std::fs::write(output, &bytes).expect("writing the record failed");
    println!("{note}: record for {udid} written to {output} ({} bytes)", bytes.len());
    println!("Keep this file out of any repository: it contains the host private key.");
}
