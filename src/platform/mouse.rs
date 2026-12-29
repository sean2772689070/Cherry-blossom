mod actions;
pub mod config;
mod logitech;

use std::{
    cell::{Cell, RefCell},
    collections::{BTreeSet, HashSet},
    ffi::c_void,
    ptr::NonNull,
    time::{Duration, Instant},
};

use objc2::{MainThreadMarker, rc::Retained};
use objc2_app_kit::{NSEvent, NSRunningApplication, NSWorkspace};
use objc2_foundation::{NSDictionary, NSPoint, NSString, NSTimer};
use serde::{Deserialize, Serialize};

use crate::store::{self, Mouse, Store};
use config::{Effective, Trigger, modifier_for};

type Ref = *mut c_void;

const WHEEL: u32 = 22;
const KEY_DOWN: u32 = 10;
const KEY_UP: u32 = 11;
const FLAGS_CHANGED: u32 = 12;
const BUTTON_EVENTS: [u32; 6] = [1, 2, 3, 4, 25, 26];
const MOUSE_MOVED: u32 = 5;
const DRAG_EVENTS: [u32; 3] = [6, 7, 27];
const POINTER_EVENTS: [u32; 4] = [MOUSE_MOVED, 6, 7, 27];
const POINTER_TOLERANCE: f64 = 3.;
const SESSION_TAP: u32 = 1;
const PRIVATE_EVENT_STATE: i32 = -1;
const PERMIT_ALL_INPUT: u32 = 7;
const TAG: i64 = 0x0052_4348_5953;
const SOURCE_USER_DATA: u32 = 42;
const KEY_CODE: u32 = 9;
const BUTTON_NUMBER: u32 = 3;
const TARGET_PID: u32 = 40;
const CONTINUOUS: u32 = 88;
const PHASE: u32 = 99;
const MOMENTUM: u32 = 123;
const LINE: [u32; 2] = [12, 11];
const FIXED: [u32; 2] = [94, 93];
const POINTS: [u32; 2] = [97, 96];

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
    fn CGEventGetDoubleValueField(event: Ref, field: u32) -> f64;
    fn CGEventSetIntegerValueField(event: Ref, field: u32, value: i64);
    fn CGEventSetDoubleValueField(event: Ref, field: u32, value: f64);
    fn CGEventGetLocation(event: Ref) -> NSPoint;
    fn CGEventCreate(source: Ref) -> Ref;
    fn CGEventSourceCreate(state: i32) -> Ref;
    fn CGEventSourceSetLocalEventsSuppressionInterval(source: Ref, seconds: f64);
    fn CGEventSourceSetLocalEventsFilterDuringSuppressionState(
        source: Ref,
        filter: u32,
        state: u32,
    );
    fn CGEventSetSource(event: Ref, source: Ref);
    fn CGEventSourceKeyState(state: i32, key: u16) -> bool;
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
    fn AXIsProcessTrustedWithOptions(options: Ref) -> bool;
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

#[derive(Clone, Copy, Debug, PartialEq)]
struct Delta {
    lines: f64,
    points: f64,
}

#[derive(Clone, Copy)]
struct Scroll {
    deltas: [Delta; 2],
    continuous: bool,
    phase: i64,
    momentum: i64,
    inverted: bool,
}

#[derive(Clone, Copy)]
struct Transform {
    immediate: [Delta; 2],
    smooth: [f64; 2],
}

