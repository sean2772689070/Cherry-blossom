use std::{
    cell::RefCell,
    fs,
    os::{fd::AsRawFd, unix::fs::OpenOptionsExt},
    process::{Child, Command, Stdio},
    sync::mpsc::{self, Receiver, SyncSender},
    time::{Duration, Instant},
};

use anyhow::{Context, Result, ensure};
use objc2::runtime::{AnyObject, NSObject, NSObjectProtocol, Sel};
use objc2::{DefinedClass, MainThreadMarker, MainThreadOnly, define_class, rc::Retained, sel};
use objc2_app_kit::{
    NSApplication, NSApplicationActivationPolicy, NSEventMask, NSEventModifierFlags, NSEventType,
    NSMenu, NSMenuItem, NSStatusBar, NSStatusItem,
};
use objc2_foundation::{NSString, NSTimer};

use crate::{
    metrics::{self, Collector, Snapshot},
    store::{Metric, Preferences, Store},
};

pub fn run(store: Store) -> Result<()> {
    let marker = MainThreadMarker::new().context("菜单栏必须在主线程运行")?;
    let lock = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(store.data.join("agent.lock"))?;
    // The open file keeps the single-instance lock until the menu agent exits.
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Ok(());
    }

    let (request, jobs) = mpsc::sync_channel::<Preferences>(0);
    let (result, inbox) = mpsc::sync_channel(1);
    let sampler_store = store.clone();
    std::thread::Builder::new()
        .name("status-sampling".into())
        .spawn(move || {
            let Ok(mut collector) = Collector::new() else {
                return;
            };
            let mut last_lease = None::<Instant>;
            while let Ok(preferences) = jobs.recv() {
                if !sampler_store.preview
                    && last_lease.is_none_or(|last| last.elapsed() >= Duration::from_secs(5))
                {
                    super::hardware::renew(&sampler_store);
                    last_lease = Some(Instant::now());
                }
                let hardware = preferences.metrics.iter().any(|metric| {
                    matches!(metric, Metric::Gpu | Metric::Temperature | Metric::Fan)
                });
                let snapshot = collector.poll(false, hardware);
                if result
                    .send(status_line(
                        &preferences,
                        snapshot,
                        crate::maintenance::jobs::available(&sampler_store),
                    ))
                    .is_err()
                {
                    break;
                }
            }
        })?;

    if !store.preview {
        let store = store.clone();
        std::thread::Builder::new()
            .name("development-daily-check".into())
            .spawn(move || {
                loop {
                    crate::maintenance::jobs::daily_check(&store);
                    std::thread::sleep(Duration::from_secs(3600));
                }
            })?;
    }

    let app = NSApplication::sharedApplication(marker);
    app.setActivationPolicy(NSApplicationActivationPolicy::Accessory);
    let item = NSStatusBar::systemStatusBar().statusItemWithLength(-1.0);
    let menu = NSMenu::new(marker);
    let controller = Agent::alloc(marker).set_ivars(AgentState {
        item,
        menu,
        request,
        inbox,
        store,
        mouse: RefCell::new(None),
        next: RefCell::new(None),
        panel: RefCell::new(None),
    });
    // NSObject initializes the Rust-defined instance before AppKit callbacks.
    let controller: Retained<Agent> = unsafe { objc2::msg_send![super(controller), init] };
    controller.configure()?;
    let target = &*controller;
    // The method on the target receives this timer as its sole argument.
    let timer = unsafe {
        NSTimer::scheduledTimerWithTimeInterval_target_selector_userInfo_repeats(
            1.,
            target,
            sel!(updateStatus:),
            None,
            true,
        )
    };
    timer.setTolerance(0.15);
    app.run();
    timer.invalidate();
    controller.close_panel();
    Ok(())
}

struct AgentState {
    item: Retained<NSStatusItem>,
    menu: Retained<NSMenu>,
    request: SyncSender<Preferences>,
    inbox: Receiver<String>,
    store: Store,
    next: RefCell<Option<Instant>>,
    panel: RefCell<Option<Child>>,
    mouse: RefCell<Option<super::mouse::Driver>>,
}

