#[path = "../platform/smc.rs"]
mod smc;
#[path = "../platform/fan_protocol.rs"]
mod wire;

use std::{
    ffi::c_void,
    fs,
    io::{Read, Write},
    os::{
        fd::AsRawFd,
        unix::{
            fs::{FileTypeExt, MetadataExt, PermissionsExt},
            net::{UnixListener, UnixStream},
        },
    },
    path::Path,
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

use anyhow::{Context, Result, ensure};
use objc2_foundation::{NSData, NSDictionary, NSProcessInfo, NSProcessInfoThermalState, NSString};
use wire::{FanCommand, FanRequest, SOCKET};

const CEILING: f64 = 4_200.;
const LEASE: Duration = Duration::from_secs(19);
const LIMIT: f64 = 85.;
const COOLDOWN: Duration = Duration::from_secs(12);
const DROP_PER_SECOND: f64 = 100.;
const CHANGE_DEADBAND: f64 = 40.;
const MODE: [u8; 4] = *b"F0Md";
const TARGET: [u8; 4] = *b"F0Tg";
const TEST: [u8; 4] = *b"Ftst";

static STOP: AtomicBool = AtomicBool::new(false);

fn main() {
    if let Err(error) = serve() {
        eprintln!("Cherry fan service · {error:#}");
        std::process::exit(1);
    }
}

extern "C" fn stop(_: libc::c_int) {
    STOP.store(true, Ordering::Relaxed);
}

fn serve() -> Result<()> {
    ensure!(
        unsafe { libc::geteuid() } == 0,
        "fan service requires launchd root context"
    );
    let requirement = client_requirement()?;
    ensure!(
        supported(),
        "manual fan control is not enabled for this hardware"
    );
    let socket = Path::new(SOCKET);
    if let Ok(metadata) = socket.symlink_metadata() {
        ensure!(
            metadata.file_type().is_socket() && metadata.uid() == 0,
            "unexpected object at fan service endpoint"
        );
        ensure!(
            UnixStream::connect(socket).is_err(),
            "fan service already listening"
        );
        fs::remove_file(socket)?;
    }
    // Root-owned /var/run prevents other accounts from replacing this endpoint.
    let listener = UnixListener::bind(socket)?;
    let _socket = SocketPath;
    fs::set_permissions(socket, fs::Permissions::from_mode(0o666))?;
    listener.set_nonblocking(true)?;
    unsafe {
        libc::signal(libc::SIGINT, stop as *const () as usize);
        libc::signal(libc::SIGTERM, stop as *const () as usize);
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
    }
    let mut state = Control::new()?;
    let (send, receive) = mpsc::sync_channel::<(FanCommand, mpsc::SyncSender<Result<String>>)>(0);
    thread::Builder::new()
        .name("fan-client-authentication".into())
        .spawn(move || {
            while !STOP.load(Ordering::Relaxed) {
                match listener.accept() {
                    Ok((mut peer, _)) => {
                        let result = (|| {
                            authorize(&peer, &requirement)?;
                            peer.set_read_timeout(Some(Duration::from_millis(200)))?;
                            peer.set_write_timeout(Some(Duration::from_millis(200)))?;
                            let mut input = Vec::new();
                            Read::by_ref(&mut peer).take(96).read_to_end(&mut input)?;
                            ensure!(input.len() < 96, "request too long");
                            let (reply, answer) = mpsc::sync_channel(1);
                            send.try_send((serde_json::from_slice(&input)?, reply))
                                .context("control service busy")?;
                            answer.recv_timeout(Duration::from_secs(9))?
                        })();
                        let (ok, reply) = match result {
                            Ok(reply) => (true, reply),
                            Err(error) => (false, format!("{error:#}")),
                        };
                        if let Ok(message) = serde_json::to_vec(&(ok, reply)) {
                            let _ = peer.write_all(&message);
                        }
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(75))
                    }
                    Err(_) => break,
                }
            }
        })?;
    while !STOP.load(Ordering::Relaxed) {
        state.watchdog();
        match receive.recv_timeout(Duration::from_millis(150)) {
            Ok((command, reply)) => {
                let _ = reply.send(state.command(command));
            }
            Err(mpsc::RecvTimeoutError::Timeout) => (),
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }
    }
    Ok(())
}

