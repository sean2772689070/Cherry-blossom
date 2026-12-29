use std::{
    fs,
    io::{Read, Write},
    os::unix::{
        fs::{FileTypeExt, MetadataExt},
        net::{UnixListener, UnixStream},
    },
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU8, Ordering},
    },
    time::{Duration, Instant},
};

use anyhow::{Result, ensure};

use crate::{metrics::Snapshot, store::Store};

pub(super) const SNAPSHOT: u8 = b'S';
pub(super) const MEMORY: u8 = b'M';
pub(super) const QUIT: u8 = b'Q';
const ACCESSIBILITY: u8 = b'A';
const INPUT_MONITORING: u8 = b'I';

#[derive(Clone, Copy)]
pub enum MousePermission {
    Accessibility,
    InputMonitoring,
}

impl MousePermission {
    fn command(self) -> u8 {
        match self {
            Self::Accessibility => ACCESSIBILITY,
            Self::InputMonitoring => INPUT_MONITORING,
        }
    }

    fn bit(self) -> u8 {
        match self {
            Self::Accessibility => 1,
            Self::InputMonitoring => 2,
        }
    }
}

#[derive(Default)]
pub(super) struct Shared {
    pub snapshot: Mutex<Snapshot>,
    last_panel: Mutex<Option<Instant>>,
    last_memory: Mutex<Option<Instant>>,
    pub quit: AtomicBool,
    mouse_permission: AtomicU8,
}

impl Shared {
    pub fn take_mouse_permissions(&self) -> impl Iterator<Item = MousePermission> {
        let pending = self.mouse_permission.swap(0, Ordering::AcqRel);
        [
            MousePermission::Accessibility,
            MousePermission::InputMonitoring,
        ]
        .into_iter()
        .filter(move |permission| pending & permission.bit() != 0)
    }

    pub fn requests(&self) -> (bool, bool) {
        let recent = |time: &Mutex<Option<Instant>>| {
            time.lock()
                .is_ok_and(|time| time.is_some_and(|time| time.elapsed() < Duration::from_secs(5)))
        };
        (recent(&self.last_panel), recent(&self.last_memory))
    }
}

pub(super) struct Endpoint(PathBuf);

impl Drop for Endpoint {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

impl Endpoint {
    pub fn start(store: &Store, shared: Arc<Shared>) -> Result<Self> {
        let path = store.data.join("telemetry.sock");
        if let Ok(metadata) = path.symlink_metadata() {
            ensure!(
                metadata.file_type().is_socket() && metadata.uid() == unsafe { libc::getuid() },
                "监控地址被其他对象占用"
            );
            fs::remove_file(&path)?;
        }
        let listener = UnixListener::bind(&path)?;
        let endpoint = Self(path);
        std::thread::Builder::new()
            .name("telemetry-endpoint".into())
            .spawn(move || {
                for mut socket in listener.incoming().map_while(Result::ok) {
                    let timeout = Some(Duration::from_millis(200));
                    let _ = socket.set_read_timeout(timeout);
                    let _ = socket.set_write_timeout(timeout);
                    let mut byte = [0];
                    if socket.read_exact(&mut byte).is_err() {
                        continue;
                    }
                    match byte[0] {
                        SNAPSHOT | MEMORY => {
                            if let Ok(mut request) = shared.last_panel.lock() {
                                *request = Some(Instant::now());
                            }
                            if byte[0] == MEMORY
                                && let Ok(mut request) = shared.last_memory.lock()
                            {
                                *request = Some(Instant::now());
                            }
                            if let Ok(snapshot) = shared.snapshot.lock() {
                                let _ = serde_json::to_writer(&mut socket, &*snapshot);
                            }
                        }
                        QUIT => {
                            shared.quit.store(true, Ordering::Release);
                            let _ = socket.write_all(b"ok");
                        }
                        ACCESSIBILITY | INPUT_MONITORING => {
                            let permission = if byte[0] == ACCESSIBILITY {
                                MousePermission::Accessibility
                            } else {
                                MousePermission::InputMonitoring
                            };
                            shared
                                .mouse_permission
                                .fetch_or(permission.bit(), Ordering::Release);
                            let _ = socket.write_all(b"ok");
                        }
                        _ => {}
                    }
                }
            })?;
        Ok(endpoint)
    }
}

fn connect(store: &Store, request: u8) -> Result<UnixStream> {
    let mut socket = UnixStream::connect(store.data.join("telemetry.sock"))?;
    socket.set_read_timeout(Some(Duration::from_millis(350)))?;
    socket.set_write_timeout(Some(Duration::from_millis(350)))?;
    socket.write_all(&[request])?;
    Ok(socket)
}

pub fn ready_snapshot(store: &Store, ranking: bool) -> Result<Snapshot> {
    let reader = connect(store, if ranking { MEMORY } else { SNAPSHOT })?.take(2 * 1024 * 1024);
    Ok(serde_json::from_reader(reader)?)
}

pub fn quit(store: &Store) -> Result<()> {
    acknowledge(store, QUIT)
}

pub fn request_mouse_permission(store: &Store, permission: MousePermission) -> Result<()> {
    ensure!(!store.preview, "预览模式下不请求系统授权");
    acknowledge(store, permission.command())
}

fn acknowledge(store: &Store, request: u8) -> Result<()> {
    let mut response = [0; 2];
    connect(store, request)?.read_exact(&mut response)?;
    ensure!(&response == b"ok", "菜单栏组件没有确认请求");
    Ok(())
}

pub fn paused(store: &Store) -> bool {
    paused_path(&store.data).is_file()
}

pub fn set_paused(store: &Store, pause: bool) -> Result<()> {
    let path = paused_path(&store.data);
    if pause {
        crate::store::write_json(&path, &true)?;
    } else {
        match fs::remove_file(path) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
    }
    Ok(())
}

fn paused_path(data: &Path) -> PathBuf {
    data.join("monitor-paused")
}