impl Scroll {
    fn translate(
        self,
        settings: Effective,
        horizontal: bool,
        boost: bool,
        bypass: bool,
    ) -> Option<Transform> {
        // Genuine trackpad gestures and their momentum retain the OS direction.
        if self.phase != 0 || self.momentum != 0 || (self.continuous && !settings.high_resolution) {
            return None;
        }
        let mut deltas = self.deltas;
        if horizontal && deltas[0].lines == 0. && deltas[0].points == 0. {
            deltas.swap(0, 1);
        }
        let (x, y) = settings.signs(self.inverted);
        let gain = settings.speed * if boost { 2. } else { 1. };
        let mut smooth = [0.; 2];
        let mut immediate = deltas;
        for (axis, sign) in [x, y].into_iter().enumerate() {
            let Delta { lines, points } = deltas[axis];
            if (lines == 0. && points == 0.)
                || (lines.abs() < 1. && points.abs() < settings.dead_zone)
            {
                immediate[axis] = Delta {
                    lines: 0.,
                    points: 0.,
                };
                continue;
            }
            let use_smoothing = if axis == 0 {
                settings.smooth.0
            } else {
                settings.smooth.1
            };
            if use_smoothing && !bypass {
                let points = if points == 0. {
                    lines * settings.step
                } else if lines != 0. {
                    points.signum() * points.abs().max(settings.step * lines.abs())
                } else {
                    points
                };
                smooth[axis] = (points * gain * sign).clamp(-1600., 1600.);
                immediate[axis] = Delta {
                    lines: 0.,
                    points: 0.,
                };
            } else {
                immediate[axis] = Delta {
                    lines: lines * sign,
                    points: points * sign,
                };
            }
        }
        Some(Transform { immediate, smooth })
    }
}

#[derive(Default)]
struct Motion {
    remaining: [f64; 2],
    duration: f64,
    anchor: NSPoint,
    last_wheel: Option<Instant>,
    phase: bool,
    sent: bool,
    pid: i32,
    focused_pid: Option<i32>,
    flags: u64,
}

impl Motion {
    fn interrupts(&self, pointer: NSPoint, now: Instant) -> bool {
        self.last_wheel.is_some_and(|last_wheel| {
            let distance = (pointer.x - self.anchor.x).hypot(pointer.y - self.anchor.y);
            let limit = Duration::from_secs_f64((self.duration * 0.11).clamp(0.25, 1.1));
            distance >= POINTER_TOLERANCE || now.saturating_duration_since(last_wheel) >= limit
        })
    }

    fn frame(&mut self) -> (i32, i32) {
        let portion = 1. - (-1. / (self.duration.max(0.5) * 2.4)).exp();
        let mut amounts = [0; 2];
        for (distance, emitted) in self.remaining.iter_mut().zip(&mut amounts) {
            if distance.abs() >= 0.5 {
                *emitted =
                    (distance.signum() * (distance.abs() * portion).round().max(1.)).round() as i32;
                *distance -= f64::from(*emitted);
            } else {
                *distance = 0.;
            }
        }
        (amounts[0], amounts[1])
    }
}

struct EventSource(NonNull<c_void>);

impl EventSource {
    fn new() -> Option<Self> {
        let source = NonNull::new(unsafe { CGEventSourceCreate(PRIVATE_EVENT_STATE) })?;
        unsafe {
            CGEventSourceSetLocalEventsSuppressionInterval(source.as_ptr(), 0.);
            for state in [0, 1] {
                CGEventSourceSetLocalEventsFilterDuringSuppressionState(
                    source.as_ptr(),
                    PERMIT_ALL_INPUT,
                    state,
                );
            }
        }
        Some(Self(source))
    }

    fn as_ptr(&self) -> Ref {
        self.0.as_ptr()
    }
}

impl Drop for EventSource {
    fn drop(&mut self) {
        unsafe { CFRelease(self.as_ptr()) };
    }
}

