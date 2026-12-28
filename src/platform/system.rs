use std::{path::Path, process::Command};

use anyhow::{Context, Result, ensure};
use objc2_foundation::{NSFileManager, NSString, NSURL};

pub fn reveal(path: &Path) -> Result<()> {
    run_open(&["-R", "--"], path)
}

fn run_open(options: &[&str], path: &Path) -> Result<()> {
    let status = Command::new("/usr/bin/open")
        .args(options)
        .arg(path)
        .status()?;
    ensure!(status.success(), "无法打开 {}", path.display());
    Ok(())
}

#[link(name = "System", kind = "dylib")]
unsafe extern "C" {
    pub(crate) fn mach_port_deallocate(
        task: libc::mach_port_t,
        name: libc::mach_port_t,
    ) -> libc::kern_return_t;
}

pub fn open_folder(path: &Path) -> Result<()> {
    ensure!(path.is_dir(), "文件夹不可用");
    run_open(&["--"], path)
}

pub fn can_quit_application(path: &Path) -> bool {
    !path.starts_with("/System")
        && !path
            .file_name()
            .is_some_and(|name| name == "Cherry blossom.app")
}

pub fn quit_application(path: &Path) -> Result<()> {
    ensure!(can_quit_application(path), "此应用受系统保护");
    let path = path.canonicalize()?;
    let workspace = objc2_app_kit::NSWorkspace::sharedWorkspace();
    for application in workspace.runningApplications().iter() {
        if application
            .bundleIdentifier()
            .is_some_and(|id| id.to_string().starts_with("local.sean.MiniCare"))
        {
            continue;
        }
        let location = application
            .bundleURL()
            .and_then(|url| url.path())
            .and_then(|value| {
                std::path::PathBuf::from(value.to_string())
                    .canonicalize()
                    .ok()
            });
        if location.as_deref() == Some(&path) {
            ensure!(application.terminate(), "应用暂时无法退出");
            return Ok(());
        }
    }
    anyhow::bail!("应用已退出或没有可退出的窗口");
}

pub fn quit_main_windows() {
    let own = std::env::current_exe().ok().and_then(|exe| {
        exe.ancestors()
            .filter(|path| path.extension().is_some_and(|ext| ext == "app"))
            .last()
            .map(std::path::PathBuf::from)
    });
    let Some(own) = own else { return };
    let key = NSString::from_str("local.sean.MiniCare");
    let apps = objc2_app_kit::NSRunningApplication::runningApplicationsWithBundleIdentifier(&key);
    for app in apps.iter() {
        if app
            .bundleURL()
            .and_then(|url| url.path())
            .is_some_and(|path| Path::new(&path.to_string()) == own)
        {
            app.terminate();
        }
    }
}

pub fn reclaim_memory() -> Result<String> {
    match crate::metrics::memory_pressure() {
        None => anyhow::bail!("内存压力不可用"),
        Some(level) if level < 2 => return Ok("内存压力正常，系统会自动管理缓存。".into()),
        Some(_) => {}
    }
    let script = r#"do shell script "/usr/sbin/purge" with prompt "Cherry blossom 请求整理系统可回收缓存。" with administrator privileges"#;
    let output = Command::new("/usr/bin/osascript")
        .args(["-e", script])
        .output()?;
    ensure!(output.status.success(), "内存整理已取消或未完成");
    Ok("已请求系统回收可清除缓存。".into())
}

pub fn recycle(path: &Path) -> Result<std::path::PathBuf> {
    let path = path.to_str().context("路径无法转换为 macOS 文件 URL")?;
    objc2::rc::autoreleasepool(|_| {
        let url = NSURL::fileURLWithPath(&NSString::from_str(path));
        let mut result = None;
        // NSFileManager returns the actual destination, including any renamed item.
        NSFileManager::defaultManager()
            .trashItemAtURL_resultingItemURL_error(&url, Some(&mut result))
            .map_err(|error| anyhow::anyhow!("{}", error.localizedDescription()))?;
        let location = result
            .and_then(|url| url.path())
            .context("废纸篓未返回目标路径")?;
        Ok(location.to_string().into())
    })
}

