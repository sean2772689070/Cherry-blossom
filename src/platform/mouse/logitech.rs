use std::{
    collections::{BTreeSet, HashMap},
    ffi::CString,
    sync::{Arc, Mutex, mpsc},
    thread,
    time::{Duration, Instant},
};

use hidapi::{HidApi, HidDevice};

const VENDOR: u16 = 0x046d;
const APP_ID: u8 = 0x0a;
const LONG: u8 = 0x11;
const SHORT: u8 = 0x10;
const REPROG_CONTROLS: [u8; 2] = [0x1b, 0x04];

#[link(name = "IOKit", kind = "framework")]
unsafe extern "C" {
    fn IOHIDCheckAccess(request: u32) -> u32;
    fn IOHIDRequestAccess(request: u32) -> bool;
}

pub fn trusted() -> bool {
    unsafe { IOHIDCheckAccess(1) == 0 }
}

pub fn request_access() -> bool {
    unsafe { IOHIDRequestAccess(1) }
}

#[derive(Clone, PartialEq, Default)]
pub struct Selection {
    pub recording: bool,
    pub controls: BTreeSet<u16>,
}

#[derive(Default)]
struct Shared {
    stop: bool,
    selection: Selection,
}

pub struct Worker {
    shared: Arc<Mutex<Shared>>,
    pub pressed: mpsc::Receiver<BTreeSet<u16>>,
    task: Option<thread::JoinHandle<()>>,
}

impl Worker {
    pub fn start() -> Self {
        let shared = Arc::new(Mutex::new(Shared::default()));
        let (send, pressed) = mpsc::sync_channel(64);
        let state = shared.clone();
        let task = thread::Builder::new()
            .name("logitech-input".into())
            .spawn(move || run(&state, &send))
            .ok();
        Self {
            shared,
            pressed,
            task,
        }
    }

    pub fn select(&self, selection: Selection) {
        if let Ok(mut shared) = self.shared.lock() {
            shared.selection = selection;
        }
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        if let Ok(mut shared) = self.shared.lock() {
            shared.stop = true;
        }
        if let Some(task) = self.task.take() {
            // Allow normal app shutdown to restore buttons even if a receiver has gone to sleep.
            let deadline = Instant::now() + Duration::from_millis(1200);
            while !task.is_finished() && Instant::now() < deadline {
                thread::sleep(Duration::from_millis(12));
            }
            if task.is_finished() {
                let _ = task.join();
            }
        }
    }
}

struct Transport {
    device: HidDevice,
    slots: Vec<u8>,
    features: HashMap<u8, Feature>,
}

struct Feature {
    index: u8,
    controls: BTreeSet<u16>,
    diverted: BTreeSet<u16>,
    held: BTreeSet<u16>,
}

impl Transport {
    fn discover(&mut self) {
        for &slot in &self.slots {
            if self.features.contains_key(&slot) {
                continue;
            }
            let Some(index) = request(&self.device, slot, 0, 0, &REPROG_CONTROLS)
                .map(|reply| reply[4])
                .filter(|index| *index > 0)
            else {
                continue;
            };
            let Some(count) = request(&self.device, slot, index, 0, &[]).map(|reply| reply[4])
            else {
                continue;
            };
            let mut controls = BTreeSet::new();
            for offset in 0..count.min(48) {
                let Some(info) = request(&self.device, slot, index, 1, &[offset]) else {
                    break;
                };
                let control = u16::from_be_bytes([info[4], info[5]]);
                let task = u16::from_be_bytes([info[6], info[7]]);
                // Keep primary clicks native. A reprogrammed left/right task also stays native.
                if info[8] & 0x21 == 0x21 && control > 0x51 && !matches!(task, 0x38 | 0x39) {
                    controls.insert(control);
                }
            }
            self.features.insert(
                slot,
                Feature {
                    index,
                    controls,
                    diverted: BTreeSet::new(),
                    held: BTreeSet::new(),
                },
            );
        }
    }

    fn select(&mut self, selection: &Selection) {
        for (&slot, feature) in &mut self.features {
            let required = if selection.recording {
                feature.controls.clone()
            } else {
                feature
                    .controls
                    .intersection(&selection.controls)
                    .copied()
                    .collect()
            };
            for control in feature
                .diverted
                .difference(&required)
                .copied()
                .collect::<Vec<_>>()
            {
                if set_reporting(&self.device, slot, feature.index, control, false) {
                    feature.diverted.remove(&control);
                    feature.held.remove(&control);
                }
            }
            for control in required
                .difference(&feature.diverted)
                .copied()
                .collect::<Vec<_>>()
            {
                let [hi, lo] = control.to_be_bytes();
                if request(&self.device, slot, feature.index, 2, &[hi, lo])
                    .is_some_and(|reply| reply[6] & 0x01 == 0)
                {
                    // Track even a lost acknowledgment so shutdown still tries to restore the control.
                    feature.diverted.insert(control);
                    set_reporting(&self.device, slot, feature.index, control, true);
                }
            }
        }
    }