struct SocketPath;
impl Drop for SocketPath {
    fn drop(&mut self) {
        let _ = fs::remove_file(SOCKET);
    }
}

struct Control {
    hardware: smc::Connection,
    lease: Option<(FanRequest, Instant)>,
    restoring: bool,
    sampled: Instant,
    last_target: f64,
    cooling_since: Option<Instant>,
    fallback: Option<&'static str>,
}

impl Control {
    fn new() -> Result<Self> {
        let hardware = smc::Connection::open().context("AppleSMC connection unavailable")?;
        let mut state = Self {
            hardware,
            lease: None,
            restoring: false,
            sampled: Instant::now(),
            last_target: 0.,
            cooling_since: None,
            fallback: None,
        };
        state.restore();
        ensure!(!state.restoring, "automatic fan mode could not be verified");
        Ok(state)
    }

    fn command(&mut self, command: FanCommand) -> Result<String> {
        match command {
            FanCommand::Status => {
                let control = match self.hardware.number(MODE) {
                    Some(0. | 3.) => "auto",
                    Some(1.) => "manual",
                    _ => "unknown",
                };
                let rpm = self.hardware.number(*b"F0Ac").context("风扇读数不可用")?;
                let target = self.hardware.number(TARGET).unwrap_or_default();
                let strategy = match self.lease.map(|(request, _)| request) {
                    Some(FanRequest::Curve { start, end }) => format!("curve={start}-{end}"),
                    Some(FanRequest::Fixed(_)) => "fixed".into(),
                    _ => "system".into(),
                };
                let fallback = self.fallback.unwrap_or("none");
                Ok(format!(
                    "mode={control} rpm={rpm:.0} target={target:.0} strategy={strategy} fallback={fallback}"
                ))
            }
            FanCommand::Set(request) => self.apply(request),
            FanCommand::Renew(request) => {
                let now = Instant::now();
                ensure!(
                    self.lease
                        .is_some_and(|(active, deadline)| active == request && deadline > now),
                    "控制已结束，请在窗口重新确认"
                );
                self.lease = Some((request, now + LEASE));
                Ok("控制租约已更新".into())
            }
        }
    }

    fn apply(&mut self, request: FanRequest) -> Result<String> {
        if request == FanRequest::Automatic {
            self.fallback = None;
            self.restore();
            ensure!(!self.restoring, "正在重试恢复系统控制");
            return Ok("已恢复系统自动控制".into());
        }
        ensure!(!self.restoring, "风扇控制正在恢复");
        let now = Instant::now();
        let (temperature, minimum, maximum) = self.conditions()?;
        let mut target = target(request, temperature, minimum, maximum)?;
        if matches!(request, FanRequest::Curve { .. })
            && let Some(rpm) = self.hardware.number(*b"F0Ac")
            && (minimum..=maximum).contains(&rpm)
        {
            target = target.max(rpm);
        }
        if self.lease.is_some_and(|(previous, _)| previous == request)
            && self.hardware.number(MODE) == Some(1.)
        {
            self.lease = Some((request, now + LEASE));
            return Ok("控制租约已更新".into());
        }

        self.restoring = true;
        let result = self.start_manual(target);
        if result.is_err() {
            self.restore();
        }
        result?;
        self.restoring = false;
        self.fallback = None;
        self.last_target = target;
        self.cooling_since = None;
        self.sampled = Instant::now();
        self.lease = Some((request, self.sampled + LEASE));
        Ok(format!("风扇控制已启用 · {target:.0} RPM"))
    }

