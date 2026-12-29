use std::{
    os::unix::fs::PermissionsExt,
    process::{Command, Stdio},
};

use objc2_app_kit::{NSEvent, NSEventModifierFlags, NSEventType};
use objc2_foundation::NSPoint;

use super::{
    EventSource, Ref, SESSION_TAP, SOURCE_USER_DATA, TAG,
    config::{Action, COMMAND, CONTROL, SHIFT, SystemAction},
};

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGEventCreateKeyboardEvent(source: Ref, key: u16, down: bool) -> Ref;
    fn CGEventCreateMouseEvent(source: Ref, kind: u32, location: NSPoint, button: u32) -> Ref;
}

pub(super) fn execute(action: Action, source: &EventSource) {
    match action {
        Action::Shortcut { key, modifiers } => shortcut(key, modifiers, source),
        Action::System { action } => system(action, source),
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
            super::post_scroll(source, i32::from(horizontal), i32::from(vertical), 0, 0);
        }
        Action::Button { button } if button < 32 => click(button, source),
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

fn system(action: SystemAction, source: &EventSource) {
    use SystemAction::*;
    match action {
        Back => shortcut(33, COMMAND, source),
        Forward => shortcut(30, COMMAND, source),
        MissionControl => launch("/usr/bin/open", ["-a", "Mission Control"]),
        AppWindows => shortcut(125, CONTROL, source),
        PreviousSpace => shortcut(123, CONTROL, source),
        NextSpace => shortcut(124, CONTROL, source),
        Desktop => shortcut(103, 0, source),
        AppSwitcher => shortcut(48, COMMAND, source),
        Screenshot => shortcut(20, COMMAND | SHIFT, source),
        SelectScreenshot => shortcut(21, COMMAND | SHIFT, source),
        Finder => launch("/usr/bin/open", ["-a", "Finder"]),
        NewFinderWindow => launch("/usr/bin/open", ["-a", "Finder", "--", "."]),
        Copy => shortcut(8, COMMAND, source),
        Paste => shortcut(9, COMMAND, source),
        Cut => shortcut(7, COMMAND, source),
        Undo => shortcut(6, COMMAND, source),
        Redo => shortcut(6, COMMAND | SHIFT, source),
        SelectAll => shortcut(0, COMMAND, source),
        VolumeUp => media(0, source),
        VolumeDown => media(1, source),
        Mute => media(7, source),
        PlayPause => media(16, source),
        NextTrack => media(17, source),
        PreviousTrack => media(18, source),
    }
}

fn shortcut(key: u16, flags: u64, source: &EventSource) {
    if key > 127 {
        return;
    }
    for down in [true, false] {
        let event = unsafe { CGEventCreateKeyboardEvent(source.as_ptr(), key, down) };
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
            super::CGEventPost(SESSION_TAP, event);
            super::CFRelease(event);
        }
    }
}

fn click(button: u16, source: &EventSource) {
    let Some(point) = super::current_location() else {
        return;
    };
    let events = match button {
        0 => [1, 2],
        1 => [3, 4],
        _ => [25, 26],
    };
    for kind in events {
        let event =
            unsafe { CGEventCreateMouseEvent(source.as_ptr(), kind, point, u32::from(button)) };
        if event.is_null() {
            continue;
        }
        unsafe {
            super::CGEventSetIntegerValueField(event, SOURCE_USER_DATA, TAG);
            super::CGEventPost(SESSION_TAP, event);
            super::CFRelease(event);
        }
    }
}

fn media(key: isize, source: &EventSource) {
    for data in [0xa00, 0xb00] {
        let event = NSEvent::otherEventWithType_location_modifierFlags_timestamp_windowNumber_context_subtype_data1_data2(
            NSEventType::SystemDefined, NSPoint::ZERO, NSEventModifierFlags::empty(), 0., 0, None, 8, key << 16 | data, -1,
        );
        if let Some(event) = event.and_then(|event| event.CGEvent()) {
            let event = std::ptr::from_ref(&*event).cast_mut().cast();
            unsafe {
                super::CGEventSetSource(event, source.as_ptr());
                super::CGEventSetIntegerValueField(event, SOURCE_USER_DATA, TAG);
                super::CGEventPost(SESSION_TAP, event);
            }
        }
    }
}
