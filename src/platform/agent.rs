use std::{
    cell::{Cell, RefCell},
    fs,
    os::{fd::AsRawFd, unix::fs::OpenOptionsExt},
    process::{Child, Command, Stdio},
    sync::{
        Arc,
        atomic::Ordering,
        mpsc::{self, Receiver, SyncSender},
    },
    time::{Duration, Instant},
};

use anyhow::{Context, Result, ensure};
use objc2::runtime::{AnyObject, NSObject, NSObjectProtocol, Sel};
use objc2::{DefinedClass, MainThreadMarker, MainThreadOnly, define_class, rc::Retained, sel};
use objc2_app_kit::{
    NSApplication, NSApplicationActivationPolicy, NSEventMask, NSEventModifierFlags, NSEventType,
    NSFont, NSLineBreakMode, NSMenu, NSMenuItem, NSScreen, NSStatusBar, NSStatusBarButton,
    NSStatusItem, NSWorkspace,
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

    let telemetry = Arc::new(super::monitor_link::Shared::default());
    let _endpoint = super::monitor_link::Endpoint::start(&store, telemetry.clone())?;
    let samples = telemetry.clone();
    let (request, jobs) = mpsc::sync_channel::<Preferences>(0);
    let (result, inbox) = mpsc::sync_channel(1);
    let sampler_store = store.clone();
    let sampler = std::thread::Builder::new()
        .name("status-sampling".into())
        .spawn(move || {
            let Ok(mut collector) = Collector::new() else {
                return;
            };
            let mut preferences = sampler_store.preferences();
            let mut next_status = Instant::now();
            let mut was_paused = false;
            let mut history = crate::metrics_history::History::load(&sampler_store);
            let mut last_recorded = None;
            let mut last_saved = Instant::now();
            loop {
                if samples.quit.load(Ordering::Acquire) {
                    break;
                }
                match jobs.recv_timeout(Duration::from_secs(1)) {
                    Ok(current) => preferences = current,
                    Err(mpsc::RecvTimeoutError::Timeout) => (),
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                }
                let paused = super::monitor_link::paused(&sampler_store);
                let (_, ranking) = samples.requests();
                let snapshot = if paused {
                    was_paused = true;
                    samples
                        .snapshot
                        .lock()
                        .map(|value| value.clone())
                        .unwrap_or_default()
                } else {
                    if std::mem::take(&mut was_paused) {
                        collector.reset();
                    }
                    let mut snapshot = collector.poll(ranking, true).clone();
                    if let Some(point) = snapshot.history.back()
                        && last_recorded != Some(point.timestamp)
                    {
                        history.record(*point);
                        last_recorded = Some(point.timestamp);
                    }
                    if last_saved.elapsed() >= Duration::from_secs(60) && !sampler_store.preview {
                        if let Err(error) = history.save(&sampler_store) {
                            eprintln!("无法保存监控趋势 · {error:#}");
                        }
                        last_saved = Instant::now();
                    }
                    snapshot.minute_history = history.readings();
                    if let Ok(mut value) = samples.snapshot.lock() {
                        *value = snapshot.clone();
                    }
                    snapshot
                };
                if !paused && Instant::now() < next_status {
                    continue;
                }
                next_status =
                    Instant::now() + Duration::from_secs_f64(preferences.interval.clamp(1., 10.));
                if matches!(
                    result.try_send(status_parts(
                        &preferences,
                        &snapshot,
                        crate::maintenance::jobs::available(&sampler_store),
                        paused,
                    )),
                    Err(mpsc::TrySendError::Disconnected(_))
                ) {
                    break;
                }
            }
            if !sampler_store.preview {
                let _ = history.save(&sampler_store);
            }
        })?;

    if !store.preview {
        let renew_store = store.clone();
        let state = telemetry.clone();
        std::thread::Builder::new()
            .name("fan-lease".into())
            .spawn(move || {
                while !state.quit.load(Ordering::Acquire) {
                    super::hardware::renew(&renew_store);
                    std::thread::sleep(Duration::from_secs(3));
                }
            })?;
    }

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
        telemetry,
        mouse_retry: Cell::new(None),
        store,
        mouse: RefCell::new(None),
        next: RefCell::new(None),
        panel: RefCell::new(None),
        updates: RefCell::new(None),
        mouse_toggle: RefCell::new(None),
        sampler: RefCell::new(Some(sampler)),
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
    controller.flush_history();
    Ok(())
}