    fn start_manual(&self, rpm: f64) -> Result<()> {
        self.conditions()?;
        let _ = self.hardware.set(MODE, 1.);
        let mut ready = self.await_manual(false, 20, 50)?;
        if !ready {
            // The mode write can take effect even when the firmware declined the toggle.
            self.conditions()?;
            let _ = self.hardware.set(TEST, 1.);
            ready = self.await_manual(true, 60, 100)?;
        }
        ensure!(ready, "固件未确认手动模式");
        self.conditions()?;
        let _ = self.hardware.set(TARGET, rpm);
        for _ in 0..20 {
            thread::sleep(Duration::from_millis(50));
            self.conditions()?;
            if self.hardware.number(MODE) == Some(1.)
                && self
                    .hardware
                    .number(TARGET)
                    .is_some_and(|read| (read - rpm).abs() <= 2.)
            {
                return Ok(());
            }
        }
        anyhow::bail!("固件未确认目标转速")
    }

    fn await_manual(&self, repeat_write: bool, attempts: usize, milliseconds: u64) -> Result<bool> {
        for _ in 0..attempts {
            if self.hardware.number(MODE) == Some(1.) {
                return Ok(true);
            }
            thread::sleep(Duration::from_millis(milliseconds));
            self.conditions()?;
            if repeat_write {
                let _ = self.hardware.set(MODE, 1.);
            }
        }
        Ok(self.hardware.number(MODE) == Some(1.))
    }

    fn conditions(&self) -> Result<(f64, f64, f64)> {
        ensure!(!STOP.load(Ordering::Relaxed), "风扇服务正在退出");
        ensure!(
            NSProcessInfo::processInfo().thermalState() < NSProcessInfoThermalState::Serious,
            "系统热压力升高，已交回系统控制"
        );
        let temperature = [
            *b"Tp01", *b"Tp05", *b"Tp09", *b"Tp0D", *b"Tp0Y", *b"Tp0b", *b"Tp0e", *b"Te05",
            *b"Te0S",
        ]
        .into_iter()
        .filter_map(|key| self.hardware.number(key))
        .filter(|value| (5.0..=125.0).contains(value))
        .reduce(f64::max)
        .context("温度读数丢失")?;
        ensure!(temperature < LIMIT, "保护触发 · 温度 {temperature:.0} °C");
        let minimum = self
            .hardware
            .number(*b"F0Mn")
            .context("固件最低转速不可读")?;
        let maximum = self
            .hardware
            .number(*b"F0Mx")
            .context("固件最高转速不可读")?
            .min(CEILING);
        ensure!(
            (500.0..=maximum).contains(&minimum) && maximum <= CEILING,
            "固件转速范围无效"
        );
        Ok((temperature, minimum, maximum))
    }

    fn watchdog(&mut self) {
        let Some((request, deadline)) = self.lease else {
            if self.restoring && self.sampled.elapsed() >= Duration::from_secs(1) {
                self.sampled = Instant::now();
                self.restore();
            }
            return;
        };
        if Instant::now() >= deadline {
            self.fallback = Some("lease-expired");
            self.restore();
        } else if self.sampled.elapsed() >= Duration::from_secs(1) {
            let now = Instant::now();
            let interval = now - self.sampled;
            self.sampled = now;
            let (temperature, minimum, maximum) = match self.conditions() {
                Ok(values) => values,
                Err(error) => {
                    eprintln!("Restoring automatic fan control: {error:#}");
                    self.fallback = Some("thermal-or-sensor");
                    self.restore();
                    return;
                }
            };
            let Ok(target) = target(request, temperature, minimum, maximum) else {
                self.fallback = Some("invalid-target");
                self.restore();
                return;
            };
            if self.hardware.number(MODE) != Some(1.0)
                || !self
                    .hardware
                    .number(*b"F0Ac")
                    .is_some_and(|rpm| rpm.is_finite() && rpm >= 100.)
            {
                self.fallback = Some("firmware-mode-or-rpm");
                self.restore();
                return;
            }
            let next = match request {
                FanRequest::Curve { end, .. } => {
                    let below = target < self.last_target && temperature < f64::from(end);
                    if below {
                        self.cooling_since.get_or_insert(now);
                    } else {
                        self.cooling_since = None;
                    }
                    let cooling = self.cooling_since.map(|start| now - start);
                    curve_step(
                        target,
                        self.last_target,
                        cooling,
                        interval,
                        temperature >= f64::from(end),
                    )
                }
                _ => target,
            }
            .clamp(minimum, maximum);
            if (next - self.last_target).abs() >= 1. {
                let _ = self.hardware.set(TARGET, next);
                let mut applied = false;
                for attempt in 0..5 {
                    if attempt != 0 {
                        thread::sleep(Duration::from_millis(75));
                    }
                    if self
                        .hardware
                        .number(TARGET)
                        .is_some_and(|value| (value - next).abs() <= 2.)
                    {
                        applied = true;
                        break;
                    }
                }
                if applied {
                    self.last_target = next;
                } else {
                    self.fallback = Some("target-unconfirmed");
                    self.restore();
                }
            }
        }
    }

