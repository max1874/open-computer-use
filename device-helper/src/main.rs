use std::ffi::CString;
use std::io::Read;
use std::os::unix::io::RawFd;
use std::path::Path;
use std::time::Duration;

use idevice::{
    IdeviceService, ReadWrite, RemoteXpcClient, RsdService,
    core_device::{
        CallInfoBlob, DisplayServiceClient, ImageFormat, OrientationServiceClient,
        RotationDirection, ScreenCaptureServiceClient, build_screen_audio_offer,
        build_screen_video_offer, build_start_audio_parameters, build_start_video_parameters,
        hid::{
            ButtonState, IndigoHidClient, KeyboardUsage, MainKeyboardService,
            TOUCHSCREEN_STATE_CONTACT, TOUCHSCREEN_STATE_RELEASE, TouchscreenContact,
            UniversalHidServiceClient,
        },
    },
    core_device_proxy::CoreDeviceProxy,
    provider::IdeviceProvider,
    rsd::RsdHandshake,
    tcp::handle::AdapterHandle,
    usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdConnection},
    xpc::{Dictionary as XpcDictionary, XPCObject},
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::task::JoinHandle;

/// Device Hub sends 140 for screen sharing; higher masks make media negotiation fail.
const CLIENT_SUPPORTED_FEATURES: u64 = 140;
/// backboardd needs a brief settle window after displayservice starts before it
/// routes synthetic HID events from dtuhidd.
const HID_AUTH_SETTLE_MS: u64 = 350;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const STEP_TIMEOUT: Duration = Duration::from_secs(20);
const PARENT_POLL_MS: u64 = 100;
const HID_MODIFIER_MIN: u16 = 0xE0;
const HID_MODIFIER_MAX: u16 = 0xE7;

const NAMED_BUTTONS: &[(&str, u64, u64, u64)] = &[
    ("home", 0x0C, 0x40, 80),
    ("power", 0x0C, 0x30, 200),
    ("lock", 0x0C, 0x30, 200),
    ("side-button", 0x0C, 0x30, 200),
    ("volume-up", 0x0C, 0xE9, 80),
    ("volume-down", 0x0C, 0xEA, 80),
    ("mute", 0x0C, 0xE2, 80),
    ("siri", 0x0C, 0xCF, 1200),
];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Request {
    udid: String,
    steps: Vec<Step>,
    #[serde(default)]
    continue_on_error: bool,
}

#[derive(Deserialize, Clone, Copy, PartialEq, Eq, Default)]
#[serde(rename_all = "lowercase")]
enum CoordSpace {
    #[default]
    Pixels,
    Normalized,
    Raw,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "kebab-case")]
enum Step {
    Info,
    Screenshot {
        output: String,
        #[serde(default)]
        format: Option<String>,
    },
    Tap {
        x: f64,
        y: f64,
        #[serde(default)]
        space: CoordSpace,
        #[serde(default, rename = "holdMs")]
        hold_ms: Option<u64>,
        #[serde(default)]
        count: Option<u32>,
        #[serde(default)]
        touches: Option<u32>,
    },
    Touch {
        x: f64,
        y: f64,
        #[serde(default)]
        space: CoordSpace,
        #[serde(rename = "delayMs")]
        delay_ms: u64,
    },
    Swipe {
        #[serde(rename = "startX")]
        start_x: f64,
        #[serde(rename = "startY")]
        start_y: f64,
        #[serde(rename = "endX")]
        end_x: f64,
        #[serde(rename = "endY")]
        end_y: f64,
        #[serde(default)]
        space: CoordSpace,
        #[serde(default, rename = "durationMs")]
        duration_ms: Option<u64>,
        #[serde(default)]
        steps: Option<u32>,
    },
    Drag {
        #[serde(rename = "startX")]
        start_x: f64,
        #[serde(rename = "startY")]
        start_y: f64,
        #[serde(rename = "endX")]
        end_x: f64,
        #[serde(rename = "endY")]
        end_y: f64,
        #[serde(default)]
        space: CoordSpace,
        #[serde(default, rename = "durationMs")]
        duration_ms: Option<u64>,
        #[serde(default)]
        steps: Option<u32>,
        #[serde(default, rename = "holdMs")]
        hold_ms: Option<u64>,
    },
    Type {
        text: String,
    },
    Key {
        usage: u16,
        #[serde(default)]
        modifiers: Vec<u16>,
        #[serde(default, rename = "holdMs")]
        hold_ms: Option<u64>,
    },
    Button {
        name: String,
        #[serde(default, rename = "durationMs")]
        duration_ms: Option<u64>,
    },
    Rotate {
        direction: String,
    },
    Sleep {
        #[serde(rename = "durationMs")]
        duration_ms: u64,
    },
}

impl Step {
    fn op_name(&self) -> &'static str {
        match self {
            Step::Info => "info",
            Step::Screenshot { .. } => "screenshot",
            Step::Tap { .. } => "tap",
            Step::Touch { .. } => "touch",
            Step::Swipe { .. } => "swipe",
            Step::Drag { .. } => "drag",
            Step::Type { .. } => "type",
            Step::Key { .. } => "key",
            Step::Button { .. } => "button",
            Step::Rotate { .. } => "rotate",
            Step::Sleep { .. } => "sleep",
        }
    }

    fn needs_hid_auth(&self) -> bool {
        matches!(
            self,
            Step::Tap { .. }
                | Step::Touch { .. }
                | Step::Swipe { .. }
                | Step::Drag { .. }
                | Step::Type { .. }
                | Step::Key { .. }
                | Step::Button { .. }
        )
    }
}

#[derive(Serialize)]
struct DeviceEntry {
    udid: String,
    #[serde(rename = "deviceId")]
    device_id: u32,
    #[serde(rename = "connectionType")]
    connection_type: String,
}

#[derive(Serialize)]
struct Response {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    results: Option<Vec<Value>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<ErrorDetail>,
}

#[derive(Serialize)]
struct ErrorDetail {
    message: String,
    delivery: &'static str,
}

struct HelperError {
    message: String,
    delivery: &'static str,
}

impl HelperError {
    fn refused(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            delivery: "not_delivered",
        }
    }

    fn uncertain(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            delivery: "delivery_uncertain",
        }
    }
}

/// Exclusive per-UDID file lock owned directly by `ocu-device`, held from before
/// connecting to `CoreDeviceProxy` until after `Session::teardown` finishes.
/// Keeping the lease in the process that performs device I/O guarantees no
/// second command can collide on the device even if the parent CLI dies.
struct DeviceLock {
    fd: RawFd,
}

impl DeviceLock {
    fn acquire(udid: &str) -> Result<Self, HelperError> {
        let safe: String = udid
            .bytes()
            .map(|b| {
                if b.is_ascii_alphanumeric() {
                    (b as char).to_string()
                } else {
                    format!("%{b:02X}")
                }
            })
            .collect();
        let uid = unsafe { libc::geteuid() };
        let path = format!("/private/tmp/open-computer-use-{uid}-device-{safe}.lock");
        let cpath = CString::new(path)
            .map_err(|_| HelperError::refused("invalid device UDID for lock path"))?;
        let fd = unsafe {
            libc::open(
                cpath.as_ptr(),
                libc::O_CREAT | libc::O_RDWR | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                0o600,
            )
        };
        if fd < 0 {
            return Err(HelperError::refused("could not open the physical device lease"));
        }
        let rc = unsafe { libc::flock(fd, libc::LOCK_EX | libc::LOCK_NB) };
        if rc != 0 {
            unsafe { libc::close(fd) };
            return Err(HelperError::refused(
                "another command is currently using this device; run commands on one device one after another",
            ));
        }
        Ok(Self { fd })
    }
}

