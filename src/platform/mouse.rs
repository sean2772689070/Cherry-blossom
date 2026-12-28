use std::{
    cell::{Cell, RefCell},
    ffi::c_void,
    ptr::NonNull,
};

use objc2::MainThreadMarker;

use crate::store::Mouse;

type Ref = *mut c_void;

const WHEEL: u32 = 22;
const TAG: i64 = 0x0052_4348_5953;
const SOURCE_USER_DATA: u32 = 42;
const CONTINUOUS: u32 = 88;
const LINE: (u32, u32) = (11, 12);
const FIXED: (u32, u32) = (93, 94);
const PIXELS: (u32, u32) = (96, 97);

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGEventTapCreate(
        location: u32,
        placement: u32,
        options: u32,
        mask: u64,
        callback: extern "C" fn(Ref, u32, Ref, Ref) -> Ref,
        user: Ref,
    ) -> Ref;
    fn CGEventTapEnable(port: Ref, enabled: bool);
    fn CGEventGetIntegerValueField(event: Ref, field: u32) -> i64;
    fn CGEventSetIntegerValueField(event: Ref, field: u32, value: i64);
    fn CGEventSetDoubleValueField(event: Ref, field: u32, value: f64);
    fn CGEventGetFlags(event: Ref) -> u64;
    fn CGEventSetFlags(event: Ref, flags: u64);
    fn CGEventPost(location: u32, event: Ref);
    fn CGEventCreateScrollWheelEvent2(
        source: Ref,
        units: u32,
        count: u32,
        y: i32,
        x: i32,
        z: i32,
    ) -> Ref;
}

#[link(name = "ApplicationServices", kind = "framework")]
unsafe extern "C" {
    fn AXIsProcessTrusted() -> bool;
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    static kCFRunLoopCommonModes: Ref;
    fn CFRunLoopGetMain() -> Ref;
    fn CFRunLoopAddSource(loop_ref: Ref, source: Ref, mode: Ref);
    fn CFRunLoopRemoveSource(loop_ref: Ref, source: Ref, mode: Ref);
    fn CFMachPortCreateRunLoopSource(allocator: Ref, port: Ref, order: isize) -> Ref;
    fn CFMachPortInvalidate(port: Ref);
    fn CFRelease(object: Ref);
}

#[derive(Default)]
struct Motion {
    x: f64,
    y: f64,
    flags: u64,
}

struct State {
    settings: RefCell<Mouse>,
    motion: RefCell<Motion>,
    timer: RefCell<Option<objc2::rc::Retained<objc2_foundation::NSTimer>>>,
    port: Cell<Option<NonNull<c_void>>>,
}

pub struct Driver {
    state: Box<State>,
    source: NonNull<c_void>,
}

impl Driver {
    pub fn start(settings: Mouse, _: MainThreadMarker) -> anyhow::Result<Self> {
        anyhow::ensure!(
            unsafe { AXIsProcessTrusted() },
            "请在系统设置中允许 Cherry blossom 菜单栏访问辅助功能"
        );
        let mut state = Box::new(State {
            settings: RefCell::new(settings),
            motion: RefCell::new(Motion::default()),
            timer: RefCell::new(None),
            port: Cell::new(None),
        });
        // Both the CF run loop source and the input timer run on this thread.
        // The boxed state remains alive until the run loop source is removed.
        unsafe {
            let port = NonNull::new(CGEventTapCreate(
                1,
                0,
                0,
                1 << WHEEL,
                receive,
                std::ptr::from_mut(&mut *state).cast(),
            ))
            .ok_or_else(|| anyhow::anyhow!("无法注册鼠标事件"))?;
            let Some(source) = NonNull::new(CFMachPortCreateRunLoopSource(
                std::ptr::null_mut(),
                port.as_ptr(),
                0,
            )) else {
                CFRelease(port.as_ptr());
                anyhow::bail!("无法启动鼠标事件循环");
            };
            state.port.set(Some(port));
            CFRunLoopAddSource(CFRunLoopGetMain(), source.as_ptr(), kCFRunLoopCommonModes);
            CGEventTapEnable(port.as_ptr(), true);
            Ok(Self { state, source })
        }
    }

    pub fn update(&self, settings: Mouse) {
        self.state.settings.replace(settings);
    }
}

impl Drop for Driver {
    fn drop(&mut self) {
        if let Some(timer) = self.state.timer.take() {
            timer.invalidate();
        }
        if let Some(port) = self.state.port.take() {
            // Stop callbacks before dropping the memory they reference.
            unsafe {
                CGEventTapEnable(port.as_ptr(), false);
                CFRunLoopRemoveSource(
                    CFRunLoopGetMain(),
                    self.source.as_ptr(),
                    kCFRunLoopCommonModes,
                );
                CFMachPortInvalidate(port.as_ptr());
                CFRelease(self.source.as_ptr());
                CFRelease(port.as_ptr());
            }
        }
    }
}