#[derive(Clone, Copy)]
pub struct PanelAnchor {
    x: f64,
    y: f64,
    screen: Option<u32>,
}

impl PanelAnchor {
    pub fn from_arguments(flags: &[String]) -> Option<Self> {
        let coordinate = |index| {
            flags
                .get(index)
                .and_then(|value: &String| value.parse::<f64>().ok())
                .filter(|value| value.is_finite())
        };
        Some(Self {
            x: coordinate(1)?,
            y: coordinate(2)?,
            screen: flags
                .get(3)
                .and_then(|value| value.parse().ok())
                .filter(|id| *id != 0),
        })
    }
}

pub fn screen_number(screen: &objc2_app_kit::NSScreen) -> Option<u32> {
    let descriptor = screen.deviceDescription();
    let value = descriptor.objectForKey(&NSString::from_str("NSScreenNumber"))?;
    // NSScreenNumber is an NSNumber holding the CGDirectDisplayID.
    Some(unsafe { objc2::msg_send![&*value, unsignedIntValue] })
}

fn fitted_panel(
    anchor: PanelAnchor,
    screen: objc2_foundation::NSRect,
    panel: objc2_foundation::NSSize,
) -> objc2_foundation::NSRect {
    use objc2_foundation::{NSPoint, NSRect, NSSize};
    let width = panel.width.min(screen.size.width);
    let top = (anchor.y - 5.).clamp(screen.origin.y, screen.origin.y + screen.size.height);
    let height = panel.height.min((top - screen.origin.y).max(1.));
    let left =
        (anchor.x - width / 2.).clamp(screen.origin.x, screen.origin.x + screen.size.width - width);
    NSRect::new(NSPoint::new(left, top - height), NSSize::new(width, height))
}

pub fn receive_urls(urls: Vec<String>, preview: bool) {
    for url in urls.into_iter().take(50) {
        let Ok(url) = url::Url::parse(&url) else {
            continue;
        };
        match url.scheme() {
            "file" => {
                if let Ok(path) = url.to_file_path()
                    && let Ok(executable) = std::env::current_exe()
                {
                    let mut command = Command::new(executable);
                    if preview {
                        command.arg("--preview");
                    }
                    let _ = command.arg("--archives").arg(path).spawn();
                }
            }
            "cherry-tools" | "cherry-blossom" => {
                let paths: Vec<_> = url
                    .query_pairs()
                    .filter(|(key, _)| key == "path")
                    .take(80)
                    .map(|(_, value)| std::path::PathBuf::from(value.into_owned()))
                    .filter(|path| path.is_absolute())
                    .collect();
                let Some(action) = url.host_str() else {
                    continue;
                };
                let Some(path) = paths.first() else { continue };
                if let Ok(executable) = std::env::current_exe() {
                    let mut command = Command::new(executable);
                    if preview {
                        command.arg("--preview");
                    }
                    match action {
                        "archive" => {
                            let _ = command.arg("--archives").arg(path).spawn();
                        }
                        "compress" => {
                            let _ = command.arg("--compress-finder").args(&paths).spawn();
                        }
                        "terminal" | "open-with" | "hide" | "unhide" | "delete-direct" => {
                            let _ = command
                                .arg("--finder-action")
                                .arg(action)
                                .args(&paths)
                                .spawn();
                        }
                        "custom-file" | "custom-app" | "custom-directory" => {
                            if let Some((_, id)) = url.query_pairs().find(|(key, _)| key == "id") {
                                let _ = command
                                    .arg("--finder-action")
                                    .arg(format!("{action}:{id}"))
                                    .args(&paths)
                                    .spawn();
                            }
                        }
                        "text" | "markdown" | "folder" | "docx" | "xlsx" | "pptx" => {
                            let _ = command.arg("--finder").arg(path).arg(action).spawn();
                        }
                        _ => (),
                    }
                }
            }
            _ => (),
        }
    }
}