struct AgentState {
    item: Retained<NSStatusItem>,
    menu: Retained<NSMenu>,
    request: SyncSender<Preferences>,
    inbox: Receiver<StatusParts>,
    telemetry: Arc<super::monitor_link::Shared>,
    mouse_retry: Cell<Option<Instant>>,
    store: Store,
    next: RefCell<Option<Instant>>,
    panel: RefCell<Option<Child>>,
    updates: RefCell<Option<Retained<NSMenuItem>>>,
    mouse_toggle: RefCell<Option<Retained<NSMenuItem>>>,
    mouse: RefCell<Option<super::mouse::Driver>>,
    sampler: RefCell<Option<std::thread::JoinHandle<()>>>,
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
            if state.telemetry.quit.load(Ordering::Acquire) {
                // The panel may have initiated this request. Allow its reply to return first.
                self.stop_agent();
                return;
            }
            if let Ok(text) = state.inbox.try_recv()
                && let Some(button) = state.item.button(self.mtm()) {
                update_button(&state.item, &button, &text, self.mtm());
                if let Some(item) = state.updates.borrow().as_ref() {
                    let title = if text.updates == 0 { "开发环境与版本更新".into() } else {
                        format!("开发环境与版本更新（{}）", text.updates)
                    };
                    item.setTitle(&NSString::from_str(&title));
                }
            }
            let preferences = state.store.preferences();
            if !state.store.preview {
                for permission in state.telemetry.take_mouse_permissions() {
                    match permission {
                        super::monitor_link::MousePermission::Accessibility => {
                            super::mouse::prompt_accessibility();
                        }
                        super::monitor_link::MousePermission::InputMonitoring => {
                            super::mouse::prompt_hid();
                        }
                    }
                }
                self.refresh_mouse(&preferences);
            }
            if state.next.borrow().is_some_and(|next| next > Instant::now()) { return; }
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
            let bounds = window.convertRectToScreen(button.convertRect_toView(button.bounds(), None));
            let screen = window.screen().as_deref().and_then(super::system::screen_number);
            let params = [
                (bounds.origin.x + bounds.size.width / 2.).to_string(),
                bounds.origin.y.to_string(),
                screen.unwrap_or(0).to_string(),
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

        #[unsafe(method(showDevelopment:))]
        fn show_development(&self, _: &AnyObject) {
            let _ = launch_feature(&self.ivars().store, "--development", &[]);
        }

        #[unsafe(method(toggleSampling:))]
        fn toggle_sampling(&self, _: &AnyObject) {
            let state = self.ivars();
            let paused = super::monitor_link::paused(&state.store);
            let _ = super::monitor_link::set_paused(&state.store, !paused);
            state.next.replace(None);
        }

        #[unsafe(method(toggleMouseProcessing:))]
        fn toggle_mouse(&self, _: &AnyObject) {
            let state = self.ivars();
            if super::mouse::set_paused(&state.store, !super::mouse::paused(&state.store)).is_ok() {
                self.refresh_mouse(&state.store.preferences());
            }
        }

        #[unsafe(method(showMouseSettings:))]
        fn show_mouse_settings(&self, _: &AnyObject) {
            let _ = launch_feature(&self.ivars().store, "--mouse", &[]);
        }

        #[unsafe(method(stopCherry:))]
        fn stop(&self, _: &AnyObject) {
            self.stop_agent();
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
        button.setUsesSingleLineMode(true);
        button.setLineBreakMode(NSLineBreakMode::ByTruncatingTail);
        button.setTitle(&NSString::from_str("⋯"));
        self.add_menu("打开系统概览", sel!(showOverview:));
        self.add_menu("监控设置", sel!(showPreferences:));
        if !state.store.preview {
            state.mouse_toggle.replace(Some(
                self.add_menu("暂停鼠标处理", sel!(toggleMouseProcessing:)),
            ));
            self.add_menu("鼠标设置", sel!(showMouseSettings:));
        }
        self.add_menu("暂停 / 恢复指标采样", sel!(toggleSampling:));
        state.updates.replace(Some(
            self.add_menu("开发环境与版本更新", sel!(showDevelopment:)),
        ));
        state.menu.addItem(&NSMenuItem::separatorItem(marker));
        self.add_menu("退出菜单栏监控", sel!(stopCherry:));
        Ok(())
    }

    fn add_menu(&self, title: &str, action: Sel) -> Retained<NSMenuItem> {
        // Each registered selector takes exactly the NSMenuItem sender.
        unsafe {
            let item = self.ivars().menu.addItemWithTitle_action_keyEquivalent(
                &NSString::from_str(title),
                Some(action),
                &NSString::from_str(""),
            );
            item.setTarget(Some(self));
            item
        }
    }

    fn refresh_mouse(&self, preferences: &Preferences) {
        use super::mouse::{self, Runtime};
        let state = self.ivars();
        let mut driver = state.mouse.borrow_mut();
        let trusted = mouse::trusted();
        let hid_trusted = mouse::hid_trusted();
        let paused = mouse::paused(&state.store);
        if let Some(item) = state.mouse_toggle.borrow().as_deref() {
            let title = if paused {
                "恢复鼠标处理"
            } else {
                "暂停鼠标处理"
            };
            if item.title().to_string() != title {
                item.setTitle(&NSString::from_str(title));
            }
            item.setEnabled(preferences.mouse.has_active_rules() || paused);
        }
        if paused || !preferences.mouse.has_active_rules() || !trusted {
            driver.take();
            mouse::write_runtime(
                &state.store,
                Runtime {
                    trusted,
                    active: false,
                    hid_trusted,
                    paused,
                    error: None,
                },
            );
            return;
        }
        if let Some(driver) = driver.as_ref() {
            driver.update(preferences.mouse.clone(), hid_trusted);
            mouse::write_runtime(
                &state.store,
                Runtime {
                    trusted,
                    active: true,
                    hid_trusted,
                    paused,
                    error: None,
                },
            );
            return;
        }
        if state
            .mouse_retry
            .get()
            .is_some_and(|previous| previous.elapsed() < Duration::from_secs(3))
        {
            return;
        }
        state.mouse_retry.set(Some(Instant::now()));
        let result =
            mouse::Driver::start(preferences.mouse.clone(), state.store.clone(), self.mtm());
        let error = match result {
            Ok(started) => {
                *driver = Some(started);
                None
            }
            Err(error) => Some(error.to_string()),
        };
        mouse::write_runtime(
            &state.store,
            Runtime {
                trusted,
                active: driver.is_some(),
                hid_trusted,
                paused,
                error,
            },
        );
    }

    fn flush_history(&self) {
        self.ivars().telemetry.quit.store(true, Ordering::Release);
        if let Some(sampler) = self.ivars().sampler.take() {
            let _ = sampler.join();
        }
    }

    fn stop_agent(&self) {
        self.flush_history();
        self.close_panel();
        self.ivars().mouse.take();
        super::system::quit_main_windows();
        let app = NSApplication::sharedApplication(self.mtm());
        app.terminate(None);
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

pub fn launch_feature(store: &Store, feature: &str, arguments: &[String]) -> Result<Child> {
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

const FONT_SIZES: [f64; 5] = [12., 11.5, 11., 10.5, 10.];
const MIN_FONT: f64 = 10.;

struct StatusParts {
    metrics: Vec<String>,
    updates: usize,
    separator: &'static str,
    preferred_width: f64,
    paused: bool,
}

struct StatusLayout {
    title: String,
    width: f64,
    font: f64,
    hidden: usize,
}

fn choose_status(
    parts: &StatusParts,
    available: f64,
    mut measure: impl FnMut(&str, f64) -> f64,
) -> StatusLayout {
    let render = |title, width, font, hidden| StatusLayout {
        title,
        width,
        font,
        hidden,
    };
    let prefix = if parts.paused { "⏸ " } else { "" };
    let full = format!("{prefix}{}", parts.metrics.join(parts.separator));
    let preferred = parts.preferred_width.min(available);
    for font in FONT_SIZES {
        let width = measure(&full, font);
        if width <= preferred || (font == MIN_FONT && width <= available) {
            return render(full, width, font, 0);
        }
    }
    for shown in (1..parts.metrics.len()).rev() {
        let hidden = parts.metrics.len() - shown;
        let metrics = parts.metrics[..shown].join(parts.separator);
        for title in [
            format!("{prefix}{metrics}{}+{hidden}", parts.separator),
            format!("{prefix}{metrics}"),
        ] {
            let width = measure(&title, MIN_FONT);
            if width <= available {
                return render(title, width, MIN_FONT, hidden);
            }
        }
    }
    let title = format!("{prefix}⋯");
    let width = measure(&title, MIN_FONT);
    render(title, width, MIN_FONT, parts.metrics.len())
}

// Accessibility coordinates use the top edge of the primary display as the vertical origin.
fn status_space(button: &NSStatusBarButton, marker: MainThreadMarker) -> f64 {
    let window = button.window();
    let screen = window
        .as_ref()
        .and_then(|window| window.screen())
        .or_else(|| NSScreen::mainScreen(marker));
    let Some(screen) = screen else { return 320. };
    let frame = screen.frame();
    let notch = screen.auxiliaryTopRightArea();
    let right = window
        .as_ref()
        .map(|window| window.convertRectToScreen(button.convertRect_toView(button.bounds(), None)))
        .filter(|rect| {
            rect.size.width > 0.
                && rect.origin.x >= frame.origin.x
                && rect.origin.x + rect.size.width <= frame.origin.x + frame.size.width + 1.
        })
        .map(|rect| rect.origin.x + rect.size.width);
    let Some(right) = right else {
        return 36.;
    };
    let mut left = if notch.size.width > 0. {
        notch.origin.x
    } else {
        frame.origin.x + frame.size.width * 0.24
    };
    if let Some(primary) = NSScreen::screens(marker).firstObject() {
        let top = primary.frame().origin.y + primary.frame().size.height
            - frame.origin.y
            - frame.size.height;
        if let Some(menu_right) = foreground_menu_right(top) {
            left = left.max(menu_right);
        }
    }
    (right - left - 10.).max(36.)
}

fn foreground_menu_right(top: f64) -> Option<f64> {
    use objc2_foundation::{NSArray, NSPoint, NSSize, NSString};
    use std::ffi::c_void;
    type Ax = *const c_void;
    #[link(name = "ApplicationServices", kind = "framework")]
    unsafe extern "C" {
        fn AXUIElementCreateApplication(pid: i32) -> Ax;
        fn AXUIElementCopyAttributeValue(element: Ax, key: *const NSString, result: *mut Ax)
        -> i32;
        fn AXUIElementSetMessagingTimeout(element: Ax, timeout: f32) -> i32;
        fn CFRelease(object: *mut c_void);
        fn AXValueGetValue(value: Ax, kind: u32, result: *mut c_void) -> bool;
    }
    struct Owned(Ax);
    impl Drop for Owned {
        fn drop(&mut self) {
            unsafe { CFRelease(self.0.cast_mut()) };
        }
    }
    fn value(element: Ax, key: &str) -> Option<Owned> {
        let mut result = std::ptr::null();
        let key = NSString::from_str(key);
        let status = unsafe { AXUIElementCopyAttributeValue(element, &*key, &mut result) };
        (status == 0 && !result.is_null()).then(|| Owned(result))
    }
    let pid = NSWorkspace::sharedWorkspace()
        .frontmostApplication()?
        .processIdentifier();
    let app = unsafe { AXUIElementCreateApplication(pid) };
    if app.is_null() {
        return None;
    }
    let app = Owned(app);
    unsafe { AXUIElementSetMessagingTimeout(app.0, 0.08) };
    let menu = value(app.0, "AXMenuBar")?;
    let children = value(menu.0, "AXChildren")?;
    // A successful AXChildren reply is a retained CFArray of AXUIElements.
    // CFArray's Objective-C bridge keeps the children alive until this scope ends.
    let children_ref = unsafe { &*children.0.cast::<NSArray<AnyObject>>() };
    (0..children_ref.count()).rev().find_map(|index| {
        let item = children_ref.objectAtIndex(index);
        let item = std::ptr::from_ref(&*item).cast();
        let position = value(item, "AXPosition")?;
        let size = value(item, "AXSize")?;
        let (mut origin, mut extent) = (NSPoint::ZERO, NSSize::ZERO);
        let valid = unsafe {
            AXValueGetValue(position.0, 1, std::ptr::from_mut(&mut origin).cast())
                && AXValueGetValue(size.0, 2, std::ptr::from_mut(&mut extent).cast())
        };
        (valid && (origin.y - top).abs() < 4. && extent.width > 0.)
            .then_some(origin.x + extent.width)
    })
}

fn update_button(
    item: &NSStatusItem,
    button: &NSStatusBarButton,
    parts: &StatusParts,
    marker: MainThreadMarker,
) {
    let budget = status_space(button, marker);
    let layout = choose_status(parts, budget, |text, size| {
        let font = NSFont::monospacedDigitSystemFontOfSize_weight(size, 0.);
        button.setFont(Some(&font));
        button.setTitle(&NSString::from_str(text));
        (button.intrinsicContentSize().width + 4.).ceil()
    });
    let font = NSFont::monospacedDigitSystemFontOfSize_weight(layout.font, 0.);
    button.setFont(Some(&font));
    button.setTitle(&NSString::from_str(&layout.title));
    if (layout.width - item.length()).abs() > 0.5 {
        item.setLength(layout.width);
    }
    let full = parts.metrics.join(" · ");
    let paused = if parts.paused {
        "指标采样已暂停 · "
    } else {
        ""
    };
    let more = if layout.hidden > 0 {
        format!(" · 另有 {} 项，打开快速面板查看", layout.hidden)
    } else {
        String::new()
    };
    button.setToolTip(Some(&NSString::from_str(&format!("{paused}{full}{more}"))));
}

fn status_parts(
    preferences: &Preferences,
    snapshot: &Snapshot,
    updates: usize,
    paused: bool,
) -> StatusParts {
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
                Metric::Disk => metrics::percentage(
                    snapshot
                        .menu_disk(&preferences.disk_path)
                        .and_then(|disk| disk.used_ratio()),
                ),
                Metric::DiskIo => format!(
                    "读{} 写{}",
                    metrics::transfer(sample.disk_read),
                    metrics::transfer(sample.disk_write)
                ),
                Metric::Gpu => metrics::percentage(sample.gpu),
                Metric::Temperature => snapshot
                    .hardware
                    .temperature
                    .map_or_else(|| "—".into(), |value| format!("{value:.0}°C")),
                Metric::Fan => snapshot
                    .hardware
                    .fans
                    .first()
                    .map_or_else(|| "— RPM".into(), |value| format!("{value:.0} RPM")),
            };
            if preferences.show_labels && *metric != Metric::Fan {
                format!("{} {value}", metric.abbreviation())
            } else {
                value
            }
        })
        .collect();
    StatusParts {
        metrics: parts,
        updates,
        separator: if preferences.separators { " · " } else { "  " },
        preferred_width: preferences.maximum_width.clamp(120., 800.),
        paused,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parts() -> StatusParts {
        StatusParts {
            metrics: ["CPU 12%", "MEM 62%", "NET ↓11 KB/s ↑9 KB/s"]
                .map(str::to_owned)
                .into(),
            updates: 7,
            separator: " · ",
            preferred_width: 250.,
            paused: false,
        }
    }

    #[test]
    fn shrinks_to_the_minimum_then_grows_to_fit_all_metrics() {
        let measure = |text: &str, size| text.chars().count() as f64 * size;
        let layout = choose_status(&parts(), 600., measure);
        assert_eq!(layout.font, MIN_FONT);
        assert_eq!(layout.hidden, 0);
        assert!(layout.width > parts().preferred_width);
        let mut wide = parts();
        wide.preferred_width = 700.;
        assert_eq!(choose_status(&wide, 700., measure).font, 12.);
    }

    #[test]
    fn constrained_menu_keeps_complete_priority_metrics() {
        let measure = |text: &str, size| text.chars().count() as f64 * size;
        let layout = choose_status(&parts(), 205., measure);
        assert_eq!(layout.font, MIN_FONT);
        assert_eq!(layout.title, "CPU 12% · MEM 62%");
        assert_eq!(layout.hidden, 1);
        assert!(layout.width <= 205.);
        let layout = choose_status(&parts(), 36., measure);
        assert_eq!(layout.title, "⋯");
        assert_eq!(layout.hidden, 3);
    }
}