define_class!(
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[ivars = AgentState]
    struct Agent;

    unsafe impl NSObjectProtocol for Agent {}

    impl Agent {
        #[unsafe(method(updateStatus:))]
        fn update_status(&self, _: &NSTimer) {
            let state = self.ivars();
            if let Ok(text) = state.inbox.try_recv()
                && let Some(button) = state.item.button(self.mtm()) {
                let width = state.store.preferences().maximum_width.clamp(120., 800.);
                state.item.setLength(-1.0);
                button.setTitle(&NSString::from_str(&text));
                state.item.setLength(button.intrinsicContentSize().width.min(width));
            }
            if state.next.borrow().is_some_and(|next| next > Instant::now()) { return; }
            let preferences = state.store.preferences();
            if !state.store.preview {
                let mut mouse = state.mouse.borrow_mut();
                if !preferences.mouse.enabled { mouse.take(); }
                else if let Some(driver) = mouse.as_ref() { driver.update(preferences.mouse.clone()); }
                else { *mouse = super::mouse::Driver::start(preferences.mouse.clone(), self.mtm()).ok(); }
            }
            let interval = Duration::from_secs_f64(preferences.interval.clamp(1., 10.));
            if state.request.try_send(preferences).is_ok() {
                state.next.replace(Some(Instant::now() + interval));
            }
        }

        #[unsafe(method(statusClicked:))]
        fn clicked(&self, _: &AnyObject) {
            let state = self.ivars();
            let marker = self.mtm();
            let app = NSApplication::sharedApplication(marker);
            let right_click = app.currentEvent().is_some_and(|event| {
                event.r#type() == NSEventType::RightMouseUp
                    || event.modifierFlags().contains(NSEventModifierFlags::Control)
            });
            if right_click {
                if let Some(button) = state.item.button(marker) {
                    state.item.setMenu(Some(&state.menu));
                    // While installed, the NSMenu receives the click instead of the target.
                    unsafe { button.performClick(None); }
                    state.item.setMenu(None);
                }
                return;
            }
            if self.close_panel() { return; }
            let Some(button) = state.item.button(marker) else { return };
            let Some(window) = button.window() else { return };
            let bounds = window.frame();
            let params = [
                (bounds.origin.x + bounds.size.width / 2.).to_string(),
                bounds.origin.y.to_string(),
            ];
            if let Ok(child) = launch_feature(&state.store, "--panel", &params) {
                state.panel.replace(Some(child));
            }
        }

        #[unsafe(method(showOverview:))]
        fn show_overview(&self, _: &AnyObject) {
            let _ = launch_feature(&self.ivars().store, "--overview", &[]);
        }

        #[unsafe(method(showPreferences:))]
        fn show_preferences(&self, _: &AnyObject) {
            let _ = launch_feature(&self.ivars().store, "--settings", &[]);
        }

        #[unsafe(method(stopCherry:))]
        fn stop(&self, _: &AnyObject) {
            self.close_panel();
            let _ = std::fs::remove_file(self.ivars().store.data.join("agent.ready"));
            let app = NSApplication::sharedApplication(self.mtm());
            app.terminate(None);
        }
    }
);

impl Agent {
    fn configure(&self) -> Result<()> {
        let state = self.ivars();
        let marker = self.mtm();
        let button = state.item.button(marker).context("无法创建菜单栏入口")?;
        // Target and action remain valid while the lease in run owns Agent.
        unsafe {
            button.setTarget(Some(self));
            button.setAction(Some(sel!(statusClicked:)));
        }
        button.sendActionOn(NSEventMask::LeftMouseUp | NSEventMask::RightMouseUp);
        button.setTitle(&NSString::from_str("Cherry"));
        self.add_menu("打开系统概览", sel!(showOverview:));
        self.add_menu("监控设置", sel!(showPreferences:));
        state.menu.addItem(&NSMenuItem::separatorItem(marker));
        self.add_menu("退出菜单栏监控", sel!(stopCherry:));
        Ok(())
    }

    fn add_menu(&self, title: &str, action: Sel) {
        // Each registered selector takes exactly the NSMenuItem sender.
        unsafe {
            let item = self.ivars().menu.addItemWithTitle_action_keyEquivalent(
                &NSString::from_str(title),
                Some(action),
                &NSString::from_str(""),
            );
            item.setTarget(Some(self));
        }
    }

    fn close_panel(&self) -> bool {
        let Some(mut panel) = self.ivars().panel.take() else {
            return false;
        };
        if matches!(panel.try_wait(), Ok(None)) {
            let _ = panel.kill();
            let _ = panel.wait();
            true
        } else {
            false
        }
    }
}