#[derive(Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct Runtime {
    pub trusted: bool,
    pub active: bool,
    pub hid_trusted: bool,
    pub paused: bool,
    pub error: Option<String>,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub enum RecordKind {
    Trigger,
    Shortcut,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct Recording {
    pub id: uuid::Uuid,
    pub kind: RecordKind,
    pub expires: u64,
    pub owner: i32,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Recorded {
    pub id: uuid::Uuid,
    pub trigger: Option<Trigger>,
    pub flags: u64,
}

pub fn read_runtime(store: &Store) -> Runtime {
    store::read_json(&store.data.join("mouse-runtime.json")).unwrap_or_default()
}

pub fn write_runtime(store: &Store, runtime: Runtime) {
    if read_runtime(store) != runtime {
        let _ = store::write_json(&store.data.join("mouse-runtime.json"), &runtime);
    }
}

pub fn paused(store: &Store) -> bool {
    store.data.join("mouse-paused").is_file()
}

pub fn set_paused(store: &Store, pause: bool) -> anyhow::Result<()> {
    let path = store.data.join("mouse-paused");
    if pause {
        store::write_json(&path, &true)
    } else {
        match std::fs::remove_file(path) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(error.into()),
        }
    }
}

pub fn cancel_recording(store: &Store, request: &Recording) -> anyhow::Result<()> {
    store::write_json(
        &store.data.join("mouse-recording-cancelled.json"),
        &request.id,
    )
}

pub fn trusted() -> bool {
    unsafe { AXIsProcessTrusted() }
}

pub fn hid_trusted() -> bool {
    logitech::trusted()
}

pub fn prompt_hid() -> bool {
    logitech::request_access()
}

pub fn prompt_accessibility() -> bool {
    let prompt = NSString::from_str("AXTrustedCheckOptionPrompt");
    let enabled = objc2_foundation::NSNumber::new_bool(true);
    let options = NSDictionary::from_slices(&[&*prompt], &[&*enabled]);
    unsafe { AXIsProcessTrustedWithOptions(std::ptr::from_ref(&*options).cast_mut().cast()) }
}

fn epoch() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

pub fn start_recording(store: &Store, kind: RecordKind) -> anyhow::Result<Recording> {
    let request = Recording {
        id: uuid::Uuid::new_v4(),
        kind,
        expires: epoch() + 15,
        owner: std::process::id() as i32,
    };
    store::write_json(&store.data.join("mouse-recording.json"), &request)?;
    Ok(request)
}

pub fn recorded(store: &Store, request: &Recording) -> Option<Recorded> {
    store::read_json::<Recorded>(&store.data.join("mouse-recorded.json"))
        .ok()
        .filter(|result| result.id == request.id)
}

struct State {
    store: Store,
    event_source: EventSource,
    settings: RefCell<Mouse>,
    motion: RefCell<Motion>,
    held: RefCell<HashSet<Trigger>>,
    suppressed: RefCell<HashSet<Trigger>>,
    recording: RefCell<Option<Recording>>,
    recording_result: RefCell<Option<Recorded>>,
    consumed_record: Cell<Option<uuid::Uuid>>,
    timer: RefCell<Option<Retained<NSTimer>>>,
    port: Cell<Option<NonNull<c_void>>>,
    logitech: RefCell<Option<logitech::Worker>>,
    logitech_pressed: RefCell<BTreeSet<u16>>,
    input_timer: RefCell<Option<Retained<NSTimer>>>,
}

pub struct Driver {
    state: Box<State>,
    source: NonNull<c_void>,
}

impl Driver {
    pub fn start(settings: Mouse, store: Store, _: MainThreadMarker) -> anyhow::Result<Self> {
        anyhow::ensure!(
            trusted(),
            "请在系统设置中允许 Cherry blossom 菜单栏访问辅助功能"
        );
        let mut state = Box::new(State {
            store,
            event_source: EventSource::new()
                .ok_or_else(|| anyhow::anyhow!("无法配置独立的输入事件源"))?,
            settings: RefCell::new(settings),
            motion: RefCell::new(Motion::default()),
            held: RefCell::new(HashSet::new()),
            suppressed: RefCell::new(HashSet::new()),
            recording: RefCell::new(None),
            recording_result: RefCell::new(None),
            consumed_record: Cell::new(None),
            timer: RefCell::new(None),
            port: Cell::new(None),
            logitech: RefCell::new(None),
            logitech_pressed: RefCell::new(BTreeSet::new()),
            input_timer: RefCell::new(None),
        });
        let event_mask = BUTTON_EVENTS
            .into_iter()
            .chain(POINTER_EVENTS)
            .chain([WHEEL, KEY_DOWN, KEY_UP, FLAGS_CHANGED])
            .fold(0_u64, |mask, event| mask | (1_u64 << event));
        // The source and timer run on the main thread and retain access to the boxed state.
        unsafe {
            let port = NonNull::new(CGEventTapCreate(
                SESSION_TAP,
                0,
                0,
                event_mask,
                receive,
                std::ptr::from_mut(&mut *state).cast(),
            ))
            .ok_or_else(|| anyhow::anyhow!("系统没有允许接管输入事件"))?;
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
            start_input_timer(&state);
            Ok(Self { state, source })
        }
    }

    pub fn update(&self, settings: Mouse, hid_allowed: bool) {
        let cancelled = store::read_json::<uuid::Uuid>(
            &self.state.store.data.join("mouse-recording-cancelled.json"),
        )
        .ok();
        let focused = frontmost_pid();
        let request =
            store::read_json::<Recording>(&self.state.store.data.join("mouse-recording.json"))
                .ok()
                .filter(|record| {
                    record.expires > epoch()
                        && Some(record.owner) == focused
                        && Some(record.id) != cancelled
                        && Some(record.id) != self.state.consumed_record.get()
                });
        let use_hid = hid_allowed
            && (settings.uses_logitech()
                || request
                    .as_ref()
                    .is_some_and(|request| request.kind == RecordKind::Trigger));
        if use_hid && self.state.logitech.borrow().is_none() {
            self.state.logitech.replace(Some(logitech::Worker::start()));
        } else if !use_hid {
            self.state.logitech.take();
            for code in std::mem::take(&mut *self.state.logitech_pressed.borrow_mut()) {
                self.state
                    .held
                    .borrow_mut()
                    .remove(&Trigger::Logitech(code));
            }
        }
        if *self.state.settings.borrow() != settings {
            self.state.settings.replace(settings);
            finish(&self.state);
        }
        self.state.recording.replace(request);
    }
}

impl Drop for Driver {
    fn drop(&mut self) {
        if let Some(timer) = self.state.input_timer.take() {
            timer.invalidate();
        }
        self.state.logitech.take();
        finish(&self.state);
        if let Some(port) = self.state.port.take() {
            // Remove the native callback before its user data is dropped.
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

fn frontmost_pid() -> Option<i32> {
    NSWorkspace::sharedWorkspace()
        .frontmostApplication()
        .map(|app| app.processIdentifier())
}

fn current_location() -> Option<NSPoint> {
    let event = NonNull::new(unsafe { CGEventCreate(std::ptr::null_mut()) })?;
    unsafe {
        let point = CGEventGetLocation(event.as_ptr());
        CFRelease(event.as_ptr());
        Some(point)
    }
}

fn active_app(event: Ref) -> (i32, String) {
    let target = (integer(event, TARGET_PID) as i32).max(0);
    let app = if target > 0 {
        NSRunningApplication::runningApplicationWithProcessIdentifier(target)
    } else {
        None
    }
    .or_else(|| NSWorkspace::sharedWorkspace().frontmostApplication());
    app.map_or((target, String::new()), |app| {
        (
            app.processIdentifier(),
            app.bundleIdentifier()
                .map(|id| id.to_string())
                .unwrap_or_default(),
        )
    })
}

fn integer(event: Ref, field: u32) -> i64 {
    // Only called synchronously with a live CGEvent.
    unsafe { CGEventGetIntegerValueField(event, field) }
}

fn direction_inverted(event: Ref, marker: MainThreadMarker) -> bool {
    // The borrowed event is retained for the duration of the AppKit wrapper.
    let _ = marker;
    let event = unsafe { &*event.cast::<objc2_core_graphics::CGEvent>() };
    NSEvent::eventWithCGEvent(event).is_some_and(|event| event.isDirectionInvertedFromDevice())
}

extern "C" fn receive(_: Ref, kind: u32, event: Ref, context: Ref) -> Ref {
    let state = unsafe { &*context.cast::<State>() };
    let Some(marker) = MainThreadMarker::new() else {
        return event;
    };
    if kind == u32::MAX || kind == u32::MAX - 1 {
        finish(state);
        state.held.borrow_mut().clear();
        state.suppressed.borrow_mut().clear();
        if let Some(port) = state.port.get() {
            unsafe { CGEventTapEnable(port.as_ptr(), true) };
        }
        return event;
    }
    if event.is_null() || integer(event, SOURCE_USER_DATA) == TAG {
        return event;
    }
    if POINTER_EVENTS.contains(&kind) {
        if state.timer.borrow().is_some()
            && (DRAG_EVENTS.contains(&kind)
                || state
                    .motion
                    .borrow()
                    .interrupts(unsafe { CGEventGetLocation(event) }, Instant::now()))
        {
            finish(state);
        }
        return event;
    }
    let flags = unsafe { CGEventGetFlags(event) };
    if kind != WHEEL {
        if BUTTON_EVENTS.contains(&kind) || kind == FLAGS_CHANGED {
            finish(state);
        }
        return receive_button(state, kind, event, flags);
    }
    let (pid, app) = active_app(event);
    let Some(settings) = state.settings.borrow().effective(&app) else {
        finish(state);
        return event;
    };
    let held = state.held.borrow();
    let active = |key: Option<Trigger>| {
        key.is_some_and(|trigger| match trigger {
            Trigger::Key(code) if modifier_for(code).is_some() => modifier_active(code, flags),
            _ => held.contains(&trigger),
        })
    };
    let packet = Scroll {
        deltas: std::array::from_fn(|axis| {
            let fixed = unsafe { CGEventGetDoubleValueField(event, FIXED[axis]) };
            Delta {
                lines: if fixed == 0. {
                    integer(event, LINE[axis]) as f64
                } else {
                    fixed
                },
                points: integer(event, POINTS[axis]) as f64,
            }
        }),
        continuous: integer(event, CONTINUOUS) != 0,
        phase: integer(event, PHASE),
        momentum: integer(event, MOMENTUM),
        inverted: direction_inverted(event, marker),
    };
    let horizontal = active(settings.keys.horizontal);
    let bypass = active(settings.keys.bypass);
    let boost = active(settings.keys.boost);
    drop(held);
    let Some(output) = packet.translate(settings, horizontal, boost, bypass) else {
        finish(state);
        return event;
    };
    if bypass {
        finish(state);
    }
    let changed = output.smooth != [0.; 2] || packet.deltas != output.immediate;
    if !changed {
        return event;
    }
    let mut wrote = false;
    for (axis, delta) in output.immediate.into_iter().enumerate() {
        wrote |= delta.points != 0. || delta.lines != 0.;
        unsafe {
            CGEventSetIntegerValueField(event, LINE[axis], delta.lines.round() as i64);
            CGEventSetDoubleValueField(event, FIXED[axis], delta.lines);
            CGEventSetIntegerValueField(event, POINTS[axis], delta.points.round() as i64);
        }
    }
    if output.smooth != [0.; 2] {
        let location = unsafe { CGEventGetLocation(event) };
        let rebased = {
            let motion = state.motion.borrow();
            motion.pid != pid
                || motion.phase != settings.trackpad
                || motion.interrupts(location, Instant::now())
        };
        if rebased {
            finish(state);
        }
        let mut motion = state.motion.borrow_mut();
        motion.anchor = location;
        motion.last_wheel = Some(Instant::now());
        motion.flags = flags;
        motion.duration = settings.duration;
        motion.phase = settings.trackpad;
        motion.pid = pid;
        motion.focused_pid = frontmost_pid();
        for (pending, delta) in motion.remaining.iter_mut().zip(output.smooth) {
            if delta != 0. && pending.signum() != delta.signum() {
                *pending = 0.;
            }
            *pending = (*pending + delta).clamp(-1600., 1600.);
        }
        drop(motion);
        start_timer(state);
    }
    if wrote { event } else { std::ptr::null_mut() }
}

fn modifier_active(code: u16, flags: u64) -> bool {
    let sided = match code {
        54 => (0x10, 0x18),
        55 => (0x08, 0x18),
        56 => (0x02, 0x06),
        60 => (0x04, 0x06),
        58 => (0x20, 0x60),
        61 => (0x40, 0x60),
        59 => (0x01, 0x2001),
        62 => (0x2000, 0x2001),
        _ => (0, 0),
    };
    modifier_for(code).is_some_and(|mask| {
        flags & mask != 0
            && if flags & sided.1 != 0 {
                flags & sided.0 != 0
            } else {
                unsafe { CGEventSourceKeyState(0, code) }
            }
    })
}

fn receive_button(state: &State, kind: u32, event: Ref, flags: u64) -> Ref {
    let key = matches!(kind, KEY_DOWN | KEY_UP | FLAGS_CHANGED);
    let code = if key {
        integer(event, KEY_CODE)
    } else {
        integer(event, BUTTON_NUMBER)
    };
    let Ok(code) = u16::try_from(code) else {
        return event;
    };
    let trigger = if key {
        Trigger::Key(code)
    } else {
        Trigger::Button(code)
    };
    let modifier = key && modifier_for(code).is_some();
    let down = match kind {
        KEY_DOWN | 1 | 3 | 25 => true,
        FLAGS_CHANGED => {
            modifier_for(code).is_some_and(|_| unsafe { CGEventSourceKeyState(0, code) })
        }
        _ => false,
    };
    if !down {
        state.held.borrow_mut().remove(&trigger);
        if state.suppressed.borrow_mut().remove(&trigger) {
            return std::ptr::null_mut();
        }
        return event;
    }
    if !state.held.borrow_mut().insert(trigger) {
        return if state.suppressed.borrow().contains(&trigger) {
            std::ptr::null_mut()
        } else {
            event
        };
    }
    if maybe_record(state, trigger, flags, modifier) {
        state.suppressed.borrow_mut().insert(trigger);
        return std::ptr::null_mut();
    }
    // Standalone modifier keys continue to reach the OS. Chords can still
    // use them as holds and individual non-modifier keys can be remapped.
    if modifier {
        return event;
    }
    let (_, app) = active_app(event);
    let action = state.settings.borrow().binding(&app, trigger).cloned();
    if let Some(action) = action {
        state.suppressed.borrow_mut().insert(trigger);
        actions::execute(action, &state.event_source);
        std::ptr::null_mut()
    } else {
        event
    }
}

fn maybe_record(state: &State, trigger: Trigger, flags: u64, modifier: bool) -> bool {
    let mut request = state.recording.borrow_mut();
    let Some(active) = request.as_ref() else {
        return false;
    };
    if active.expires <= epoch() || Some(active.owner) != frontmost_pid() {
        state.consumed_record.set(Some(active.id));
        request.take();
        return false;
    }
    if matches!(trigger, Trigger::Button(0 | 1)) {
        return false;
    }
    if active.kind == RecordKind::Shortcut && (!matches!(trigger, Trigger::Key(_)) || modifier) {
        return false;
    }
    if trigger == Trigger::Key(53) {
        state.recording_result.replace(Some(Recorded {
            id: active.id,
            trigger: None,
            flags: 0,
        }));
        state.consumed_record.set(Some(active.id));
        request.take();
        return true;
    }
    let result = Recorded {
        id: active.id,
        trigger: Some(trigger),
        flags,
    };
    state.consumed_record.set(Some(active.id));
    request.take();
    state.recording_result.replace(Some(result));
    !modifier
}

fn start_input_timer(state: &State) {
    let address = std::ptr::from_ref(state) as usize;
    let tick = block2::RcBlock::new(move |_: NonNull<NSTimer>| {
        // The driver invalidates this timer before releasing State.
        update_hid(unsafe { &*(address as *const State) });
    });
    let timer = unsafe { NSTimer::timerWithTimeInterval_repeats_block(0.032, true, &tick) };
    timer.setTolerance(0.008);
    unsafe {
        objc2_foundation::NSRunLoop::mainRunLoop()
            .addTimer_forMode(&timer, objc2_foundation::NSRunLoopCommonModes);
    }
    state.input_timer.replace(Some(timer));
}

fn update_hid(state: &State) {
    if let Some(result) = state.recording_result.take() {
        let _ = store::write_json(&state.store.data.join("mouse-recorded.json"), &result);
    }
    let mut worker = state.logitech.borrow_mut();
    let Some(worker) = worker.as_mut() else {
        return;
    };
    let app = NSWorkspace::sharedWorkspace().frontmostApplication();
    let pid = app.as_ref().map(|app| app.processIdentifier());
    let app = app
        .and_then(|app| app.bundleIdentifier())
        .map(|id| id.to_string())
        .unwrap_or_default();
    let settings = state.settings.borrow();
    let recording = state.recording.borrow().as_ref().is_some_and(|request| {
        request.expires > epoch()
            && Some(request.owner) == pid
            && request.kind == RecordKind::Trigger
    });
    let mut controls = BTreeSet::new();
    if let Some(effective) = settings.effective(&app) {
        let profile = settings.profiles.get(app.as_str());
        let holds = [
            effective.keys.horizontal,
            effective.keys.boost,
            effective.keys.bypass,
        ];
        for trigger in holds.into_iter().flatten().chain(
            settings
                .bindings
                .iter()
                .chain(profile.into_iter().flat_map(|item| &item.bindings))
                .map(|binding| binding.trigger)
                .filter(|trigger| settings.binding(&app, *trigger).is_some()),
        ) {
            if let Trigger::Logitech(code) = trigger {
                controls.insert(code);
            }
        }
    }
    drop(settings);
    worker.select(logitech::Selection {
        recording,
        controls,
    });
    for pressed in worker.pressed.try_iter() {
        let mut previous = state.logitech_pressed.borrow_mut();
        for &code in previous.difference(&pressed) {
            state.held.borrow_mut().remove(&Trigger::Logitech(code));
        }
        for &code in pressed.difference(&previous) {
            let trigger = Trigger::Logitech(code);
            state.held.borrow_mut().insert(trigger);
            if !maybe_record(state, trigger, 0, false) {
                let action = state.settings.borrow().binding(&app, trigger).cloned();
                if let Some(action) = action {
                    actions::execute(action, &state.event_source);
                }
            }
        }
        *previous = pressed;
    }
}

fn start_timer(state: &State) {
    if state.timer.borrow().is_some() {
        return;
    }
    let address = std::ptr::from_ref(state) as usize;
    let tick = block2::RcBlock::new(move |_: NonNull<NSTimer>| {
        // Driver invalidates this main-thread timer before releasing State.
        emit(unsafe { &*(address as *const State) });
    });
    let timer = unsafe { NSTimer::timerWithTimeInterval_repeats_block(1. / 120., true, &tick) };
    unsafe {
        objc2_foundation::NSRunLoop::mainRunLoop()
            .addTimer_forMode(&timer, objc2_foundation::NSRunLoopCommonModes);
    }
    state.timer.replace(Some(timer));
}

fn emit(state: &State) {
    let mut motion = state.motion.borrow_mut();
    if current_location().is_none_or(|pointer| motion.interrupts(pointer, Instant::now()))
        || (motion.focused_pid.is_some() && frontmost_pid() != motion.focused_pid)
    {
        drop(motion);
        finish(state);
        return;
    }
    let (x, y) = motion.frame();
    if x == 0 && y == 0 {
        drop(motion);
        finish(state);
        return;
    }
    let phase = if !motion.phase {
        0
    } else if motion.sent {
        2
    } else {
        1
    };
    post_scroll(&state.event_source, x, y, phase, motion.flags);
    motion.sent = true;
}

fn finish(state: &State) {
    if let Some(timer) = state.timer.take() {
        timer.invalidate();
    }
    let motion = state.motion.take();
    if motion.phase && motion.sent {
        post_scroll(&state.event_source, 0, 0, 4, motion.flags);
    }
}

fn post_scroll(source: &EventSource, x: i32, y: i32, phase: i64, flags: u64) {
    unsafe {
        let event = CGEventCreateScrollWheelEvent2(source.as_ptr(), 0, 2, y, x, 0);
        if event.is_null() {
            return;
        }
        CGEventSetIntegerValueField(event, SOURCE_USER_DATA, TAG);
        CGEventSetIntegerValueField(event, CONTINUOUS, 1);
        CGEventSetIntegerValueField(event, PHASE, phase);
        CGEventSetFlags(event, flags);
        CGEventPost(SESSION_TAP, event);
        CFRelease(event);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::platform::mouse::config::{AppProfile, Direction};

    fn wheel(is_inverted: bool) -> Scroll {
        let multiplier = if is_inverted { -1. } else { 1. };
        Scroll {
            deltas: [
                Delta {
                    lines: 0.,
                    points: 0.,
                },
                Delta {
                    lines: multiplier,
                    points: 10. * multiplier,
                },
            ],
            continuous: false,
            phase: 0,
            momentum: 0,
            inverted: is_inverted,
        }
    }

    #[test]
    fn scroll_tail_is_cancelled_by_pointer_motion_and_expiry() {
        let start = Instant::now();
        let motion = Motion {
            anchor: NSPoint::new(170., 820.),
            last_wheel: Some(start),
            duration: 3.5,
            ..Motion::default()
        };
        assert!(!motion.interrupts(NSPoint::new(171., 821.), start + Duration::from_millis(50)));
        assert!(motion.interrupts(NSPoint::new(173., 820.), start + Duration::from_millis(50)));
        assert!(motion.interrupts(motion.anchor, start + Duration::from_millis(400)));
        assert!(!Motion::default().interrupts(motion.anchor, start));
    }

    #[test]
    fn phased_events_and_direction_only_never_enqueue_scroll_frames() {
        let mut preferences = Mouse::default();
        preferences.windows_direction_only();
        let settings = preferences.effective("").unwrap();
        let output = wheel(true)
            .translate(settings, false, false, false)
            .unwrap();
        assert_eq!(output.smooth, [0.; 2]);
        assert_eq!(output.immediate[1].points, 10.);
        for (phase, momentum) in [(1, 0), (0, 2)] {
            let event = Scroll {
                phase,
                momentum,
                ..wheel(true)
            };
            assert!(event.translate(settings, false, false, false).is_none());
        }
    }

    #[test]
    fn windows_direction_is_independent_of_natural_scrolling() {
        let mut preferences = Mouse::default();
        preferences.windows_preset();
        let active = preferences.effective("").unwrap();
        for inverted in [false, true] {
            let output = wheel(inverted)
                .translate(active, false, false, false)
                .unwrap();
            assert_eq!(output.smooth, [0., active.step * active.speed]);
            let output = wheel(inverted)
                .translate(active, false, false, true)
                .unwrap();
            assert_eq!(output.immediate[1].points, 10.);
        }
    }

    #[test]
    fn trackpad_phases_pass_through_and_shift_redirects_a_wheel() {
        let mut preferences = Mouse::default();
        preferences.windows_preset();
        preferences.high_resolution = true;
        let active = preferences.effective("").unwrap();
        let output = wheel(false).translate(active, true, true, false).unwrap();
        assert_eq!(output.smooth, [2. * active.step * active.speed, 0.]);
        let trackpad = Scroll {
            continuous: true,
            phase: 2,
            ..wheel(true)
        };
        assert!(trackpad.translate(active, false, false, false).is_none());
    }

    #[test]
    fn app_profile_can_override_one_axis_or_disable_processing() {
        let mut preferences = Mouse::default();
        preferences.windows_preset();
        preferences.profiles.insert(
            "com.example.editor".into(),
            AppProfile {
                direction: Some(Direction::Natural),
                smooth_horizontal: Some(false),
                ..AppProfile::default()
            },
        );
        let profile = preferences.effective("com.example.editor").unwrap();
        let output = wheel(false).translate(profile, true, false, false).unwrap();
        assert_eq!(output.smooth, [0., 0.]);
        assert_eq!(output.immediate[0].points, -10.);
        preferences
            .profiles
            .get_mut("com.example.editor")
            .unwrap()
            .excluded = true;
        assert!(preferences.effective("com.example.editor").is_none());
    }
}
