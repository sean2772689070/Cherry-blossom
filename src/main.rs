mod maintenance;
mod metrics;
mod metrics_history;
mod platform;
mod store;
mod ui;

use std::{env, time::Duration};

use anyhow::Result;
use store::Store;

fn main() {
    if let Err(error) = run() {
        eprintln!("Cherry blossom · {error:#}");
        std::process::exit(1);
    }
}

fn run() -> Result<()> {
    let mut flags: Vec<_> = env::args().skip(1).collect();
    let preview = flags.iter().any(|flag| flag == "--preview");
    flags.retain(|flag| flag != "--preview");
    if flags.is_empty()
        && env::current_exe()?
            .file_name()
            .is_some_and(|name| name == "CherryPanel")
    {
        flags.push("--panel".into());
    }
    let store = Store::open(preview)?;
    if flags.first().is_some_and(|flag| flag == "--diagnostics") {
        let mut monitor = metrics::Collector::new()?;
        monitor.poll(true, true);
        std::thread::sleep(Duration::from_millis(1_050));
        let state = monitor.poll(false, false);
        let sample = state.history.back().copied().unwrap_or_default();
        println!(
            "CPU={} MEMORY={} RECEIVE={} TRANSMIT={} DISK_READ={} DISK_WRITE={} INTERFACES={} APPS={} VOLUMES={} CORES={}",
            metrics::percentage(sample.cpu),
            metrics::percentage(sample.memory),
            metrics::transfer(sample.receive),
            metrics::transfer(sample.transmit),
            metrics::transfer(sample.disk_read),
            metrics::transfer(sample.disk_write),
            state.interfaces.len(),
            state.processes.len(),
            state.volumes.len(),
            state.cores.len()
        );
        return Ok(());
    }
    match flags.first().map(String::as_str) {
        Some("--migrate-data") => {
            let migration = store.migrate()?;
            println!(
                "Migration saved {} entries, {} need review",
                migration.saved.len(),
                migration.issues.len()
            );
            for issue in migration.issues {
                eprintln!("{issue}");
            }
            return Ok(());
        }
        Some("--register-login" | "--unregister-login") => {
            anyhow::ensure!(!preview, "预览模式下不注册登录项");
            println!(
                "{}",
                platform::agent::launch_item(flags[0] == "--register-login")?
            );
            return Ok(());
        }
        Some("--mouse-permission" | "--mouse-hid-permission") => {
            use platform::monitor_link::{MousePermission, request_mouse_permission};
            let permission = if flags[0] == "--mouse-permission" {
                MousePermission::Accessibility
            } else {
                MousePermission::InputMonitoring
            };
            request_mouse_permission(&store, permission)?;
            println!("已向菜单栏组件提交系统授权请求");
            return Ok(());
        }
        Some("--mouse-windows") => {
            anyhow::ensure!(!preview, "请在本机应用中设置滚轮");
            let mut preferences = store.preferences();
            preferences.mouse.windows_preset();
            return store.save_preferences(&preferences);
        }
        Some("--mouse-pause" | "--mouse-resume") => {
            anyhow::ensure!(!preview, "请在本机应用中调整鼠标");
            return platform::mouse::set_paused(&store, flags[0] == "--mouse-pause");
        }
        Some("--mouse-status") => {
            let status = platform::mouse::read_runtime(&store);
            println!("{}", serde_json::to_string(&status)?);
            return Ok(());
        }
        Some("--fan-status") => {
            println!("{}", platform::hardware::status()?);
            return Ok(());
        }
        Some("--fan-automatic" | "--fan-curve") => {
            use platform::hardware::FanRequest;
            anyhow::ensure!(!preview, "预览模式下不修改风扇控制");
            let request = if flags[0] == "--fan-automatic" {
                FanRequest::Automatic
            } else {
                let (start, end) = platform::hardware::curve_settings(&store);
                FanRequest::Curve { start, end }
            };
            println!("{}", platform::hardware::request(request, &store)?);
            return Ok(());
        }
        Some("--register-fan") => {
            anyhow::ensure!(!preview, "预览模式下不注册风扇服务");
            println!("{}", platform::hardware::register()?);
            return Ok(());
        }
        Some("--development-worker") => return maintenance::jobs::worker(&store),
        Some("--development-check") => {
            maintenance::jobs::daily_check(&store);
            return Ok(());
        }
        _ => (),
    }
    let agent = flags.first().is_some_and(|flag| flag == "--agent")
        || env::current_exe()?
            .file_name()
            .is_some_and(|name| name == "CherryMonitor");
    if agent {
        return platform::agent::run(store);
    }
    ui::run(store, flags);
    Ok(())
}