impl Drop for DeviceLock {
    fn drop(&mut self) {
        unsafe {
            libc::close(self.fd);
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ScreenOrientation {
    Portrait,
    PortraitUpsideDown,
    LandscapeLeft,
    LandscapeRight,
}

impl ScreenOrientation {
    fn from_wire(s: &str) -> Option<Self> {
        match s {
            "portrait" => Some(Self::Portrait),
            "portraitUpsideDown" => Some(Self::PortraitUpsideDown),
            "landscapeLeft" => Some(Self::LandscapeLeft),
            "landscapeRight" => Some(Self::LandscapeRight),
            _ => None,
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Portrait => "portrait",
            Self::PortraitUpsideDown => "portraitUpsideDown",
            Self::LandscapeLeft => "landscapeLeft",
            Self::LandscapeRight => "landscapeRight",
        }
    }

    fn is_landscape(self) -> bool {
        matches!(self, Self::LandscapeLeft | Self::LandscapeRight)
    }

    /// The screenshot and display coordinates are oriented to how the user sees
    /// the screen, whereas `mainTouchscreen` HID reports are always in native
    /// portrait sensor coordinates (0..65535).
    fn displayed_to_native(self, dx: f64, dy: f64) -> (f64, f64) {
        match self {
            Self::Portrait => (dx, dy),
            Self::PortraitUpsideDown => (1.0 - dx, 1.0 - dy),
            Self::LandscapeLeft => (1.0 - dy, dx),
            Self::LandscapeRight => (dy, 1.0 - dx),
        }
    }
}

struct OrientationInfo {
    orientation: String,
    non_flat: String,
    locked: bool,
}

impl OrientationInfo {
    /// Resolve interface orientation checked against the captured screenshot's
    /// aspect ratio. Never silently assumes portrait for a landscape screen, and
    /// never rotates a portrait-only screenshot because of a sideways sensor reading.
    fn resolve_for_screen(&self, width: u32, height: u32) -> Result<ScreenOrientation, String> {
        let primary = ScreenOrientation::from_wire(&self.orientation);
        let fallback = ScreenOrientation::from_wire(&self.non_flat);
        if width > height {
            if let Some(o) = primary.filter(|o| o.is_landscape()) {
                return Ok(o);
            }
            if let Some(o) = fallback.filter(|o| o.is_landscape()) {
                return Ok(o);
            }
            return Err(format!(
                "screen is landscape ({width}x{height}) but device orientation is '{}' / '{}'; cannot map coordinates safely",
                self.orientation, self.non_flat
            ));
        }
        // Portrait screenshot (height >= width): respect upside-down if reported;
        // otherwise an upright portrait interface uses native portrait coordinates
        // (even if the device sensor reads flat or sideways under orientation lock / portrait-only app).
        if matches!(primary, Some(ScreenOrientation::PortraitUpsideDown))
            || (primary.is_none() && matches!(fallback, Some(ScreenOrientation::PortraitUpsideDown)))
        {
            return Ok(ScreenOrientation::PortraitUpsideDown);
        }
        Ok(ScreenOrientation::Portrait)
    }
}

struct MediaAuthGate {
    client: DisplayServiceClient<Box<dyn ReadWrite>>,
    audio_drain: JoinHandle<()>,
    video_drain: JoinHandle<()>,
}

struct Session {
    adapter: AdapterHandle,
    handshake: RsdHandshake,
    screen_capture: Option<ScreenCaptureServiceClient<Box<dyn ReadWrite>>>,
    media_gate: Option<MediaAuthGate>,
    universal_hid: Option<UniversalHidServiceClient<Box<dyn ReadWrite>>>,
    main_keyboard: Option<MainKeyboardService>,
    indigo_hid: Option<IndigoHidClient<Box<dyn ReadWrite>>>,
    orientation: Option<OrientationServiceClient<Box<dyn ReadWrite>>>,
    screen_pixels: Option<(u32, u32)>,
    screen_orientation: Option<ScreenOrientation>,
    active_touch: Option<(u16, u16)>,
    active_multitouch: Option<Vec<TouchscreenContact>>,
    active_button: Option<(u64, u64)>,
    input_started: bool,
    initial_ppid: libc::pid_t,
}

impl Session {
    async fn connect(udid: &str, initial_ppid: libc::pid_t) -> Result<Self, HelperError> {
        let provider = resolve_usb_provider(udid).await?;
        let proxy = tokio::time::timeout(CONNECT_TIMEOUT, CoreDeviceProxy::connect(&*provider))
            .await
            .map_err(|_| HelperError::refused("timed out connecting to CoreDeviceProxy over USB"))?
            .map_err(|e| {
                HelperError::refused(format!(
                    "CoreDeviceProxy connection failed (check USB cable, device trust, Developer Mode): {e}"
                ))
            })?;
        let rsd_port = proxy.tunnel_info().server_rsd_port;
        let adapter = proxy
            .create_software_tunnel()
            .map_err(|e| HelperError::refused(format!("failed to create software tunnel: {e}")))?;
        let mut adapter = adapter.to_async_handle();
        let stream = tokio::time::timeout(CONNECT_TIMEOUT, adapter.connect(rsd_port))
            .await
            .map_err(|_| HelperError::refused("timed out connecting to RSD service"))?
            .map_err(|e| HelperError::refused(format!("RSD connect failed: {e}")))?;
        let handshake = tokio::time::timeout(CONNECT_TIMEOUT, RsdHandshake::new(stream))
            .await
            .map_err(|_| HelperError::refused("timed out during RSD handshake"))?
            .map_err(|e| HelperError::refused(format!("RSD handshake failed: {e}")))?;
        Ok(Self {
            adapter,
            handshake,
            screen_capture: None,
            media_gate: None,
            universal_hid: None,
            main_keyboard: None,
            indigo_hid: None,
            orientation: None,
            screen_pixels: None,
            screen_orientation: None,
            active_touch: None,
            active_multitouch: None,
            active_button: None,
            input_started: false,
            initial_ppid,
        })
    }

    fn err(&self, message: impl Into<String>) -> HelperError {
        if self.input_started {
            HelperError::uncertain(message)
        } else {
            HelperError::refused(message)
        }
    }

    fn parent_alive(&self) -> bool {
        let now = unsafe { libc::getppid() };
        now == self.initial_ppid && now != 1
    }

    fn check_alive(&self, cancel: &tokio::sync::watch::Receiver<bool>) -> Result<(), HelperError> {
        if *cancel.borrow() || !self.parent_alive() {
            return Err(self.err("cancelled before completion"));
        }
        Ok(())
    }

    async fn sleep_checked(&self, duration: Duration, cancel: &tokio::sync::watch::Receiver<bool>) -> Result<(), HelperError> {
        let deadline = tokio::time::Instant::now() + duration;
        let mut cancel = cancel.clone();
        loop {
            if *cancel.borrow() || !self.parent_alive() {
                return Err(self.err("cancelled before completion"));
            }
            let now = tokio::time::Instant::now();
            if now >= deadline {
                return Ok(());
            }
            let slice = (deadline - now).min(Duration::from_millis(PARENT_POLL_MS));
            tokio::select! {
                _ = tokio::time::sleep(slice) => {}
                _ = cancel.changed() => {
                    return Err(self.err("cancelled before completion"));
                }
            }
        }
    }

    async fn ensure_screen_capture(
        &mut self,
    ) -> Result<&mut ScreenCaptureServiceClient<Box<dyn ReadWrite>>, HelperError> {
        if self.screen_capture.is_none() {
            let client = tokio::time::timeout(
                CONNECT_TIMEOUT,
                ScreenCaptureServiceClient::connect_rsd(&mut self.adapter, &mut self.handshake),
            )
            .await
            .map_err(|_| self.err("timed out connecting to screencaptureservice"))?
            .map_err(|e| self.err(format!("screencaptureservice unavailable: {e}")))?;
            self.screen_capture = Some(client);
        }
        Ok(self.screen_capture.as_mut().unwrap())
    }

    async fn ensure_screen_pixels(&mut self) -> Result<(u32, u32), HelperError> {
        if let Some(dims) = self.screen_pixels {
            return Ok(dims);
        }
        let client = self.ensure_screen_capture().await?;
        let png = tokio::time::timeout(
            STEP_TIMEOUT,
            client.take_screenshot(None, ImageFormat::Png),
        )
        .await
        .map_err(|_| self.err("timed out reading screen dimensions"))?
        .map_err(|e| self.err(format!("failed to read screen dimensions: {e}")))?;
        let dims = png_dimensions(&png)
            .ok_or_else(|| self.err("device screenshot did not contain valid PNG dimensions"))?;
        self.screen_pixels = Some(dims);
        Ok(dims)
    }

    async fn query_orientation_info(&mut self) -> Result<OrientationInfo, HelperError> {
        let port = self
            .handshake
            .services
            .get("com.apple.coredevice.devicecontrol")
            .ok_or_else(|| self.err("devicecontrol service not advertised by device"))?
            .port;
        let stream = tokio::time::timeout(CONNECT_TIMEOUT, self.adapter.connect(port))
            .await
            .map_err(|_| self.err("timed out connecting to devicecontrol"))?
            .map_err(|e| self.err(format!("devicecontrol connect failed: {e}")))?;
        let mut xpc = tokio::time::timeout(
            CONNECT_TIMEOUT,
            RemoteXpcClient::new(Box::new(stream) as Box<dyn ReadWrite>),
        )
        .await
        .map_err(|_| self.err("timed out initializing devicecontrol XPC"))?
        .map_err(|e| self.err(format!("devicecontrol XPC init failed: {e}")))?;
        tokio::time::timeout(CONNECT_TIMEOUT, xpc.do_handshake())
            .await
            .map_err(|_| self.err("timed out during devicecontrol handshake"))?
            .map_err(|e| self.err(format!("devicecontrol handshake failed: {e}")))?;
        let mut payload = XpcDictionary::new();
        payload.insert(
            "currentOrientation".into(),
            XPCObject::Dictionary(XpcDictionary::new()),
        );
        let mut msg = XpcDictionary::new();
        msg.insert(
            "featureIdentifier".into(),
            XPCObject::String("com.apple.coredevice.feature.remote.devicecontrol.orientation".into()),
        );
        msg.insert("messageType".into(), XPCObject::String("OrientationRequest".into()));
        msg.insert("payload".into(), XPCObject::Dictionary(payload));
        tokio::time::timeout(STEP_TIMEOUT, xpc.send_object(msg, true))
            .await
            .map_err(|_| self.err("timed out sending orientation query"))?
            .map_err(|e| self.err(format!("orientation query send failed: {e}")))?;
        let res = tokio::time::timeout(STEP_TIMEOUT, xpc.recv())
            .await
            .map_err(|_| self.err("timed out waiting for orientation reply"))?
            .map_err(|e| self.err(format!("orientation query recv failed: {e}")))?;
        let dict = res
            .as_dictionary()
            .ok_or_else(|| self.err("orientation response was not a dictionary"))?;
        let orientation = dict
            .get("currentDeviceOrientation")
            .and_then(|v| v.as_string())
            .ok_or_else(|| self.err("orientation response missing currentDeviceOrientation"))?
            .to_string();
        let non_flat = dict
            .get("currentDeviceNonFlatOrientation")
            .and_then(|v| v.as_string())
            .ok_or_else(|| self.err("orientation response missing currentDeviceNonFlatOrientation"))?
            .to_string();
        let locked = dict
            .get("currentDeviceOrientationLocked")
            .and_then(|v| v.as_boolean())
            .unwrap_or(false);
        Ok(OrientationInfo {
            orientation,
            non_flat,
            locked,
        })
    }

    async fn ensure_orientation_mode(
        &mut self,
        cancel: &tokio::sync::watch::Receiver<bool>,
    ) -> Result<ScreenOrientation, HelperError> {
        // When a previous input step already ran in a batch, an app transition may
        // have rotated the screen without an explicit `rotate` or `screenshot` step.
        if self.input_started {
            self.screen_orientation = None;
        }
        if let Some(o) = self.screen_orientation {
            return Ok(o);
        }
        self.check_alive(cancel)?;
        let info = self.query_orientation_info().await?;
        self.check_alive(cancel)?;
        // If cached screen dimensions disagree with the fresh orientation's axis
        // after an earlier input step, refresh dimensions from a fresh screenshot.
        if self.input_started {
            if let Some((cw, ch)) = self.screen_pixels {
                if info.resolve_for_screen(cw, ch).is_err() {
                    self.screen_pixels = None;
                }
            }
        }
        let (w, h) = self.ensure_screen_pixels().await?;
        self.check_alive(cancel)?;
        let effective = info
            .resolve_for_screen(w, h)
            .map_err(|m| self.err(m))?;
        self.screen_orientation = Some(effective);
        Ok(effective)
    }

    async fn ensure_media_gate(&mut self, cancel: &tokio::sync::watch::Receiver<bool>) -> Result<(), HelperError> {
        if self.media_gate.is_some() {
            return Ok(());
        }
        let mut client = tokio::time::timeout(
            CONNECT_TIMEOUT,
            DisplayServiceClient::connect_rsd(&mut self.adapter, &mut self.handshake),
        )
        .await
        .map_err(|_| self.err("timed out connecting to displayservice"))?
        .map_err(|e| {
            self.err(format!(
                "displayservice unavailable (Developer Mode and DDI required): {e}"
            ))
        })?;

        let audio_udp = self
            .adapter
            .bind_udp(0)
            .await
            .map_err(|e| self.err(format!("bind_udp(audio) failed: {e}")))?;
        let video_udp = self
            .adapter
            .bind_udp(0)
            .await
            .map_err(|e| self.err(format!("bind_udp(video) failed: {e}")))?;
        let audio_port = audio_udp.local_port();
        let video_port = video_udp.local_port();
        let receiver_ip = self.adapter.host_ip().to_string();
        let sender_ip = self.adapter.peer_ip().to_string();

        // Drain incoming RTP datagrams continuously so jktcp's unbounded channels
        // never buffer full screen video in memory during long batches.
        let audio_drain = tokio::spawn(async move {
            while audio_udp.recv().await.is_ok() {}
        });
        let video_drain = tokio::spawn(async move {
            while video_udp.recv().await.is_ok() {}
        });

        let call_info = CallInfoBlob {
            call_id: 0,
            client_version: 1,
            device_type: "Mac17,7".into(),
            framework_version: "2205.3.1".into(),
            os_version: "25F71".into(),
            device_name: None,
            audio_device_uid: None,
        };
        let session_id = uuid::Uuid::new_v4();

        let audio_call_id = uuid::Uuid::new_v4().to_string().to_uppercase();
        let audio_offer = build_screen_audio_offer(&audio_call_id, &call_info)
            .map_err(|e| self.err(format!("audio offer build failed: {e}")))?;
        let audio_params = build_start_audio_parameters(
            &receiver_ip,
            audio_port,
            &sender_ip,
            50000,
            audio_offer,
            CLIENT_SUPPORTED_FEATURES,
            session_id,
        );
        if let Err(err) = tokio::time::timeout(CONNECT_TIMEOUT, client.start_media_stream(audio_params))
            .await
            .map_err(|_| self.err("timed out starting displayservice audio stream"))
            .and_then(|res| res.map_err(|e| self.err(format!("audio startMediaStream failed: {e}"))))
        {
            audio_drain.abort();
            video_drain.abort();
            return Err(err);
        }

        let video_call_id = uuid::Uuid::new_v4().to_string().to_uppercase();
        let our_ssrc = (uuid::Uuid::new_v4().as_u128() as u32).max(1);
        let video_offer = build_screen_video_offer(&video_call_id, &call_info, our_ssrc)
            .map_err(|e| self.err(format!("video offer build failed: {e}")))?;
        let video_params = build_start_video_parameters(
            &receiver_ip,
            video_port,
            &sender_ip,
            50001,
            video_offer,
            CLIENT_SUPPORTED_FEATURES,
            1,
            session_id,
        );
        if let Err(err) = tokio::time::timeout(CONNECT_TIMEOUT, client.start_media_stream(video_params))
            .await
            .map_err(|_| self.err("timed out starting displayservice video stream"))
            .and_then(|res| {
                res.map_err(|e| self.err(format!("video startMediaStream failed: {e}")))
            })
        {
            let _ = tokio::time::timeout(Duration::from_secs(3), client.stop_media_stream()).await;
            audio_drain.abort();
            video_drain.abort();
            return Err(err);
        }

        self.media_gate = Some(MediaAuthGate {
            client,
            audio_drain,
            video_drain,
        });
        self.sleep_checked(Duration::from_millis(HID_AUTH_SETTLE_MS), cancel)
            .await?;
        Ok(())
    }

    async fn ensure_universal_hid(&mut self, cancel: &tokio::sync::watch::Receiver<bool>) -> Result<(), HelperError> {
        self.ensure_media_gate(cancel).await?;
        if self.universal_hid.is_none() {
            let client = tokio::time::timeout(
                CONNECT_TIMEOUT,
                UniversalHidServiceClient::connect_rsd(&mut self.adapter, &mut self.handshake),
            )
            .await
            .map_err(|_| self.err("timed out connecting to universalhidservice"))?
            .map_err(|e| self.err(format!("universalhidservice unavailable: {e}")))?;
            self.universal_hid = Some(client);
        }
        Ok(())
    }

    async fn ensure_main_keyboard(&mut self, cancel: &tokio::sync::watch::Receiver<bool>) -> Result<(), HelperError> {
        self.ensure_universal_hid(cancel).await?;
        if self.main_keyboard.is_none() {
            let hid = self.universal_hid.as_mut().unwrap();
            let kb = tokio::time::timeout(CONNECT_TIMEOUT, hid.create_main_keyboard())
                .await
                .map_err(|_| self.err("timed out creating virtual mainKeyboard"))?
                .map_err(|e| self.err(format!("failed to create virtual mainKeyboard: {e}")))?;
            self.main_keyboard = Some(kb);
            // Give backboardd a brief moment to attach the new virtual keyboard.
            self.sleep_checked(Duration::from_millis(120), cancel).await?;
        }
        Ok(())
    }

    async fn ensure_indigo(&mut self, cancel: &tokio::sync::watch::Receiver<bool>) -> Result<(), HelperError> {
        self.ensure_media_gate(cancel).await?;
        if self.indigo_hid.is_none() {
            let client = tokio::time::timeout(
                CONNECT_TIMEOUT,
                IndigoHidClient::connect_rsd(&mut self.adapter, &mut self.handshake),
            )
            .await
            .map_err(|_| self.err("timed out connecting to hid.indigo"))?
            .map_err(|e| self.err(format!("hid.indigo unavailable: {e}")))?;
            self.indigo_hid = Some(client);
        }
        Ok(())
    }

    async fn ensure_orientation(&mut self) -> Result<(), HelperError> {
        if self.orientation.is_none() {
            let client = tokio::time::timeout(
                CONNECT_TIMEOUT,
                OrientationServiceClient::connect_rsd(&mut self.adapter, &mut self.handshake),
            )
            .await
            .map_err(|_| self.err("timed out connecting to devicecontrol orientation service"))?
            .map_err(|e| self.err(format!("devicecontrol orientation service unavailable: {e}")))?;
            self.orientation = Some(client);
        }
        Ok(())
    }

    async fn to_hid_point(
        &mut self,
        x: f64,
        y: f64,
        space: CoordSpace,
        cancel: &tokio::sync::watch::Receiver<bool>,
    ) -> Result<(u16, u16), HelperError> {
        match space {
            CoordSpace::Raw => {
                if !(0.0..=65535.0).contains(&x) || !(0.0..=65535.0).contains(&y) {
                    return Err(self.err(format!(
                        "raw coordinates ({x}, {y}) must be between 0 and 65535"
                    )));
                }
                Ok((x.round() as u16, y.round() as u16))
            }
            CoordSpace::Normalized => {
                if !(0.0..=1.0).contains(&x) || !(0.0..=1.0).contains(&y) {
                    return Err(self.err(format!(
                        "normalized coordinates ({x}, {y}) must be between 0.0 and 1.0"
                    )));
                }
                let orient = self.ensure_orientation_mode(cancel).await?;
                let (nx, ny) = orient.displayed_to_native(x, y);
                Ok((
                    (nx * 65535.0).clamp(0.0, 65535.0).round() as u16,
                    (ny * 65535.0).clamp(0.0, 65535.0).round() as u16,
                ))
            }
            CoordSpace::Pixels => {
                let orient = self.ensure_orientation_mode(cancel).await?;
                let (w, h) = self.ensure_screen_pixels().await?;
                let wf = f64::from(w);
                let hf = f64::from(h);
                if !(0.0..=wf).contains(&x) || !(0.0..=hf).contains(&y) {
                    return Err(self.err(format!(
                        "pixel coordinates ({x}, {y}) lie outside screen {w}x{h}"
                    )));
                }
                let dx = x / wf;
                let dy = y / hf;
                let (nx, ny) = orient.displayed_to_native(dx, dy);
                Ok((
                    (nx * 65535.0).clamp(0.0, 65535.0).round() as u16,
                    (ny * 65535.0).clamp(0.0, 65535.0).round() as u16,
                ))
            }
        }
    }

    async fn run_step(
        &mut self,
        step: &Step,
        cancel: &tokio::sync::watch::Receiver<bool>,
    ) -> Result<Value, HelperError> {
        if *cancel.borrow() || !self.parent_alive() {
            return Err(self.err("cancelled before step"));
        }
        match step {
            Step::Info => {
                // Always read fresh dimensions and orientation for `info`.
                self.screen_pixels = None;
                self.screen_orientation = None;
                let (w, h) = self.ensure_screen_pixels().await?;
                let orient_info = self.query_orientation_info().await.ok();
                let resolved_orient = orient_info
                    .as_ref()
                    .and_then(|i| i.resolve_for_screen(w, h).ok());
                self.screen_orientation = resolved_orient;
                let mut surfaces_json = Vec::new();
                if let Ok(Ok(mut hid)) = tokio::time::timeout(
                    CONNECT_TIMEOUT,
                    UniversalHidServiceClient::connect_rsd(&mut self.adapter, &mut self.handshake),
                )
                .await
                {
                    if let Ok(Ok(surfaces)) =
                        tokio::time::timeout(STEP_TIMEOUT, hid.list_connected_services()).await
                    {
                        for s in surfaces {
                            surfaces_json.push(json!({
                                "serviceId": s.service_id,
                                "product": s.product,
                                "usagePage": s.primary_usage_page,
                                "usage": s.primary_usage,
                            }));
                        }
                    }
                }
                let mut out = json!({
                    "pixelWidth": w,
                    "pixelHeight": h,
                    "orientation": resolved_orient
                        .map(|o| o.as_str())
                        .unwrap_or(if w > h { "landscape" } else { "portrait" }),
                    "hidSurfaces": surfaces_json,
                });
                if let Some(info) = orient_info {
                    out["rawOrientation"] = json!(info.orientation);
                    out["nonFlatOrientation"] = json!(info.non_flat);
                    out["orientationLocked"] = json!(info.locked);
                }
                Ok(out)
            }
            Step::Screenshot { output, format } => {
                let img_format = match format.as_deref().unwrap_or("png") {
                    "png" => ImageFormat::Png,
                    "jpeg" | "jpg" => ImageFormat::Jpeg,
                    other => {
                        return Err(self.err(format!(
                            "unsupported screenshot format '{other}'; use png or jpeg"
                        )));
                    }
                };
                let client = self.ensure_screen_capture().await?;
                let data = tokio::time::timeout(
                    STEP_TIMEOUT,
                    client.take_screenshot(None, img_format),
                )
                .await
                .map_err(|_| self.err("timed out taking screenshot"))?
                .map_err(|e| self.err(format!("screenshot failed: {e}")))?;

                if let Some(parent) = Path::new(output).parent() {
                    if !parent.as_os_str().is_empty() {
                        std::fs::create_dir_all(parent).map_err(|e| {
                            self.err(format!("failed to create output directory: {e}"))
                        })?;
                    }
                }
                std::fs::write(output, &data)
                    .map_err(|e| self.err(format!("failed to write screenshot to {output}: {e}")))?;

                let dims = match img_format {
                    ImageFormat::Png => png_dimensions(&data),
                    ImageFormat::Jpeg => jpeg_dimensions(&data),
                };
                if let Some(d) = dims {
                    self.screen_pixels = Some(d);
                }
                // Always refresh orientation after a screenshot so an app rotation
                // mid-batch cannot leave a stale orientation cached.
                self.screen_orientation = None;
                let (w, h) = dims.unwrap_or((0, 0));
                Ok(json!({
                    "path": output,
                    "pixelWidth": w,
                    "pixelHeight": h,
                    "bytes": data.len(),
                    "format": img_format.as_str(),
                }))
            }
            Step::Tap {
                x,
                y,
                space,
                hold_ms,
                count,
                touches,
            } => {
                let (hx, hy) = self.to_hid_point(*x, *y, *space, cancel).await?;
                let hold = hold_ms.unwrap_or(60);
                let repeat = count.unwrap_or(1);
                let fingers = touches.unwrap_or(1);
                self.ensure_universal_hid(cancel).await?;
                self.check_alive(cancel)?;
                self.input_started = true;

                for i in 0..repeat {
                    if fingers == 1 {
                        self.active_touch = Some((hx, hy));
                        self.universal_hid
                            .as_mut()
                            .unwrap()
                            .send_touchscreen(TOUCHSCREEN_STATE_CONTACT, hx, hy, None)
                            .await
                            .map_err(|e| HelperError::uncertain(format!("tap down failed: {e}")))?;
                        self.sleep_checked(Duration::from_millis(hold), cancel).await?;
                        self.universal_hid
                            .as_mut()
                            .unwrap()
                            .send_touchscreen(TOUCHSCREEN_STATE_RELEASE, hx, hy, None)
                            .await
                            .map_err(|e| HelperError::uncertain(format!("tap up failed: {e}")))?;
                        self.active_touch = None;
                    } else {
                        let offset: u16 = 1200;
                        let left_x = hx.saturating_sub(offset);
                        let right_x = hx.saturating_add(offset);
                        let mut contacts = vec![
                            TouchscreenContact {
                                identity: 0,
                                touching: true,
                                x: left_x,
                                y: hy,
                            },
                            TouchscreenContact {
                                identity: 1,
                                touching: true,
                                x: right_x,
                                y: hy,
                            },
                        ];
                        self.active_multitouch = Some(contacts.clone());
                        self.universal_hid
                            .as_mut()
                            .unwrap()
                            .send_multitouch(&contacts, None)
                            .await
                            .map_err(|e| {
                                HelperError::uncertain(format!("multi-tap down failed: {e}"))
                            })?;
                        self.sleep_checked(Duration::from_millis(hold), cancel).await?;
                        for c in &mut contacts {
                            c.touching = false;
                        }
                        self.universal_hid
                            .as_mut()
                            .unwrap()
                            .send_multitouch(&contacts, None)
                            .await
                            .map_err(|e| {
                                HelperError::uncertain(format!("multi-tap up failed: {e}"))
                            })?;
                        self.active_multitouch = None;
                    }
                    if i + 1 < repeat {
                        self.sleep_checked(Duration::from_millis(100), cancel).await?;
                    }
                }
                Ok(json!({
                    "outcome": "completed",
                    "x": x,
                    "y": y,
                    "hidX": hx,
                    "hidY": hy,
                }))
            }
            Step::Touch {
                x,
                y,
                space,
                delay_ms,
            } => {
                let (hx, hy) = self.to_hid_point(*x, *y, *space, cancel).await?;
                self.ensure_universal_hid(cancel).await?;
                self.check_alive(cancel)?;
                self.input_started = true;
                self.active_touch = Some((hx, hy));
                self.universal_hid
                    .as_mut()
                    .unwrap()
                    .send_touchscreen(TOUCHSCREEN_STATE_CONTACT, hx, hy, None)
                    .await
                    .map_err(|e| HelperError::uncertain(format!("touch down failed: {e}")))?;
                self.sleep_checked(Duration::from_millis(*delay_ms), cancel).await?;
                self.universal_hid
                    .as_mut()
                    .unwrap()
                    .send_touchscreen(TOUCHSCREEN_STATE_RELEASE, hx, hy, None)
                    .await
                    .map_err(|e| HelperError::uncertain(format!("touch up failed: {e}")))?;
                self.active_touch = None;
                Ok(json!({
                    "outcome": "completed",
                    "x": x,
                    "y": y,
                    "hidX": hx,
                    "hidY": hy,
                    "delayMs": delay_ms,
                }))
            }
            Step::Swipe {
                start_x,
                start_y,
                end_x,
                end_y,
                space,
                duration_ms,
                steps,
            } => {
                let (x1, y1) = self.to_hid_point(*start_x, *start_y, *space, cancel).await?;
                let (x2, y2) = self.to_hid_point(*end_x, *end_y, *space, cancel).await?;
                let duration = duration_ms.unwrap_or(350);
                let count = steps.unwrap_or_else(|| (duration / 16).clamp(8, 120) as u32).max(1);
                let step_delay = (duration / u64::from(count)).max(4);
                self.ensure_universal_hid(cancel).await?;
                self.check_alive(cancel)?;
                self.input_started = true;
                for i in 0..=count {
                    let t = f64::from(i) / f64::from(count);
                    let x = (f64::from(x1) + (f64::from(x2) - f64::from(x1)) * t)
                        .clamp(0.0, 65535.0)
                        .round() as u16;
                    let y = (f64::from(y1) + (f64::from(y2) - f64::from(y1)) * t)
                        .clamp(0.0, 65535.0)
                        .round() as u16;
                    self.active_touch = Some((x, y));
                    self.universal_hid
                        .as_mut()
                        .unwrap()
                        .send_touchscreen(TOUCHSCREEN_STATE_CONTACT, x, y, None)
                        .await
                        .map_err(|e| HelperError::uncertain(format!("swipe step failed: {e}")))?;
                    if i < count {
                        self.sleep_checked(Duration::from_millis(step_delay), cancel)
                            .await?;
                    }
                }
                self.universal_hid
                    .as_mut()
                    .unwrap()
                    .send_touchscreen(TOUCHSCREEN_STATE_RELEASE, x2, y2, None)
                    .await
                    .map_err(|e| HelperError::uncertain(format!("swipe release failed: {e}")))?;
                self.active_touch = None;
                Ok(json!({
                    "outcome": "completed",
                    "hidStart": [x1, y1],
                    "hidEnd": [x2, y2],
                }))
            }
            Step::Drag {
                start_x,
                start_y,
                end_x,
                end_y,
                space,
                duration_ms,
                steps,
                hold_ms,
            } => {
                let (x1, y1) = self.to_hid_point(*start_x, *start_y, *space, cancel).await?;
                let (x2, y2) = self.to_hid_point(*end_x, *end_y, *space, cancel).await?;
                let duration = duration_ms.unwrap_or(600);
                let hold = hold_ms.unwrap_or(80);
                let count = steps.unwrap_or(30).max(1);
                let step_delay = (duration / u64::from(count)).max(4);
                self.ensure_universal_hid(cancel).await?;
                self.check_alive(cancel)?;
                self.input_started = true;
                self.active_touch = Some((x1, y1));
                self.universal_hid
                    .as_mut()
                    .unwrap()
                    .send_touchscreen(TOUCHSCREEN_STATE_CONTACT, x1, y1, None)
                    .await
                    .map_err(|e| HelperError::uncertain(format!("drag start failed: {e}")))?;
                if hold > 0 {
                    self.sleep_checked(Duration::from_millis(hold), cancel).await?;
                }
                for i in 1..=count {
                    let t = f64::from(i) / f64::from(count);
                    let x = (f64::from(x1) + (f64::from(x2) - f64::from(x1)) * t)
                        .clamp(0.0, 65535.0)
                        .round() as u16;
                    let y = (f64::from(y1) + (f64::from(y2) - f64::from(y1)) * t)
                        .clamp(0.0, 65535.0)
                        .round() as u16;
                    self.active_touch = Some((x, y));
                    self.universal_hid
                        .as_mut()
                        .unwrap()
                        .send_touchscreen(TOUCHSCREEN_STATE_CONTACT, x, y, None)
                        .await
                        .map_err(|e| HelperError::uncertain(format!("drag move failed: {e}")))?;
                    self.sleep_checked(Duration::from_millis(step_delay), cancel)
                        .await?;
                }
                self.sleep_checked(Duration::from_millis(50), cancel).await?;
                self.universal_hid
                    .as_mut()
                    .unwrap()
                    .send_touchscreen(TOUCHSCREEN_STATE_RELEASE, x2, y2, None)
                    .await
                    .map_err(|e| HelperError::uncertain(format!("drag release failed: {e}")))?;
                self.active_touch = None;
                Ok(json!({
                    "outcome": "completed",
                    "hidStart": [x1, y1],
                    "hidEnd": [x2, y2],
                }))
            }
            Step::Type { text } => {
                let sequence = encode_us_text(text).map_err(|m| self.err(m))?;
                self.ensure_main_keyboard(cancel).await?;
                self.check_alive(cancel)?;
                self.input_started = true;
                let shift = KeyboardUsage::new(0xE1).unwrap();
                for (usage, need_shift) in &sequence {
                    let keys: Vec<KeyboardUsage> = if *need_shift {
                        vec![shift, *usage]
                    } else {
                        vec![*usage]
                    };
                    if *need_shift {
                        let hid = self.universal_hid.as_mut().unwrap();
                        let kb = self.main_keyboard.as_mut().unwrap();
                        hid.set_main_keyboard_usages(kb, [shift])
                            .await
                            .map_err(|e| {
                                HelperError::uncertain(format!("keyboard shift down failed: {e}"))
                            })?;
                        self.sleep_checked(Duration::from_millis(12), cancel).await?;
                    }
                    {
                        let hid = self.universal_hid.as_mut().unwrap();
                        let kb = self.main_keyboard.as_mut().unwrap();
                        hid.set_main_keyboard_usages(kb, keys)
                            .await
                            .map_err(|e| HelperError::uncertain(format!("keyboard key down failed: {e}")))?;
                    }
                    self.sleep_checked(Duration::from_millis(20), cancel).await?;
                    {
                        let hid = self.universal_hid.as_mut().unwrap();
                        let kb = self.main_keyboard.as_mut().unwrap();
                        hid.set_main_keyboard_usages(kb, std::iter::empty())
                            .await
                            .map_err(|e| HelperError::uncertain(format!("keyboard key up failed: {e}")))?;
                    }
                    self.sleep_checked(Duration::from_millis(20), cancel).await?;
                }
                Ok(json!({
                    "outcome": "completed",
                    "characters": sequence.len(),
                }))
            }
            Step::Key {
                usage,
                modifiers,
                hold_ms,
            } => {
                let key = KeyboardUsage::new(*usage)
                    .map_err(|_| self.err(format!("invalid HID keyboard usage {usage}")))?;
                let mut mods = Vec::with_capacity(modifiers.len());
                for m in modifiers {
                    if !(HID_MODIFIER_MIN..=HID_MODIFIER_MAX).contains(m) {
                        return Err(self.err(format!(
                            "invalid HID modifier usage {m}; modifiers must be in 0xE0..=0xE7"
                        )));
                    }
                    mods.push(
                        KeyboardUsage::new(*m)
                            .map_err(|_| self.err(format!("invalid HID modifier usage {m}")))?,
                    );
                }
                self.ensure_main_keyboard(cancel).await?;
                self.check_alive(cancel)?;
                self.input_started = true;
                if !mods.is_empty() {
                    let hid = self.universal_hid.as_mut().unwrap();
                    let kb = self.main_keyboard.as_mut().unwrap();
                    hid.set_main_keyboard_usages(kb, mods.iter().copied())
                        .await
                        .map_err(|e| HelperError::uncertain(format!("modifier down failed: {e}")))?;
                    self.sleep_checked(Duration::from_millis(15), cancel).await?;
                }
                let mut combined = mods;
                combined.push(key);
                {
                    let hid = self.universal_hid.as_mut().unwrap();
                    let kb = self.main_keyboard.as_mut().unwrap();
                    hid.set_main_keyboard_usages(kb, combined)
                        .await
                        .map_err(|e| HelperError::uncertain(format!("key down failed: {e}")))?;
                }
                self.sleep_checked(Duration::from_millis(hold_ms.unwrap_or(35)), cancel)
                    .await?;
                {
                    let hid = self.universal_hid.as_mut().unwrap();
                    let kb = self.main_keyboard.as_mut().unwrap();
                    hid.set_main_keyboard_usages(kb, std::iter::empty())
                        .await
                        .map_err(|e| HelperError::uncertain(format!("key up failed: {e}")))?;
                }
                Ok(json!({ "outcome": "completed", "usage": usage }))
            }
            Step::Button { name, duration_ms } => {
                let Some(&(_, usage_page, usage_code, default_hold)) =
                    NAMED_BUTTONS.iter().find(|(n, _, _, _)| n == name)
                else {
                    let known: Vec<&str> = NAMED_BUTTONS.iter().map(|(n, _, _, _)| *n).collect();
                    return Err(self.err(format!(
                        "unknown button '{name}'; use one of {}",
                        known.join(", ")
                    )));
                };
                let hold = duration_ms.unwrap_or(default_hold);
                self.ensure_indigo(cancel).await?;
                self.check_alive(cancel)?;
                self.input_started = true;
                self.active_button = Some((usage_page, usage_code));
                self.indigo_hid
                    .as_mut()
                    .unwrap()
                    .send_button(usage_page, usage_code, ButtonState::Down)
                    .await
                    .map_err(|e| HelperError::uncertain(format!("button down failed: {e}")))?;
                self.sleep_checked(Duration::from_millis(hold), cancel).await?;
                self.indigo_hid
                    .as_mut()
                    .unwrap()
                    .send_button(usage_page, usage_code, ButtonState::Up)
                    .await
                    .map_err(|e| HelperError::uncertain(format!("button up failed: {e}")))?;
                self.active_button = None;
                Ok(json!({ "outcome": "completed", "button": name }))
            }
            Step::Rotate { direction } => {
                let dir = match direction.as_str() {
                    "left" => RotationDirection::Left,
                    "right" => RotationDirection::Right,
                    other => {
                        return Err(self.err(format!(
                            "direction must be 'left' or 'right', got '{other}'"
                        )));
                    }
                };
                self.ensure_orientation().await?;
                self.check_alive(cancel)?;
                self.input_started = true;
                let client = self.orientation.as_mut().unwrap();
                let state = tokio::time::timeout(STEP_TIMEOUT, client.rotate(dir))
                    .await
                    .map_err(|_| HelperError::uncertain("timed out rotating device"))?
                    .map_err(|e| HelperError::uncertain(format!("rotate failed: {e}")))?;
                self.screen_pixels = None;
                self.screen_orientation = None;
                Ok(json!({
                    "outcome": "completed",
                    "direction": direction,
                    "orientation": format!("{:?}", state.orientation),
                    "nonFlatOrientation": format!("{:?}", state.non_flat_orientation),
                    "locked": state.locked,
                }))
            }
            Step::Sleep { duration_ms } => {
                self.sleep_checked(Duration::from_millis(*duration_ms), cancel)
                    .await?;
                Ok(json!({ "outcome": "completed", "durationMs": duration_ms }))
            }
        }
    }

    async fn teardown(mut self) {
        if let (Some(hid), Some((x, y))) = (self.universal_hid.as_mut(), self.active_touch.take()) {
            let _ = tokio::time::timeout(
                Duration::from_secs(2),
                hid.send_touchscreen(TOUCHSCREEN_STATE_RELEASE, x, y, None),
            )
            .await;
        }
        if let (Some(hid), Some(mut contacts)) =
            (self.universal_hid.as_mut(), self.active_multitouch.take())
        {
            for c in &mut contacts {
                c.touching = false;
            }
            let _ =
                tokio::time::timeout(Duration::from_secs(2), hid.send_multitouch(&contacts, None))
                    .await;
        }
        if let (Some(indigo), Some((page, code))) =
            (self.indigo_hid.as_mut(), self.active_button.take())
        {
            let _ = tokio::time::timeout(
                Duration::from_secs(2),
                indigo.send_button(page, code, ButtonState::Up),
            )
            .await;
        }
        if let (Some(hid), Some(mut kb)) = (self.universal_hid.as_mut(), self.main_keyboard.take())
        {
            let _ = tokio::time::timeout(Duration::from_secs(3), hid.remove_main_keyboard(&mut kb))
                .await;
        }
        if let Some(mut gate) = self.media_gate.take() {
            let _ = tokio::time::timeout(Duration::from_secs(3), gate.client.stop_media_stream())
                .await;
            gate.audio_drain.abort();
            gate.video_drain.abort();
        }
    }
}

fn validate_steps(steps: &[Step]) -> Result<(), HelperError> {
    if steps.is_empty() {
        return Err(HelperError::refused("no steps supplied"));
    }
    for step in steps {
        match step {
            Step::Type { text } => {
                if text.is_empty() {
                    return Err(HelperError::refused("type text cannot be empty"));
                }
                encode_us_text(text).map_err(HelperError::refused)?;
            }
            Step::Key {
                usage, modifiers, ..
            } => {
                KeyboardUsage::new(*usage)
                    .map_err(|_| HelperError::refused(format!("invalid HID key usage {usage}")))?;
                for m in modifiers {
                    if !(HID_MODIFIER_MIN..=HID_MODIFIER_MAX).contains(m) {
                        return Err(HelperError::refused(format!(
                            "invalid HID modifier usage {m}; modifiers must be in 0xE0..=0xE7"
                        )));
                    }
                    KeyboardUsage::new(*m).map_err(|_| {
                        HelperError::refused(format!("invalid HID modifier usage {m}"))
                    })?;
                }
            }
            Step::Button { name, .. } => {
                if !NAMED_BUTTONS.iter().any(|(n, _, _, _)| n == name) {
                    let known: Vec<&str> = NAMED_BUTTONS.iter().map(|(n, _, _, _)| *n).collect();
                    return Err(HelperError::refused(format!(
                        "unknown button '{name}'; use one of {}",
                        known.join(", ")
                    )));
                }
            }
            Step::Rotate { direction } => {
                if direction != "left" && direction != "right" {
                    return Err(HelperError::refused(format!(
                        "direction must be 'left' or 'right', got '{direction}'"
                    )));
                }
            }
            Step::Tap { touches, count, .. } => {
                if let Some(t) = touches {
                    if !(1..=2).contains(t) {
                        return Err(HelperError::refused("touches must be 1 or 2"));
                    }
                }
                if let Some(c) = count {
                    if !(1..=2).contains(c) {
                        return Err(HelperError::refused("count must be 1 or 2"));
                    }
                }
            }
            _ => {}
        }
    }
    Ok(())
}

fn encode_us_text(text: &str) -> Result<Vec<(KeyboardUsage, bool)>, String> {
    let mut out = Vec::with_capacity(text.len());
    for ch in text.chars() {
        let Some((raw, shift)) = ascii_to_hid_usage(ch) else {
            return Err(format!(
                "{ch:?} is not on the US keyboard, so it cannot be typed; nothing was typed"
            ));
        };
        let usage = KeyboardUsage::new(raw).map_err(|_| format!("invalid HID usage for {ch:?}"))?;
        out.push((usage, shift));
    }
    Ok(out)
}

fn ascii_to_hid_usage(ch: char) -> Option<(u16, bool)> {
    match ch {
        'a'..='z' => Some((0x04 + (ch as u16 - b'a' as u16), false)),
        'A'..='Z' => Some((0x04 + (ch as u16 - b'A' as u16), true)),
        '1'..='9' => Some((0x1E + (ch as u16 - b'1' as u16), false)),
        '0' => Some((0x27, false)),
        '\n' | '\r' => Some((0x28, false)),
        '\t' => Some((0x2B, false)),
        ' ' => Some((0x2C, false)),
        '-' => Some((0x2D, false)),
        '=' => Some((0x2E, false)),
        '[' => Some((0x2F, false)),
        ']' => Some((0x30, false)),
        '\\' => Some((0x31, false)),
        ';' => Some((0x33, false)),
        '\'' => Some((0x34, false)),
        '`' => Some((0x35, false)),
        ',' => Some((0x36, false)),
        '.' => Some((0x37, false)),
        '/' => Some((0x38, false)),
        '!' => Some((0x1E, true)),
        '@' => Some((0x1F, true)),
        '#' => Some((0x20, true)),
        '$' => Some((0x21, true)),
        '%' => Some((0x22, true)),
        '^' => Some((0x23, true)),
        '&' => Some((0x24, true)),
        '*' => Some((0x25, true)),
        '(' => Some((0x26, true)),
        ')' => Some((0x27, true)),
        '_' => Some((0x2D, true)),
        '+' => Some((0x2E, true)),
        '{' => Some((0x2F, true)),
        '}' => Some((0x30, true)),
        '|' => Some((0x31, true)),
        ':' => Some((0x33, true)),
        '"' => Some((0x34, true)),
        '~' => Some((0x35, true)),
        '<' => Some((0x36, true)),
        '>' => Some((0x37, true)),
        '?' => Some((0x38, true)),
        _ => None,
    }
}

fn png_dimensions(data: &[u8]) -> Option<(u32, u32)> {
    if data.len() < 24 || &data[0..8] != b"\x89PNG\r\n\x1a\n" {
        return None;
    }
    let w = u32::from_be_bytes([data[16], data[17], data[18], data[19]]);
    let h = u32::from_be_bytes([data[20], data[21], data[22], data[23]]);
    (w > 0 && h > 0).then_some((w, h))
}

fn jpeg_dimensions(data: &[u8]) -> Option<(u32, u32)> {
    if data.len() < 4 || data[0] != 0xFF || data[1] != 0xD8 {
        return None;
    }
    let mut i = 2;
    while i + 4 < data.len() {
        if data[i] != 0xFF {
            i += 1;
            continue;
        }
        let marker = data[i + 1];
        i += 2;
        if marker == 0xD8 || marker == 0xD9 || marker == 0x01 || (0xD0..=0xD7).contains(&marker) {
            continue;
        }
        if i + 2 > data.len() {
            break;
        }
        let seg_len = u16::from_be_bytes([data[i], data[i + 1]]) as usize;
        if seg_len < 2 || i + seg_len > data.len() {
            break;
        }
        if matches!(
            marker,
            0xC0 | 0xC1 | 0xC2 | 0xC3 | 0xC5 | 0xC6 | 0xC7 | 0xC9 | 0xCA | 0xCB | 0xCD | 0xCE | 0xCF
        ) && seg_len >= 7
        {
            let h = u16::from_be_bytes([data[i + 3], data[i + 4]]) as u32;
            let w = u16::from_be_bytes([data[i + 5], data[i + 6]]) as u32;
            return (w > 0 && h > 0).then_some((w, h));
        }
        i += seg_len;
    }
    None
}

async fn connect_usbmuxd() -> Result<UsbmuxdConnection, HelperError> {
    tokio::time::timeout(CONNECT_TIMEOUT, UsbmuxdConnection::default())
        .await
        .map_err(|_| HelperError::refused("timed out connecting to usbmuxd"))?
        .map_err(|e| HelperError::refused(format!("unable to connect to usbmuxd: {e}")))
}

async fn resolve_usb_provider(udid: &str) -> Result<Box<dyn IdeviceProvider>, HelperError> {
    let mut muxer = connect_usbmuxd().await?;
    let devices = muxer
        .get_devices()
        .await
        .map_err(|e| HelperError::refused(format!("failed to list usbmuxd devices: {e}")))?;
    let usb_match = devices
        .iter()
        .find(|d| d.udid == udid && d.connection_type == Connection::Usb);
    let any_match = devices.iter().find(|d| d.udid == udid);
    let chosen = usb_match.or(any_match).ok_or_else(|| {
        HelperError::refused(format!(
            "device {udid} is not connected to usbmuxd (connect via USB)"
        ))
    })?;
    if chosen.connection_type != Connection::Usb {
        return Err(HelperError::refused(format!(
            "device {udid} is connected over network only; CoreDevice HID currently requires a USB connection"
        )));
    }
    let addr = UsbmuxdAddr::from_env_var()
        .map_err(|e| HelperError::refused(format!("invalid USBMUXD_SOCKET_ADDRESS: {e}")))?;
    Ok(Box::new(chosen.to_provider(addr, "open-computer-use")))
}

async fn cmd_list() -> Result<Vec<DeviceEntry>, HelperError> {
    let mut muxer = connect_usbmuxd().await?;
    let devices = muxer
        .get_devices()
        .await
        .map_err(|e| HelperError::refused(format!("failed to list usbmuxd devices: {e}")))?;
    Ok(devices
        .into_iter()
        .map(|d| DeviceEntry {
            udid: d.udid,
            device_id: d.device_id,
            connection_type: match d.connection_type {
                Connection::Usb => "usb".to_string(),
                Connection::Network(_) => "network".to_string(),
                Connection::Unknown(other) => other,
            },
        })
        .collect())
}

async fn cmd_run(req: Request, cancel: tokio::sync::watch::Receiver<bool>) -> Result<Vec<Value>, HelperError> {
    validate_steps(&req.steps)?;
    let _device_lock = DeviceLock::acquire(&req.udid)?;
    let initial_ppid = unsafe { libc::getppid() };
    let mut session = Session::connect(&req.udid, initial_ppid).await?;

    let needs_hid = req.steps.iter().any(Step::needs_hid_auth);
    let mut results = Vec::with_capacity(req.steps.len());
    let mut failures = Vec::new();

    if needs_hid {
        if let Err(err) = session.ensure_media_gate(&cancel).await {
            session.teardown().await;
            return Err(err);
        }
    }

    for (index, step) in req.steps.iter().enumerate() {
        match session.run_step(step, &cancel).await {
            Ok(value) => results.push(value),
            Err(err) => {
                failures.push(format!("step {} ({}): {}", index + 1, step.op_name(), err.message));
                let delivery = if session.input_started || err.delivery == "delivery_uncertain" {
                    "delivery_uncertain"
                } else {
                    "not_delivered"
                };
                // Never send further inputs after an uncertain delivery, even under --continue-on-error.
                if !req.continue_on_error || delivery == "delivery_uncertain" {
                    let msg = if req.steps.len() == 1 {
                        err.message
                    } else {
                        format!(
                            "{}; {} of {} steps ran before stopping",
                            failures.join("; "),
                            index,
                            req.steps.len()
                        )
                    };
                    session.teardown().await;
                    return Err(HelperError {
                        message: msg,
                        delivery,
                    });
                }
                results.push(json!({ "error": err.message }));
            }
        }
    }

    let input_started = session.input_started;
    session.teardown().await;
    if !failures.is_empty() {
        return Err(HelperError {
            message: failures.join("; "),
            delivery: if input_started {
                "delivery_uncertain"
            } else {
                "not_delivered"
            },
        });
    }
    Ok(results)
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let command = args.first().map(String::as_str).unwrap_or("");

    let (cancel_tx, cancel_rx) = tokio::sync::watch::channel(false);
    tokio::spawn(async move {
        let mut sigterm =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).ok();
        let mut sigint =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::interrupt()).ok();
        tokio::select! {
            _ = async {
                if let Some(ref mut s) = sigterm {
                    s.recv().await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => {}
            _ = async {
                if let Some(ref mut s) = sigint {
                    s.recv().await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => {}
        }
        let _ = cancel_tx.send(true);
    });

    match command {
        "list" => match cmd_list().await {
            Ok(devices) => {
                println!(
                    "{}",
                    serde_json::to_string(&json!({ "ok": true, "devices": devices })).unwrap()
                );
            }
            Err(err) => {
                emit_error(err);
                std::process::exit(1);
            }
        },
        "run" => {
            let mut input = String::new();
            if let Err(e) = std::io::stdin().read_to_string(&mut input) {
                emit_error(HelperError::refused(format!("failed to read stdin: {e}")));
                std::process::exit(1);
            }
            let req: Request = match serde_json::from_str(&input) {
                Ok(r) => r,
                Err(e) => {
                    emit_error(HelperError::refused(format!("invalid request JSON: {e}")));
                    std::process::exit(1);
                }
            };
            match cmd_run(req, cancel_rx).await {
                Ok(results) => {
                    let resp = Response {
                        ok: true,
                        results: Some(results),
                        error: None,
                    };
                    println!("{}", serde_json::to_string(&resp).unwrap());
                }
                Err(err) => {
                    let code = if err.delivery == "not_delivered" { 1 } else { 2 };
                    emit_error(err);
                    std::process::exit(code);
                }
            }
        }
        _ => {
            emit_error(HelperError::refused("usage: ocu-device <list|run>"));
            std::process::exit(2);
        }
    }
}

fn emit_error(err: HelperError) {
    let resp = Response {
        ok: false,
        results: None,
        error: Some(ErrorDetail {
            message: err.message,
            delivery: err.delivery,
        }),
    };
    println!("{}", serde_json::to_string(&resp).unwrap());
}