pub fn new_finder_item(folder: &Path, kind: &str) -> Result<std::path::PathBuf> {
    let folder = folder.canonicalize()?;
    ensure!(folder.is_dir(), "请选择目录");
    let filename = match kind {
        "text" => "新建文本.txt",
        "markdown" => "新建文档.md",
        "folder" => "新建文件夹",
        "docx" => "新建文档.docx",
        "xlsx" => "新建工作簿.xlsx",
        "pptx" => "新建演示文稿.pptx",
        _ => anyhow::bail!("未知文档类型"),
    };
    let initial = Path::new(filename);
    for number in 1..1_000 {
        let renamed = if number == 1 {
            filename.to_owned()
        } else {
            let stem = initial
                .file_stem()
                .and_then(|name| name.to_str())
                .unwrap_or(filename);
            match initial.extension().and_then(|extension| extension.to_str()) {
                Some(extension) => format!("{stem} {number}.{extension}"),
                None => format!("{stem} {number}"),
            }
        };
        let destination = folder.join(renamed);
        let result =
            if kind == "folder" {
                std::fs::create_dir(&destination)
            } else {
                match crate::store::exclusive_file(&destination) {
                    Ok(mut output) => {
                        if matches!(kind, "docx" | "xlsx" | "pptx") {
                            let template =
                                match kind {
                                    "docx" => include_bytes!("../../Assets/Templates/Blank.docx")
                                        .as_slice(),
                                    "xlsx" => include_bytes!("../../Assets/Templates/Blank.xlsx")
                                        .as_slice(),
                                    "pptx" => include_bytes!("../../Assets/Templates/Blank.pptx")
                                        .as_slice(),
                                    _ => unreachable!(),
                                };
                            use std::io::Write;
                            output.write_all(template)?;
                        }
                        Ok(())
                    }
                    Err(error) => Err(error),
                }
            };
        match result {
            Ok(()) => {
                reveal(&destination)?;
                return Ok(destination);
            }
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error.into()),
        }
    }
    anyhow::bail!("目录中已有过多重名文件")
}

pub fn present_panel(window: &gpui_kit::Window, anchor: Option<PanelAnchor>) {
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};
    let Ok(handle) = HasWindowHandle::window_handle(window) else {
        return;
    };
    let RawWindowHandle::AppKit(handle) = handle.as_raw() else {
        return;
    };
    // GPUI owns this view. Access the NSWindow only while its window handle
    // is alive and on GPUI's foreground thread.
    let view = unsafe { handle.ns_view.cast::<objc2_app_kit::NSView>().as_ref() };
    if let Some(panel) = view.window() {
        panel.setHidesOnDeactivate(false);
        panel.setCollectionBehavior(
            objc2_app_kit::NSWindowCollectionBehavior::MoveToActiveSpace
                | objc2_app_kit::NSWindowCollectionBehavior::FullScreenAuxiliary,
        );
        if let (Some(anchor), Some(marker)) = (anchor, objc2::MainThreadMarker::new()) {
            let screens = objc2_app_kit::NSScreen::screens(marker);
            let display = screens
                .iter()
                .find(|screen| anchor.screen.is_some() && screen_number(screen) == anchor.screen)
                .or_else(|| {
                    screens.iter().find(|screen| {
                        let bounds = screen.frame();
                        anchor.x >= bounds.origin.x
                            && anchor.x <= bounds.origin.x + bounds.size.width
                            && anchor.y >= bounds.origin.y
                            && anchor.y <= bounds.origin.y + bounds.size.height
                    })
                });
            if let Some(screen) = display {
                panel.setFrame_display(
                    fitted_panel(anchor, screen.visibleFrame(), panel.frame().size),
                    false,
                );
            }
        }
        panel.orderFrontRegardless();
        panel.makeKeyAndOrderFront(None);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use objc2_foundation::{NSPoint, NSRect, NSSize};

    #[test]
    fn attaches_below_the_status_item_on_offset_displays() {
        let area = NSRect::new(NSPoint::new(-1700., 180.), NSSize::new(1500., 890.));
        let anchor = PanelAnchor {
            x: -260.,
            y: 1070.,
            screen: Some(5),
        };
        let panel = fitted_panel(anchor, area, NSSize::new(400., 540.));
        assert_eq!(panel.origin.x, -600.);
        assert_eq!(panel.origin.y + panel.size.height, anchor.y - 5.);
        assert!(panel.origin.x <= anchor.x && panel.origin.x + panel.size.width >= anchor.x);
    }
}
