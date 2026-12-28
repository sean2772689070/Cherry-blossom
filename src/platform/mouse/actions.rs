use std::{
    os::unix::fs::PermissionsExt,
    process::{Command, Stdio},
};

use objc2_app_kit::{NSEvent, NSEventModifierFlags, NSEventType};
use objc2_foundation::NSPoint;

use super::{
    Ref, SOURCE_USER_DATA, TAG,
    config::{Action, COMMAND, CONTROL, SHIFT, SystemAction},
};

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGEventCreate(source: Ref) -> Ref;
    fn CGEventCreateKeyboardEvent(source: Ref, key: u16, down: bool) -> Ref;
    fn CGEventCreateMouseEvent(source: Ref, kind: u32, location: NSPoint, button: u32) -> Ref;
}

pub fn execute(action: Action) {
    match action {
        Action::Shortcut { key, modifiers } => shortcut(key, modifiers),
        Action::System { action } => system(action),
        Action::Open { path, arguments } if path.is_absolute() && path.exists() => {
            if arguments.is_empty() {
                launch("/usr/bin/open", ["--".as_ref(), path.as_os_str()]);
            } else if path.extension().is_some_and(|ext| ext == "app") {
                launch(
                    "/usr/bin/open",
                    ["-a".as_ref(), path.as_os_str(), "--args".as_ref()]
                        .into_iter()
                        .chain(arguments.iter().map(|arg| arg.as_ref())),
                );
            }
        }
        Action::Script { path, arguments } if path.is_absolute() => {
            if let Ok(path) = path.canonicalize()
                && path.is_file()
            {
                if path
                    .metadata()
                    .is_ok_and(|info| info.permissions().mode() & 0o111 != 0)
                {
                    launch(&path, &arguments);
                } else if path
                    .extension()
                    .is_some_and(|ext| matches!(ext.to_str(), Some("sh" | "zsh" | "bash")))
                {
                    launch(
                        "/bin/zsh",
                        ["--".as_ref(), path.as_os_str()]
                            .into_iter()
                            .chain(arguments.iter().map(|arg| arg.as_ref())),
                    );
                }
            }
        }
        Action::Scroll {
            horizontal,
            vertical,
        } => {
            let location = NSEvent::mouseLocation();
            super::post_scroll(
                i32::from(horizontal),
                i32::from(vertical),
                0,
                current_location().unwrap_or(location),
                0,
            );
        }
        Action::Button { button } if button < 32 => click(button),
        _ => {}
    }
}

fn launch(
    program: impl AsRef<std::ffi::OsStr>,
    args: impl IntoIterator<Item = impl AsRef<std::ffi::OsStr>>,
) {
    if let Ok(mut child) = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    {
        let _ = std::thread::Builder::new()
            .name("mouse-action".into())
            .spawn(move || child.wait());
    }
}

fn system(action: SystemAction) {
    use SystemAction::*;
    match action {
        Back => shortcut(33, COMMAND),
        Forward => shortcut(30, COMMAND),
        MissionControl => launch("/usr/bin/open", ["-a", "Mission Control"]),
        AppWindows => shortcut(125, CONTROL),
        PreviousSpace => shortcut(123, CONTROL),
        NextSpace => shortcut(124, CONTROL),
        Desktop => shortcut(103, 0),
        AppSwitcher => shortcut(48, COMMAND),
        Screenshot => shortcut(20, COMMAND | SHIFT),
        SelectScreenshot => shortcut(21, COMMAND | SHIFT),
        Finder => launch("/usr/bin/open", ["-a", "Finder"]),
        NewFinderWindow => launch("/usr/bin/open", ["-a", "Finder", "--", "."]),
        Copy => shortcut(8, COMMAND),
        Paste => shortcut(9, COMMAND),
        Cut => shortcut(7, COMMAND),
        Undo => shortcut(6, COMMAND),
        Redo => shortcut(6, COMMAND | SHIFT),
        SelectAll => shortcut(0, COMMAND),
        VolumeUp => media(0),
        VolumeDown => media(1),
        Mute => media(7),
        PlayPause => media(16),
        NextTrack => media(17),
        PreviousTrack => media(18),
    }
}

fn shortcut(key: u16, flags: u64) {
    if key > 127 {
        return;
    }
    for down in [true, false] {
        let event = unsafe { CGEventCreateKeyboardEvent(std::ptr::null_mut(), key, down) };
        if event.is_null() {
            continue;
        }
        unsafe {
            super::CGEventSetIntegerValueField(event, SOURCE_USER_DATA, TAG);
            super::CGEventSetFlags(
                event,
                flags
                    & (SHIFT | CONTROL | super::config::OPTION | COMMAND | super::config::FUNCTION),
            );
            super::CGEventPost(1, event);
            super::CFRelease(event);
        }
    }
}

fn current_location() -> Option<NSPoint> {
    let event = unsafe { CGEventCreate(std::ptr::null_mut()) };
    if event.is_null() {
        return None;
    }
    unsafe {
        let point = super::CGEventGetLocation(event);
        super::CFRelease(event);
        Some(point)
    }
}

fn click(button: u16) {
    let Some(point) = current_location() else {
        return;
    };
    let events = match button {
        0 => [1, 2],
        1 => [3, 4],
        _ => [25, 26],
    };
    for kind in events {
        let event = unsafe {
            CGEventCreateMouseEvent(std::ptr::null_mut(), kind, point, u32::from(button))
        };
        if event.is_null() {
            continue;
        }
        unsafe {
            super::CGEventSetIntegerValueField(event, SOURCE_USER_DATA, TAG);
            super::CGEventPost(1, event);
            super::CFRelease(event);
        }
    }
}

fn media(key: isize) {
    for data in [0xa00, 0xb00] {
        let event = NSEvent::otherEventWithType_location_modifierFlags_timestamp_windowNumber_context_subtype_data1_data2(
            NSEventType::SystemDefined, NSPoint::ZERO, NSEventModifierFlags::empty(), 0., 0, None, 8, key << 16 | data, -1,
        );
        if let Some(event) = event.and_then(|event| event.CGEvent()) {
            let event = std::ptr::from_ref(&*event).cast_mut().cast();
            unsafe { super::CGEventPost(1, event) };
        }
    }
}