    fn poll(&mut self, mut publish: impl FnMut(BTreeSet<u16>)) -> bool {
        let mut report = [0; 64];
        for _ in 0..32 {
            let Ok(size) = self.device.read_timeout(&mut report, 0) else {
                return false;
            };
            if size == 0 {
                break;
            }
            if size != 20 || report[0] != LONG || report[3] != 0 {
                continue;
            }
            if let Some(feature) = self.features.get_mut(&report[1])
                && feature.index == report[2]
            {
                feature.held = report[4..12]
                    .as_chunks::<2>()
                    .0
                    .iter()
                    .copied()
                    .map(u16::from_be_bytes)
                    .filter(|cid| feature.diverted.contains(cid))
                    .collect();
                publish(self.held().collect());
            }
        }
        true
    }

    fn held(&self) -> impl Iterator<Item = u16> + '_ {
        self.features
            .values()
            .flat_map(|feature| feature.held.iter().copied())
    }
}

fn set_reporting(device: &HidDevice, slot: u8, index: u8, control: u16, enabled: bool) -> bool {
    let [hi, lo] = control.to_be_bytes();
    request(
        device,
        slot,
        index,
        3,
        &[hi, lo, 0x02 | u8::from(enabled), 0, 0],
    )
    .is_some()
}

fn request(
    device: &HidDevice,
    slot: u8,
    feature: u8,
    function: u8,
    payload: &[u8],
) -> Option<[u8; 64]> {
    let command = function << 4 | APP_ID;
    let mut report = [0_u8; 20];
    report[..4].copy_from_slice(&[LONG, slot, feature, command]);
    report[4..4 + payload.len()].copy_from_slice(payload);
    device.write(&report).ok()?;
    let deadline = Instant::now() + Duration::from_millis(110);
    let mut reply = [0; 64];
    while Instant::now() < deadline {
        reply.fill(0);
        let wait = deadline
            .saturating_duration_since(Instant::now())
            .as_millis() as i32;
        let len = device.read_timeout(&mut reply, wait.max(1)).ok()?;
        if len == 0 {
            break;
        }
        if !matches!(reply[0], LONG | SHORT) || reply[1] != slot {
            continue;
        }
        if len >= 7 && reply[2] == feature && reply[3] == command {
            return Some(reply);
        }
        if matches!(reply[2], 0x8f | 0xff) && reply[3] == feature && reply[4] == command {
            return None;
        }
    }
    None
}

fn run(shared: &Mutex<Shared>, send: &mpsc::SyncSender<BTreeSet<u16>>) {
    let Ok(mut api) = HidApi::new() else { return };
    api.set_open_exclusive(false);
    let mut transports = HashMap::<CString, Transport>::new();
    let mut previous = BTreeSet::new();
    let mut pressed = HashMap::<CString, BTreeSet<u16>>::new();
    let mut last_selection = Selection::default();
    let mut scan = Instant::now();
    loop {
        let Ok(state) = shared.lock() else { break };
        if state.stop {
            break;
        }
        let selection = state.selection.clone();
        drop(state);
        let needed = selection.recording || !selection.controls.is_empty();
        let scanned = needed && Instant::now() >= scan;
        if !needed {
            scan = Instant::now();
        } else if scanned {
            if api.refresh_devices().is_ok() {
                let devices: Vec<_> = api
                    .device_list()
                    .filter(|info| info.vendor_id() == VENDOR && info.usage_page() >= 0xff00)
                    .collect();
                transports
                    .retain(|path, _| devices.iter().any(|info| info.path() == path.as_c_str()));
                for info in devices {
                    if transports.contains_key(info.path()) {
                        continue;
                    }
                    if let Ok(device) = info.open_device(&api) {
                        let receiver = matches!(
                            info.product_id(),
                            0xc52b | 0xc532 | 0xc548 | 0xc52f | 0xc534 | 0xc539
                        ) || info
                            .product_string()
                            .is_some_and(|name| name.contains("Receiver"));
                        let slots = if receiver {
                            (1..=6).collect()
                        } else {
                            vec![0xff]
                        };
                        transports.insert(
                            info.path().to_owned(),
                            Transport {
                                device,
                                slots,
                                features: HashMap::new(),
                            },
                        );
                    }
                }
            }
            for transport in transports.values_mut() {
                transport.discover();
            }
            scan = Instant::now() + Duration::from_secs(4);
        }
        if scanned || selection != last_selection {
            for transport in transports.values_mut() {
                transport.select(&selection);
            }
            last_selection = selection;
        }
        let mut publish = |pressed: &HashMap<CString, BTreeSet<u16>>| {
            let held: BTreeSet<_> = pressed.values().flatten().copied().collect();
            if held != previous && send.try_send(held.clone()).is_ok() {
                previous = held;
            }
        };
        transports.retain(|path, transport| {
            transport.poll(|held| {
                pressed.insert(path.clone(), held);
                publish(&pressed);
            })
        });
        pressed.retain(|path, held| {
            if let Some(transport) = transports.get(path) {
                *held = transport.held().collect();
                true
            } else {
                false
            }
        });
        publish(&pressed);
        thread::sleep(Duration::from_millis(16));
    }
    for transport in transports.values_mut() {
        transport.select(&Selection::default());
    }
}
