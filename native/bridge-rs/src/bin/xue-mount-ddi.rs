//! xue Mac-side DDI mount CLI: opens the developer tunnel over USB and
//! personalizes + mounts the developer disk image through cryptexd.
//! The image files must already be downloaded (and SHA-384 verified) into
//! <ddi_dir> — see the plan: they come from the doronz88/DeveloperDiskImage
//! mirror at run time and are never shipped in the app.

use idevice::pairing_file::PairingFile;
use xue_bridge::device::Device;

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let mut args = std::env::args().skip(1);
    let udid = args.next().expect("usage: xue-mount-ddi <udid> <ddi_dir>");
    let ddi_dir = args.next().expect("usage: xue-mount-ddi <udid> <ddi_dir>");

    let pairing_path = format!(
        "{home}/tools/xue-pairing/{udid}.plist",
        home = std::env::var("HOME").expect("HOME set")
    );
    let pairing = PairingFile::read_from_file(&pairing_path)
        .expect("pairing record missing; run xue-pair first");

    let mut device = Device::open_over_usb(&udid, pairing, std::time::Duration::from_secs(20))
        .await
        .expect("developer tunnel failed to open");

    if device.developer_services_mounted() {
        println!("already mounted: testmanagerd and dtservicehub are served");
        return;
    }

    println!("services present but image not mounted; mounting from {ddi_dir} …");
    xue_bridge::ddi::mount(&mut device, &ddi_dir)
        .await
        .expect("mount failed");
    println!("mount request completed; re-open the tunnel to see testmanagerd");
}
