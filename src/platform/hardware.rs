use std::process::Command;

use plist::Value;

#[derive(Clone, Default, serde::Deserialize, serde::Serialize)]
pub struct Hardware {
    pub gpu: Option<f64>,
    pub temperature: Option<f64>,
    pub fans: Vec<f64>,
}

#[derive(Default)]
pub struct SensorReader {
    smc: Option<super::smc::Connection>,
}

impl SensorReader {
    pub fn read(&mut self) -> Hardware {
        let gpu = gpu_activity();
        if self.smc.is_none() {
            self.smc = super::smc::Connection::open();
        }
        let Some(smc) = self.smc.as_ref() else {
            return Hardware {
                gpu,
                ..Hardware::default()
            };
        };
        let temperatures = [
            *b"Tp01", *b"Tp05", *b"Tp09", *b"Tp0D", *b"Tp0H", *b"Tp0L", *b"Tp0P", *b"Tp0T",
        ]
        .into_iter()
        .filter_map(|key| smc.number(key))
        .filter(|value| (5.0..=120.0).contains(value));
        let temperature = temperatures.reduce(f64::max);
        let fan_count = smc.number(*b"FNum").unwrap_or(0.0).clamp(0.0, 9.0) as u8;
        let fans = (0..fan_count)
            .filter_map(|fan| smc.number([b'F', b'0' + fan, b'A', b'c']))
            .filter(|rpm| (0.0..=30_000.).contains(rpm))
            .collect();
        Hardware {
            gpu,
            temperature,
            fans,
        }
    }
}

fn gpu_activity() -> Option<f64> {
    let output = Command::new("/usr/sbin/ioreg")
        .args(["-arc", "IOAccelerator", "-d", "1"])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let value = Value::from_reader_xml(output.stdout.as_slice()).ok()?;
    value
        .as_array()?
        .iter()
        .filter_map(|device| {
            let stats = device
                .as_dictionary()?
                .get("PerformanceStatistics")?
                .as_dictionary()?;
            [
                "Device Utilization %",
                "GPU Activity(%)",
                "Renderer Utilization %",
            ]
            .into_iter()
            .find_map(|key| {
                let value = stats.get(key)?;
                value
                    .as_real()
                    .or_else(|| value.as_unsigned_integer().map(|value| value as f64))
            })
        })
        .filter(|value| (0.0..=100.0).contains(value))
        .reduce(f64::max)
}

pub use super::fan_protocol::FanRequest;
use super::fan_protocol::{FanCommand, SOCKET};

pub fn curve_settings(store: &crate::store::Store) -> (u8, u8) {
    let remembered = store.data.join("fan-curve.json");
    if let Ok((start, end)) = crate::store::read_json::<(u8, u8)>(&remembered)
        && start >= 30
        && end <= 80
        && end.saturating_sub(start) >= 10
    {
        return (start, end);
    }
    if let Ok(config) =
        crate::store::read_json::<serde_json::Value>(&store.data.join("previous-v1/fan.json"))
    {
        let threshold = |key| {
            config[key]
                .as_f64()
                .and_then(|value| (30. ..=80.).contains(&value).then_some(value.round() as u8))
        };
        if let (Some(start), Some(end)) = (threshold("start"), threshold("end"))
            && end.saturating_sub(start) >= 10
        {
            return (start, end);
        }
    }
    (50, 75)
}

pub fn request(mode: FanRequest, store: &crate::store::Store) -> anyhow::Result<String> {
    let path = store.data.join("fan-session.json");
    if matches!(mode, FanRequest::Automatic) {
        match std::fs::remove_file(&path) {
            Ok(()) => (),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => (),
            Err(error) => return Err(error.into()),
        }
    }
    let status = send(FanCommand::Set(mode))?;
    if let FanRequest::Curve { start, end } = mode {
        let _ = crate::store::write_json(&store.data.join("fan-curve.json"), &(start, end));
    }
    if !matches!(mode, FanRequest::Automatic)
        && let Err(error) = crate::store::write_json(&path, &mode)
    {
        let _ = send(FanCommand::Set(FanRequest::Automatic));
        return Err(error);
    }
    Ok(status)
}

pub fn renew(store: &crate::store::Store) {
    let path = store.data.join("fan-session.json");
    if let Ok(mode) = crate::store::read_json::<FanRequest>(&path) {
        let _ = send(FanCommand::Renew(mode));
    }
}

pub fn status() -> anyhow::Result<String> {
    send(FanCommand::Status)
}

fn send(command: FanCommand) -> anyhow::Result<String> {
    use anyhow::Context as _;
    use std::io::{Read, Write};
    use std::os::{fd::AsRawFd, unix::net::UnixStream};
    use std::time::Duration;
    let mut connection = UnixStream::connect(SOCKET).context("请在签名的应用中批准风扇控制服务")?;
    let (mut uid, mut gid) = (0, 0);
    anyhow::ensure!(
        unsafe { libc::getpeereid(connection.as_raw_fd(), &mut uid, &mut gid) } == 0 && uid == 0,
        "风扇连接未由系统服务提供"
    );
    connection.set_write_timeout(Some(Duration::from_secs(2)))?;
    connection.set_read_timeout(Some(Duration::from_secs(10)))?;
    let message = serde_json::to_vec(&command)?;
    connection.write_all(&message)?;
    connection.shutdown(std::net::Shutdown::Write)?;
    let mut reply = String::new();
    connection.take(4096).read_to_string(&mut reply)?;
    let (ok, message): (bool, String) = serde_json::from_str(&reply)?;
    anyhow::ensure!(ok, "{message}");
    Ok(message)
}

pub fn register() -> anyhow::Result<String> {
    use objc2::rc::Retained;
    use objc2::runtime::AnyObject;
    use objc2_foundation::{NSError, NSString};

    #[link(name = "ServiceManagement", kind = "framework")]
    unsafe extern "C" {}

    let executable = std::env::current_exe()?;
    let plist = "local.sean.MiniCare.fan.plist";
    let bundle = executable
        .parent()
        .and_then(std::path::Path::parent)
        .ok_or_else(|| anyhow::anyhow!("无法定位应用包"))?;
    anyhow::ensure!(
        bundle.join("Library/LaunchDaemons").join(plist).is_file(),
        "此构建未包含签名的风扇控制服务"
    );
    // ServiceManagement can only register the daemon plist from this app bundle.
    unsafe {
        let name = NSString::from_str(plist);
        let service: Retained<AnyObject> = objc2::msg_send![
            objc2::class!(SMAppService), daemonServiceWithPlistName: &*name
        ];
        let status: isize = objc2::msg_send![&*service, status];
        if status == 1 {
            return Ok("风扇服务已启用".into());
        }
        if status == 2 {
            return Ok("风扇服务等待在系统设置中批准".into());
        }
        let mut error: Option<Retained<NSError>> = None;
        let result: bool = objc2::msg_send![&*service, registerAndReturnError: &mut error];
        anyhow::ensure!(
            result,
            "{}",
            error.map_or_else(
                || "风扇服务注册失败".into(),
                |error| error.localizedDescription().to_string()
            )
        );
        Ok("风扇服务已提交注册。若系统要求，请在系统设置中批准。".into())
    }
}