extern "C" fn receive(_: Ref, kind: u32, event: Ref, context: Ref) -> Ref {
    // Core Graphics delivers these callbacks only from the attached main run loop.
    let state = unsafe { &*context.cast::<State>() };
    if kind != WHEEL {
        if let Some(port) = state.port.get() {
            unsafe { CGEventTapEnable(port.as_ptr(), true) };
        }
        return event;
    }
    let flags = unsafe { CGEventGetFlags(event) };
    let preferences = state.settings.borrow();
    let front_app = objc2_app_kit::NSWorkspace::sharedWorkspace()
        .frontmostApplication()
        .and_then(|app| app.bundleIdentifier())
        .map(|identifier| identifier.to_string());
    if flags & (1 << 20) != 0
        || front_app.is_some_and(|app| preferences.excluded_bundle_ids.contains(&app))
        || unsafe {
            CGEventGetIntegerValueField(event, SOURCE_USER_DATA) == TAG
                || CGEventGetIntegerValueField(event, CONTINUOUS) != 0
        }
    {
        return event;
    }
    let reverse = flags & (1 << 17) == 0;
    let scale = preferences.speed * if flags & (1 << 19) != 0 { 2. } else { 1. };
    let direction = |configured| if configured && reverse { -scale } else { scale };
    let mut motion = state.motion.borrow_mut();
    motion.flags = flags;
    // Transform the packet's integer, fixed-point and pixel scroll representations together.
    unsafe {
        adjust(
            event,
            LINE.0,
            FIXED.0,
            PIXELS.0,
            direction(preferences.reverse_vertical),
            preferences.smooth_vertical,
            &mut motion.y,
        );
        adjust(
            event,
            LINE.1,
            FIXED.1,
            PIXELS.1,
            direction(preferences.reverse_horizontal),
            preferences.smooth_horizontal,
            &mut motion.x,
        );
    }
    let active = motion.x.abs() >= 1. || motion.y.abs() >= 1.;
    drop(motion);
    if active && state.timer.borrow().is_none() {
        let address = context as usize;
        let tick = block2::RcBlock::new(move |_: std::ptr::NonNull<objc2_foundation::NSTimer>| {
            // The timer is invalidated before the main-thread Driver releases State.
            let state = unsafe { &*(address as *const State) };
            emit(state);
        });
        // The copied block refers to State for the timer's main-thread lifetime.
        let timer = unsafe {
            objc2_foundation::NSTimer::scheduledTimerWithTimeInterval_repeats_block(
                1. / 60.,
                true,
                &tick,
            )
        };
        state.timer.replace(Some(timer));
    }
    event
}

unsafe fn adjust(
    event: Ref,
    line: u32,
    fixed: u32,
    pixel: u32,
    gain: f64,
    smooth: bool,
    accumulator: &mut f64,
) {
    unsafe {
        let lines = CGEventGetIntegerValueField(event, line) as f64;
        let points = CGEventGetIntegerValueField(event, pixel) as f64;
        if smooth {
            *accumulator = (*accumulator + if points == 0. { lines * 12. } else { points } * gain)
                .clamp(-1600., 1600.);
            CGEventSetIntegerValueField(event, line, 0);
            CGEventSetDoubleValueField(event, fixed, 0.);
            CGEventSetIntegerValueField(event, pixel, 0);
        } else {
            CGEventSetIntegerValueField(event, line, (lines * gain).round() as i64);
            CGEventSetDoubleValueField(event, fixed, lines * gain);
            CGEventSetIntegerValueField(event, pixel, (points * gain).round() as i64);
        }
    }
}

fn emit(state: &State) {
    let mut motion = state.motion.borrow_mut();
    let step = |value: f64| {
        if value.abs() < 1. {
            0
        } else {
            (value * 0.22).round().abs().max(1.) as i32 * value.signum() as i32
        }
    };
    let (x, y) = (step(motion.x), step(motion.y));
    if x == 0 && y == 0 {
        *motion = Motion::default();
        if let Some(timer) = state.timer.take() {
            timer.invalidate();
        }
        return;
    }
    motion.x -= f64::from(x);
    motion.y -= f64::from(y);
    let flags = motion.flags;
    drop(motion);
    // Publish a tagged continuous scroll event so the input callback excludes it.
    unsafe {
        let event = CGEventCreateScrollWheelEvent2(std::ptr::null_mut(), 0, 2, y, x, 0);
        if !event.is_null() {
            CGEventSetIntegerValueField(event, SOURCE_USER_DATA, TAG);
            CGEventSetFlags(event, flags);
            CGEventPost(1, event);
            CFRelease(event);
        }
    }
}