fn launch_feature(store: &Store, feature: &str, arguments: &[String]) -> Result<Child> {
    let executable = std::env::current_exe()?;
    let app = executable
        .ancestors()
        .filter(|path| path.extension().is_some_and(|ext| ext == "app"))
        .last();
    let host = if let Some(app) = app {
        if feature == "--panel" {
            app.join("Contents/Library/CherryPanel.app/Contents/MacOS/CherryPanel")
        } else {
            app.join("Contents/MacOS/CherryBlossom")
        }
    } else {
        executable
    };
    ensure!(host.is_file(), "无法找到概览应用");
    let mut command = Command::new(host);
    if store.preview {
        command.arg("--preview");
    }
    command
        .arg(feature)
        .args(arguments)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    Ok(command.spawn()?)
}

pub fn launch_from_app() -> Result<()> {
    let executable = std::env::current_exe()?;
    let host = executable
        .parent()
        .and_then(std::path::Path::parent)
        .context("找不到应用资源")?;
    let helper = host.join("Library/LoginItems/CherryMonitor.app");
    ensure!(helper.is_dir(), "未找到菜单栏组件");
    let status = Command::new("/usr/bin/open")
        .args(["-g", "--"])
        .arg(&helper)
        .status()?;
    ensure!(status.success(), "菜单栏组件启动失败");
    Ok(())
}

pub fn launch_item(enable: bool) -> Result<String> {
    if local_bundle()?.is_some() {
        return local_login_item(enable);
    }
    #[link(name = "ServiceManagement", kind = "framework")]
    unsafe extern "C" {}
    let identifier = NSString::from_str("local.sean.MiniCare.monitor");
    // This service identifier belongs to the embedded LoginItems application.
    unsafe {
        let service: Retained<AnyObject> = objc2::msg_send![
            objc2::class!(SMAppService), loginItemServiceWithIdentifier: &*identifier
        ];
        let mut error: Option<Retained<objc2_foundation::NSError>> = None;
        let success: bool = if enable {
            objc2::msg_send![&*service, registerAndReturnError: &mut error]
        } else {
            objc2::msg_send![&*service, unregisterAndReturnError: &mut error]
        };
        ensure!(
            success,
            "{}",
            error.map_or_else(
                || "登录项更新失败".to_owned(),
                |error| error.localizedDescription().to_string()
            )
        );
        let status: isize = objc2::msg_send![&*service, status];
        Ok(if enable && status == 2 {
            "登录项等待在系统设置中批准".into()
        } else if enable {
            "已启用登录时运行".into()
        } else {
            "已停用登录时运行".into()
        })
    }
}

const LOCAL_AGENT: &str = "local.sean.MiniCare.monitor.local";

fn local_bundle() -> Result<Option<std::path::PathBuf>> {
    let binary = std::env::current_exe()?;
    let app = binary
        .ancestors()
        .filter(|path| path.extension().is_some_and(|ext| ext == "app"))
        .last();
    let Some(app) = app else { return Ok(None) };
    let info = plist::Value::from_file(app.join("Contents/Info.plist"))?;
    let local = info
        .as_dictionary()
        .and_then(|data| data.get("CherryLocalBuild"))
        .and_then(plist::Value::as_boolean);
    Ok((local == Some(true)).then(|| app.to_owned()))
}