    fn restore(&mut self) {
        self.lease = None;
        self.cooling_since = None;
        if !matches!(self.hardware.number(MODE), Some(0. | 3.)) {
            self.hardware.set(MODE, 0.);
        }
        if self.hardware.number(TEST).is_some_and(|value| value != 0.) {
            self.hardware.set(TEST, 0.);
        }
        for _ in 0..12 {
            if matches!(self.hardware.number(MODE), Some(0. | 3.)) {
                self.restoring = false;
                return;
            }
            thread::sleep(Duration::from_millis(50));
        }
        self.restoring = true;
    }
}

impl Drop for Control {
    fn drop(&mut self) {
        for _ in 0..4 {
            self.restore();
            if !self.restoring {
                break;
            }
            thread::sleep(Duration::from_millis(100));
        }
    }
}

fn curve_step(
    desired: f64,
    current: f64,
    cooling: Option<Duration>,
    elapsed: Duration,
    at_ceiling: bool,
) -> f64 {
    if at_ceiling || desired >= current + CHANGE_DEADBAND {
        desired
    } else if desired < current && cooling.is_some_and(|duration| duration >= COOLDOWN) {
        desired.max(current - DROP_PER_SECOND * elapsed.as_secs_f64().min(2.))
    } else {
        current
    }
}

fn target(request: FanRequest, temperature: f64, minimum: f64, maximum: f64) -> Result<f64> {
    ensure!(
        temperature < LIMIT
            && (500.0..=CEILING).contains(&maximum)
            && (500.0..=maximum).contains(&minimum),
        "超出已确认的硬件范围"
    );
    match request {
        FanRequest::Fixed(value) if (minimum..=maximum).contains(&f64::from(value)) => {
            Ok(value.into())
        }
        FanRequest::Curve { start, end }
            if start >= 30 && end <= 80 && end.saturating_sub(start) >= 10 =>
        {
            Ok(minimum
                + ((temperature - f64::from(start)) / f64::from(end - start)).clamp(0., 1.)
                    * (maximum - minimum))
        }
        _ => anyhow::bail!("请求转速超出固件限制"),
    }
}

fn supported() -> bool {
    let mut model = [0_u8; 32];
    let mut length = model.len();
    // The returned size includes the terminating byte.
    let result = unsafe {
        libc::sysctlbyname(
            c"hw.model".as_ptr(),
            model.as_mut_ptr().cast(),
            &mut length,
            std::ptr::null_mut(),
            0,
        )
    };
    result == 0 && model.get(..length) == Some(b"Mac16,10\0".as_slice())
}

type Ref = *const c_void;
#[link(name = "Security", kind = "framework")]
unsafe extern "C" {
    static kSecGuestAttributeAudit: Ref;
    fn SecCodeCopyGuestWithAttributes(
        host: Ref,
        attributes: Ref,
        flags: u32,
        guest: *mut Ref,
    ) -> i32;
    fn SecRequirementCreateWithString(text: Ref, flags: u32, requirement: *mut Ref) -> i32;
    fn SecCodeCheckValidity(guest: Ref, flags: u32, requirement: Ref) -> i32;
}
#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFRelease(object: Ref);
}

