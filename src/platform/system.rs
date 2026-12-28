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

pub fn panel_bounds(
    anchor: (f64, f64),
    size: gpui_kit::Size<gpui_kit::Pixels>,
    cx: &gpui_kit::App,
) -> (
    gpui_kit::Bounds<gpui_kit::Pixels>,
    Option<gpui_kit::DisplayId>,
) {
    use gpui_kit::{Bounds, point, px};
    let Some(marker) = objc2::MainThreadMarker::new() else {
        return (Bounds::centered(None, size, cx), None);
    };
    let Some(screen) = objc2_app_kit::NSScreen::screens(marker)
        .iter()
        .find(|screen| {
            let frame = screen.frame();
            anchor.0 >= frame.origin.x
                && anchor.0 <= frame.origin.x + frame.size.width
                && anchor.1 >= frame.origin.y
                && anchor.1 <= frame.origin.y + frame.size.height
        })
    else {
        return (Bounds::centered(None, size, cx), None);
    };
    let descriptor = screen.deviceDescription();
    let key = NSString::from_str("NSScreenNumber");
    let display = descriptor.objectForKey(&key).map(|number| {
        // NSScreenNumber is an NSNumber and supplies the CGDirectDisplayID.
        let id: u32 = unsafe { objc2::msg_send![&*number, unsignedIntValue] };
        gpui_kit::DisplayId::new(id.into())
    });
    let frame = screen.frame();
    let visible = screen.visibleFrame();
    let width = f64::from(size.width.as_f32());
    let height = f64::from(size.height.as_f32());
    let x = (anchor.0 - width / 2.)
        .max(visible.origin.x)
        .min((visible.origin.x + visible.size.width - width).max(visible.origin.x));
    let y = (anchor.1 - 5. - height).max(visible.origin.y);
    (
        Bounds {
            origin: point(
                px((x - frame.origin.x) as f32),
                px((frame.origin.y + frame.size.height - y) as f32),
            ),
            size,
        },
        display,
    )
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

pub fn present_panel(window: &gpui_kit::Window) {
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
        panel.orderFrontRegardless();
        panel.makeKeyAndOrderFront(None);
    }
}