fn local_login_item(enable: bool) -> Result<String> {
    use std::os::unix::fs::MetadataExt as _;
    let app = local_bundle()?.context("找不到本机应用")?;
    let home = std::env::home_dir()
        .context("找不到用户目录")?
        .canonicalize()?;
    let folder = home.join("Library/LaunchAgents");
    let path = folder.join(format!("{LOCAL_AGENT}.plist"));
    let uid = unsafe { libc::getuid() };
    let domain = format!("gui/{uid}");
    let service = format!("{domain}/{LOCAL_AGENT}");
    let executable =
        app.join("Contents/Library/LoginItems/CherryMonitor.app/Contents/MacOS/CherryMonitor");
    let path_arg = path.to_str().context("登录项路径无效")?;
    let command = |args: &[&str]| Command::new("/bin/launchctl").args(args).output();
    let already = command(&["print", &service])?.status.success();
    if enable && already {
        return Ok("已启用本机登录时运行".into());
    }

    if let Ok(info) = path.symlink_metadata() {
        ensure!(
            info.is_file() && info.uid() == uid && folder.canonicalize()? == folder,
            "同名登录项不属于本机应用"
        );
        let value = plist::Value::from_file(&path)?;
        let item = value.as_dictionary().context("同名登录项格式不符")?;
        ensure!(
            item.get("Label").and_then(plist::Value::as_string) == Some(LOCAL_AGENT)
                && item
                    .get("ProgramArguments")
                    .and_then(plist::Value::as_array)
                    .and_then(|args| args.first())
                    .and_then(plist::Value::as_string)
                    .map(std::path::Path::new)
                    == Some(&executable),
            "同名登录项不属于当前应用"
        );
    }
    if !enable {
        if already {
            let result = command(&["bootout", &service])?;
            ensure!(
                result.status.success(),
                "无法停用登录项 · {}",
                String::from_utf8_lossy(&result.stderr)
            );
        }
        if path.exists() {
            fs::remove_file(&path)?;
        }
        return Ok("已停用本机登录时运行".into());
    }
    ensure!(executable.is_file(), "找不到本机登录组件");
    fs::create_dir_all(&folder)?;
    ensure!(
        folder.canonicalize()? == folder && folder.metadata()?.uid() == uid,
        "登录项目录不属于当前用户或包含链接"
    );
    if !path.exists() {
        let temporary = folder.join(format!(".cherry-login-{}", uuid::Uuid::new_v4()));
        let data = plist::Value::Dictionary(plist::Dictionary::from_iter([
            ("Label", plist::Value::String(LOCAL_AGENT.into())),
            (
                "ProgramArguments",
                plist::Value::Array(vec![plist::Value::String(
                    executable.to_str().context("应用路径无效")?.into(),
                )]),
            ),
            ("RunAtLoad", plist::Value::Boolean(true)),
        ]));
        let mut staged = crate::store::exclusive_file(&temporary)?;
        let result = (|| -> Result<()> {
            data.to_writer_xml(&mut staged)?;
            staged.sync_all()?;
            fs::hard_link(&temporary, &path)?;
            Ok(())
        })();
        let _ = fs::remove_file(temporary);
        result?;
    }
    let result = command(&["bootstrap", &domain, path_arg])?;
    ensure!(
        result.status.success(),
        "本机登录项无法启动 · {}",
        String::from_utf8_lossy(&result.stderr)
    );
    Ok("已启用本机登录时运行".into())
}

fn status_line(preferences: &Preferences, snapshot: &Snapshot, updates: usize) -> String {
    let sample = snapshot.history.back().copied().unwrap_or_default();
    let parts = preferences
        .metrics
        .iter()
        .map(|metric| {
            let value = match metric {
                Metric::Cpu => metrics::percentage(sample.cpu),
                Metric::Memory => metrics::percentage(sample.memory),
                Metric::Network => format!(
                    "↓{} ↑{}",
                    metrics::transfer(sample.receive),
                    metrics::transfer(sample.transmit)
                ),
                Metric::Disk => {
                    let disk = snapshot
                        .volumes
                        .iter()
                        .find(|disk| disk.mount == preferences.disk_path)
                        .or_else(|| {
                            snapshot
                                .volumes
                                .iter()
                                .find(|disk| disk.mount == std::path::Path::new("/"))
                        });
                    metrics::percentage(disk.and_then(|disk| {
                        metrics::ratio(disk.capacity.saturating_sub(disk.available), disk.capacity)
                    }))
                }
                Metric::Gpu => metrics::percentage(sample.gpu),
                Metric::Temperature => snapshot
                    .hardware
                    .temperature
                    .map_or_else(|| "—".into(), |value| format!("{value:.0}°")),
                Metric::Fan => snapshot
                    .hardware
                    .fans
                    .first()
                    .map_or_else(|| "—".into(), |value| format!("{value:.0}")),
            };
            if preferences.show_labels {
                format!("{} {value}", metric.abbreviation())
            } else {
                value
            }
        })
        .collect::<Vec<_>>();
    let mut parts = parts;
    if updates > 0 {
        parts.push(format!("↑{updates}"));
    }
    parts.join(if preferences.separators {
        "  ·  "
    } else {
        "  "
    })
}
