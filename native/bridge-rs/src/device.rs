//! USB connection to developer services through the idevice library.

use crate::BridgeError;
use idevice::core_device_proxy::CoreDeviceProxy;
use idevice::pairing_file::PairingFile;
use idevice::provider::UsbmuxdProvider;
use idevice::rsd::RsdHandshake;
use idevice::IdeviceService as _;
use idevice::tcp::handle::AdapterHandle;
use idevice::usbmuxd::UsbmuxdAddr;
use std::net::IpAddr;
use std::time::Duration;

pub const MOUNTED_MARKERS: [&str; 2] = [
    "com.apple.instruments.dtservicehub",
    "com.apple.dt.testmanagerd.remote",
];

pub struct Device {
    pub adapter: AdapterHandle,
    pub rsd: RsdHandshake,
}

impl Device {
    /// Opens the developer tunnel from this Mac over USB.
    pub async fn open_over_usb(
        udid: &str,
        _pairing_file: PairingFile,
        timeout: Duration,
    ) -> Result<Device, BridgeError> {
        match tokio::time::timeout(timeout, Self::open_inner_over_usb(udid, _pairing_file)).await {
            Ok(result) => result,
            Err(_) => Err(BridgeError {
                stage: "open",
                detail: format!("developer services did not answer within {} s", timeout.as_secs()),
            }),
        }
    }

    async fn open_inner_over_usb(udid: &str, _pairing_file: PairingFile) -> Result<Device, BridgeError> {
        let mut mux = UsbmuxdAddr::default().connect(1).await.map_err(|e| BridgeError {
            stage: "usbmuxd",
            detail: e.to_string(),
        })?;
        let devices = mux.get_devices().await.map_err(|e| BridgeError {
            stage: "usbmuxd",
            detail: e.to_string(),
        })?;
        let device = devices
            .iter()
            .find(|device| device.udid == udid)
            .ok_or_else(|| BridgeError { stage: "usbmuxd", detail: "device not attached".into() })?;
        let provider = UsbmuxdProvider {
            addr: UsbmuxdAddr::default(),
            tag: 3,
            udid: device.udid.clone(),
            device_id: device.device_id,
            label: "xue".to_string(),
        };
        let proxy = CoreDeviceProxy::connect(&provider).await.map_err(|e| BridgeError {
            stage: "core-device-proxy",
            detail: e.to_string(),
        })?;
        let client_ip: IpAddr = proxy.tunnel_info().client_address.parse().map_err(|e| BridgeError {
            stage: "tunnel",
            detail: format!("client address: {e}"),
        })?;
        let server_ip: IpAddr = proxy.tunnel_info().server_address.parse().map_err(|e| BridgeError {
            stage: "tunnel",
            detail: format!("server address: {e}"),
        })?;
        let rsd_port = proxy.tunnel_info().server_rsd_port;
        let mtu = proxy.tunnel_info().mtu as usize;
        let _ = (client_ip, server_ip);
        let mut adapter = proxy
            .create_software_tunnel()
            .map_err(|e| BridgeError { stage: "tunnel", detail: e.to_string() })?;
        adapter.set_mss(mtu.clamp(1280, 8192) - 60);
        let mut adapter = adapter.to_async_handle();
        let stream = adapter.connect(rsd_port).await.map_err(|e| BridgeError {
            stage: "rsd",
            detail: e.to_string(),
        })?;
        let rsd = RsdHandshake::new(stream).await.map_err(|e| BridgeError {
            stage: "rsd",
            detail: e.to_string(),
        })?;
        Ok(Device { adapter, rsd })
    }

    /// True when testmanagerd and dtservicehub are served: only the case with
    /// a mounted developer disk image offers them.
    pub fn developer_services_mounted(&self) -> bool {
        MOUNTED_MARKERS.iter().all(|name| self.rsd.services.contains_key(*name))
    }
}