fn client_requirement() -> Result<String> {
    let anchor = match (
        option_env!("CHERRY_SIGN_TEAM"),
        option_env!("CHERRY_LOCAL_CERTIFICATE"),
    ) {
        (Some(team), None)
            if team.len() == 10
                && team
                    .bytes()
                    .all(|byte| byte.is_ascii_uppercase() || byte.is_ascii_digit()) =>
        {
            format!("anchor apple generic and certificate leaf[subject.OU] = \"{team}\"")
        }
        (None, Some(fingerprint))
            if fingerprint.len() == 40
                && fingerprint.bytes().all(|byte| byte.is_ascii_hexdigit()) =>
        {
            format!("certificate leaf = H\"{fingerprint}\"")
        }
        _ => anyhow::bail!("fan service requires a configured signing identity"),
    };
    Ok(format!(
        "{anchor} and (identifier \"local.sean.MiniCare\" or identifier \"local.sean.MiniCare.monitor\")"
    ))
}

fn authorize(peer: &UnixStream, requirement: &str) -> Result<()> {
    let uid = fs::metadata("/dev/console")?.uid();
    let mut token = [0_u32; 8];
    let mut length = size_of_val(&token) as libc::socklen_t;
    // The kernel supplies the actual audit token attached to this socket.
    let status = unsafe {
        libc::getsockopt(
            peer.as_raw_fd(),
            libc::SOL_LOCAL,
            libc::LOCAL_PEERTOKEN,
            token.as_mut_ptr().cast(),
            &mut length,
        )
    };
    ensure!(
        status == 0 && length as usize == size_of_val(&token) && uid >= 500 && token[1] == uid,
        "client is outside the active login session"
    );
    let expression = NSString::from_str(requirement);
    objc2::rc::autoreleasepool(|_| unsafe {
        let blob = NSData::with_bytes(std::slice::from_raw_parts(
            token.as_ptr().cast(),
            size_of_val(&token),
        ));
        let key = kSecGuestAttributeAudit
            .cast::<NSString>()
            .as_ref()
            .context("missing audit dictionary key")?;
        let attributes = NSDictionary::from_slices(&[key], &[&*blob]);
        let (mut guest, mut requirement) = (std::ptr::null(), std::ptr::null());
        ensure!(
            SecCodeCopyGuestWithAttributes(
                std::ptr::null(),
                std::ptr::from_ref(&*attributes).cast(),
                0,
                &mut guest
            ) == 0
                && !guest.is_null(),
            "Cannot locate signed client"
        );
        let status = SecRequirementCreateWithString(
            (&*expression as *const NSString).cast(),
            0,
            &mut requirement,
        );
        let accepted = status == 0
            && !requirement.is_null()
            && SecCodeCheckValidity(guest, 0, requirement) == 0;
        if !requirement.is_null() {
            CFRelease(requirement);
        }
        CFRelease(guest);
        ensure!(accepted, "unrecognized client signature");
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn curve_rises_immediately_and_descends_after_a_sustained_cooldown() {
        let tick = Duration::from_secs(1);
        assert_eq!(curve_step(2_800., 2_000., None, tick, false), 2_800.);
        assert_eq!(
            curve_step(1_400., 2_000., Some(COOLDOWN - tick), tick, false),
            2_000.
        );
        assert_eq!(
            curve_step(1_400., 2_000., Some(COOLDOWN), tick, false),
            1_900.
        );
        assert_eq!(curve_step(4_200., 4_185., None, tick, true), 4_200.);
        assert_eq!(curve_step(2_010., 2_000., None, tick, false), 2_000.);
    }

    #[test]
    fn upper_bound_and_thermal_guard_apply_to_all_manual_modes() {
        assert!(target(FanRequest::Fixed(4_201), 50., 1_000., 4_200.).is_err());
        assert!(target(FanRequest::Fixed(900), 50., 1_000., 4_200.).is_err());
        assert!(target(FanRequest::Fixed(2_000), 85., 1_000., 4_200.).is_err());
        assert!(
            target(
                FanRequest::Curve { start: 50, end: 75 },
                85.,
                1_000.,
                4_200.
            )
            .is_err()
        );
        assert_eq!(
            target(
                FanRequest::Curve { start: 50, end: 75 },
                75.,
                1_000.,
                4_100.
            )
            .unwrap(),
            4_100.
        );
    }
}
