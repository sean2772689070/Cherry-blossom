use std::{
    path::PathBuf,
    time::{Duration, Instant},
};

use gpui_kit::{
    base::Disableable as _,
    component::{
        ActiveTheme, Sizable as _, Theme,
        button::{Button, ButtonVariants},
        checkbox::Checkbox,
        input::{Input, InputState},
        label::Label,
    },
    prelude::FluentBuilder as _,
    *,
};

use crate::{
    platform::{
        monitor_link::{self, MousePermission},
        mouse::{
            self, RecordKind, Recording, Runtime,
            config::{Action, AppProfile, Binding, Direction, SystemAction, Trigger},
        },
    },
    store::{Mouse, Store},
};

use super::{note, section_title};

#[derive(Clone, Copy, Eq, PartialEq)]
enum Section {
    Wheel,
    Actions,
}

#[derive(Clone, Copy)]
enum Parameter {
    Step,
    Speed,
    Duration,
    DeadZone,
}

impl Parameter {
    const ALL: [(Self, &'static str, &'static str); 4] = [
        (Self::Step, "步长", "滚轮每格的最小距离"),
        (Self::Speed, "速度", "平滑滚动时的移动倍率"),
        (Self::Duration, "惯性", "松开滚轮后的衰减时间"),
        (Self::DeadZone, "死区", "过滤极小的高精度滚轮输入"),
    ];

    fn value(self, config: mouse::config::Effective) -> f64 {
        match self {
            Self::Step => config.step,
            Self::Speed => config.speed,
            Self::Duration => config.duration,
            Self::DeadZone => config.dead_zone,
        }
    }

    fn bounds(self) -> (f64, f64, f64) {
        match self {
            Self::Step => (1., 100., 1.),
            Self::Speed => (0.1, 5., 0.1),
            Self::Duration => (0.5, 10., 0.25),
            Self::DeadZone => (0., 100., 1.),
        }
    }
}

#[derive(Clone, Copy, Eq, PartialEq)]
enum Capture {
    Hold(usize),
    Trigger,
    Shortcut,
}

pub struct MousePage {
    store: Store,
    mouse: Mouse,
    runtime: Runtime,
    section: Section,
    current_app: Option<String>,
    target: Option<Trigger>,
    arguments: Entity<InputState>,
    capture: Option<(Recording, Capture, Instant)>,
    testing: Point<Pixels>,
    test_offset: f32,
    message: Option<String>,
    _status: Task<()>,
}

impl MousePage {
    pub fn new(store: Store, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let runtime = mouse::read_runtime(&store);
        let settings = store.preferences().mouse;
        let executor = cx.background_executor().clone();
        let state = store.clone();
        let status = cx.spawn_in(window, async move |view, cx| {
            loop {
                let incoming = mouse::read_runtime(&state);
                if !matches!(
                    cx.update(|_, cx| view.update(cx, |this, cx| {
                        if this.runtime != incoming {
                            this.runtime = incoming;
                            cx.notify();
                        }
                        this.check_recording(cx);
                    })),
                    Ok(Ok(()))
                ) {
                    break;
                }
                executor.timer(Duration::from_millis(300)).await;
            }
        });
        Self {
            store,
            mouse: settings,
            runtime,
            section: Section::Wheel,
            current_app: None,
            target: None,
            arguments: cx.new(|cx| InputState::new(window, cx).placeholder("启动参数，每行一个")),
            capture: None,
            testing: Point::default(),
            test_offset: 0.,
            message: None,
            _status: status,
        }
    }

    fn change(&mut self, change: impl FnOnce(&mut Mouse, Option<&str>), cx: &mut Context<Self>) {
        let mut settings = self.store.preferences();
        change(&mut settings.mouse, self.current_app.as_deref());
        match self.store.save_preferences(&settings) {
            Ok(()) => {
                self.mouse = settings.mouse;
                self.message = None;
            }
            Err(error) => self.message = Some(format!("{error:#}")),
        }
        cx.notify();
    }

    fn effective(&self) -> mouse::config::Effective {
        let mut settings = self.mouse.clone();
        settings.enabled = true;
        settings.excluded_bundle_ids.clear();
        if let Some(profile) = self
            .current_app
            .as_ref()
            .and_then(|id| settings.profiles.get_mut(id))
        {
            profile.excluded = false;
            profile.enabled = Some(true);
        }
        settings
            .effective(self.current_app.as_deref().unwrap_or(""))
            .expect("active configuration")
    }

    fn choose_profile(&mut self, window: &Window, cx: &mut Context<Self>) {
        let choices = cx.prompt_for_paths(PathPromptOptions {
            files: true,
            directories: false,
            multiple: false,
            prompt: Some("选择要单独设置的应用".into()),
        });
        cx.spawn_in(window, async move |view, cx| {
            let Ok(Ok(Some(paths))) = choices.await else {
                return;
            };
            let Some(path) = paths.first() else { return };
            let key = plist::Value::from_file(path.join("Contents/Info.plist"))
                .ok()
                .and_then(|info| {
                    info.as_dictionary()?
                        .get("CFBundleIdentifier")?
                        .as_string()
                        .map(str::to_owned)
                });
            let _ = cx.update(|_, cx| {
                view.update(cx, |this, cx| {
                    if let Some(key) = key {
                        this.current_app = Some(key.clone());
                        this.change(
                            |settings, _| {
                                settings.profiles.entry(key).or_insert(AppProfile {
                                    inherit_bindings: true,
                                    ..Default::default()
                                });
                            },
                            cx,
                        );
                    } else {
                        this.message = Some("请选择带有应用标识的 macOS 应用。".into());
                        cx.notify();
                    }
                })
            });
        })
        .detach();
    }

    fn choose_action_path(&mut self, script: bool, window: &Window, cx: &mut Context<Self>) {
        let choices = cx.prompt_for_paths(PathPromptOptions {
            files: true,
            directories: !script,
            multiple: false,
            prompt: Some(
                if script {
                    "选择脚本"
                } else {
                    "选择应用或文件"
                }
                .into(),
            ),
        });
        cx.spawn_in(window, async move |view, cx| {
            let Ok(Ok(Some(paths))) = choices.await else {
                return;
            };
            let Some(path) = paths.into_iter().next() else {
                return;
            };
            let _ = cx.update(|_, cx| view.update(cx, |this, cx| this.bind_path(path, script, cx)));
        })
        .detach();
    }

    fn bind_path(&mut self, path: PathBuf, script: bool, cx: &mut Context<Self>) {
        let mut arguments: Vec<String> = self
            .arguments
            .read(cx)
            .value()
            .lines()
            .map(str::trim)
            .filter(|arg| !arg.is_empty())
            .map(str::to_owned)
            .collect();
        if !script && !path.extension().is_some_and(|ext| ext == "app") {
            arguments.clear();
        }
        self.bind(
            if script {
                Action::Script { path, arguments }
            } else {
                Action::Open { path, arguments }
            },
            cx,
        );
    }

    fn start_capture(&mut self, kind: Capture, cx: &mut Context<Self>) {
        let record = if kind == Capture::Shortcut {
            RecordKind::Shortcut
        } else {
            RecordKind::Trigger
        };
        match mouse::start_recording(&self.store, record) {
            Ok(request) => {
                self.message = Some("等待输入，按 Esc 取消。".into());
                self.capture = Some((request, kind, Instant::now()));
            }
            Err(error) => self.message = Some(format!("{error:#}")),
        }
        cx.notify();
    }

    fn cancel_capture(&mut self, cx: &mut Context<Self>) {
        if let Some((request, _, _)) = self.capture.take() {
            self.message = Some(match mouse::cancel_recording(&self.store, &request) {
                Ok(()) => "已取消录制。".into(),
                Err(error) => format!("{error:#}"),
            });
            cx.notify();
        }
    }

    fn toggle_pause(&mut self, cx: &mut Context<Self>) {
        match mouse::set_paused(&self.store, !mouse::paused(&self.store)) {
            Ok(()) => self.message = None,
            Err(error) => self.message = Some(format!("{error:#}")),
        }
        cx.notify();
    }

    fn check_recording(&mut self, cx: &mut Context<Self>) {
        let Some((request, kind, started)) = self.capture.as_ref() else {
            return;
        };
        if let Some(recorded) = mouse::recorded(&self.store, request) {
            let kind = *kind;
            self.capture = None;
            let Some(trigger) = recorded.trigger else {
                self.message = Some("已取消录制。".into());
                cx.notify();
                return;
            };
            self.message = None;
            match kind {
                Capture::Trigger => self.target = Some(trigger),
                Capture::Shortcut => {
                    if let Trigger::Key(key) = trigger {
                        self.bind(
                            Action::Shortcut {
                                key,
                                modifiers: recorded.flags,
                            },
                            cx,
                        );
                    }
                }
                Capture::Hold(index) => self.store_hold(index, Some(trigger), cx),
            }
            cx.notify();
        } else if started.elapsed() > Duration::from_secs(15) {
            self.capture = None;
            self.message = Some("录制已结束。".into());
            cx.notify();
        }
    }

    fn store_hold(&mut self, index: usize, trigger: Option<Trigger>, cx: &mut Context<Self>) {
        let mut configuration = self.effective().keys;
        match index {
            0 => configuration.horizontal = trigger,
            1 => configuration.boost = trigger,
            _ => configuration.bypass = trigger,
        }
        self.change(
            |settings, id| {
                if let Some(id) = id {
                    settings
                        .profiles
                        .get_mut(id)
                        .expect("selected profile")
                        .keys = Some(configuration);
                } else {
                    settings.keys = configuration;
                    settings.toggle_key = None;
                    settings.dash_key = None;
                    settings.block_key = None;
                }
            },
            cx,
        );
    }

    fn bind(&mut self, action: Action, cx: &mut Context<Self>) {
        let Some(trigger) = self.target else { return };
        self.change(
            move |settings, id| {
                let bindings = match id {
                    Some(id) => {
                        &mut settings
                            .profiles
                            .get_mut(id)
                            .expect("selected profile")
                            .bindings
                    }
                    None => &mut settings.bindings,
                };
                bindings.retain(|binding| binding.trigger != trigger);
                bindings.push(Binding { trigger, action });
            },
            cx,
        );
    }

    fn permission(&mut self, hid: bool, cx: &mut Context<Self>) {
        let (permission, name) = if hid {
            (MousePermission::InputMonitoring, "输入监控")
        } else {
            (MousePermission::Accessibility, "辅助功能")
        };
        match monitor_link::request_mouse_permission(&self.store, permission) {
            Ok(()) => {
                self.message = Some(format!("在 macOS {name}列表中启用 Cherry blossom 菜单栏。"));
            }
            Err(error) => self.message = Some(format!("{error:#}")),
        }
        cx.notify();
    }

    fn direction(&self, theme: &Theme, cx: &Context<Self>) -> impl IntoElement {
        let settings = self.effective();
        let options = [
            (Direction::Windows, "Windows"),
            (Direction::Natural, "自然"),
            (Direction::System, "跟随系统"),
            (Direction::Reverse, "反转系统"),
        ];
        surface("wheel-direction", theme)
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .child(Label::new("滚动方向").font_weight(FontWeight::SEMIBOLD))
                    .child(
                        Button::new("windows-preset")
                            .label("应用 Windows 预设")
                            .small()
                            .outline()
                            .on_click(cx.listener(|this, _, _, cx| {
                                if this.current_app.is_some() {
                                    this.change(
                                        |settings, app| {
                                            if let Some(profile) =
                                                app.and_then(|id| settings.profiles.get_mut(id))
                                            {
                                                profile.direction = Some(Direction::Windows);
                                                profile.reverse_horizontal = Some(false);
                                                profile.reverse_vertical = Some(false);
                                                profile.smooth_horizontal = Some(true);
                                                profile.smooth_vertical = Some(true);
                                                profile.excluded = false;
                                            }
                                        },
                                        cx,
                                    );
                                } else {
                                    this.change(|settings, _| settings.windows_preset(), cx);
                                }
                            })),
                    ),
            )
            .child(
                Button::new("windows-direction-only")
                    .small()
                    .ghost()
                    .label("仅应用 Windows 方向")
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.change(
                            |settings, app| {
                                if let Some(profile) =
                                    app.and_then(|id| settings.profiles.get_mut(id))
                                {
                                    profile.direction = Some(Direction::Windows);
                                    profile.enabled = Some(true);
                                    profile.excluded = false;
                                    profile.reverse_horizontal = Some(false);
                                    profile.reverse_vertical = Some(false);
                                    profile.smooth_horizontal = Some(false);
                                    profile.smooth_vertical = Some(false);
                                    profile.trackpad = Some(false);
                                    profile.high_resolution = Some(false);
                                } else {
                                    settings.windows_direction_only();
                                }
                            },
                            cx,
                        )
                    })),
            )
            .child(
                div()
                    .flex()
                    .flex_wrap()
                    .gap_2()
                    .children(options.map(|(value, title)| {
                        let button = Button::new(title)
                            .small()
                            .label(title)
                            .on_click(cx.listener(move |this, _, _, cx| {
                                this.change(
                                    |settings, app| match app {
                                        Some(id) => {
                                            settings
                                                .profiles
                                                .get_mut(id)
                                                .expect("profile")
                                                .direction = Some(value)
                                        }
                                        None => settings.direction = value,
                                    },
                                    cx,
                                );
                            }));
                        if settings.direction == value {
                            button.primary()
                        } else {
                            button.ghost()
                        }
                    })),
            )
            .child(note(
                "Windows 方向独立于 macOS 的自然滚动设置。触控板手势继续由系统处理。",
                theme,
            ))
            .child(
                div().flex().flex_wrap().gap_x_5().gap_y_2().children(
                    [
                        ("reverse-y", "反转纵向", settings.reverse.1),
                        ("reverse-x", "反转横向", settings.reverse.0),
                        ("smooth-y", "平滑纵向", settings.smooth.1),
                        ("smooth-x", "平滑横向", settings.smooth.0),
                    ]
                    .map(|(key, title, enabled)| {
                        Checkbox::new(key)
                            .label(title)
                            .checked(enabled)
                            .on_click(cx.listener(move |this, value, _, cx| {
                                this.change(
                                    |settings, id| {
                                        if let Some(profile) =
                                            id.and_then(|id| settings.profiles.get_mut(id))
                                        {
                                            match key {
                                                "reverse-y" => {
                                                    profile.reverse_vertical = Some(*value)
                                                }
                                                "reverse-x" => {
                                                    profile.reverse_horizontal = Some(*value)
                                                }
                                                "smooth-y" => {
                                                    profile.smooth_vertical = Some(*value)
                                                }
                                                _ => profile.smooth_horizontal = Some(*value),
                                            }
                                        } else {
                                            match key {
                                                "reverse-y" => settings.reverse_vertical = *value,
                                                "reverse-x" => settings.reverse_horizontal = *value,
                                                "smooth-y" => settings.smooth_vertical = *value,
                                                _ => settings.smooth_horizontal = *value,
                                            }
                                        }
                                    },
                                    cx,
                                )
                            }))
                    }),
                ),
            )
    }

    fn tuning(&self, theme: &Theme, cx: &Context<Self>) -> impl IntoElement {
        let settings = self.effective();
        surface("wheel-tuning", theme)
            .child(Label::new("滚动手感").font_weight(FontWeight::SEMIBOLD))
            .children(Parameter::ALL.map(|(parameter, label, context)| {
                let value = parameter.value(settings);
                let (min, max, step) = parameter.bounds();
                let displayed = if matches!(parameter, Parameter::Speed) {
                    format!("×{value:.1}")
                } else {
                    format!("{value:.2}")
                };
                div()
                    .id(label)
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(
                        div()
                            .flex_1()
                            .child(Label::new(label).text_sm())
                            .child(note(context, theme)),
                    )
                    .children(
                        [(-1., "减少", "−"), (1., "增加", "+")]
                            .into_iter()
                            .enumerate()
                            .flat_map(|(i, (sign, accessible, glyph))| {
                                let button = Button::new((accessible, i))
                                    .label(glyph)
                                    .small()
                                    .outline()
                                    .disabled(
                                        sign < 0. && value <= min || sign > 0. && value >= max,
                                    )
                                    .on_click(cx.listener(move |this, _, _, cx| {
                                        let next = (parameter.value(this.effective())
                                            + step * sign)
                                            .clamp(min, max);
                                        this.change(
                                            |settings, id| match id
                                                .and_then(|id| settings.profiles.get_mut(id))
                                            {
                                                Some(profile) => match parameter {
                                                    Parameter::Step => profile.step = Some(next),
                                                    Parameter::Speed => profile.speed = Some(next),
                                                    Parameter::Duration => {
                                                        profile.duration = Some(next)
                                                    }
                                                    Parameter::DeadZone => {
                                                        profile.dead_zone = Some(next)
                                                    }
                                                },
                                                None => match parameter {
                                                    Parameter::Step => settings.step = next,
                                                    Parameter::Speed => settings.speed = next,
                                                    Parameter::Duration => settings.duration = next,
                                                    Parameter::DeadZone => {
                                                        settings.dead_zone = next
                                                    }
                                                },
                                            },
                                            cx,
                                        )
                                    }))
                                    .into_any_element();
                                if i == 0 {
                                    vec![
                                        button,
                                        Label::new(displayed.clone())
                                            .w(px(52.))
                                            .text_center()
                                            .into_any_element(),
                                    ]
                                } else {
                                    vec![button]
                                }
                            }),
                    )
            }))
            .children(
                [
                    ("simulate-touch", "模拟触控板滚动阶段", settings.trackpad),
                    (
                        "high-res",
                        "接管无滚动阶段的高精度滚轮",
                        settings.high_resolution,
                    ),
                ]
                .map(|(key, label, enabled)| {
                    Checkbox::new(key)
                        .label(label)
                        .checked(enabled)
                        .on_click(cx.listener(move |this, value, _, cx| {
                            this.change(
                                |settings, id| {
                                    if let Some(profile) =
                                        id.and_then(|id| settings.profiles.get_mut(id))
                                    {
                                        if key == "simulate-touch" {
                                            profile.trackpad = Some(*value);
                                        } else {
                                            profile.high_resolution = Some(*value);
                                        }
                                    } else if key == "simulate-touch" {
                                        settings.trackpad = *value;
                                    } else {
                                        settings.high_resolution = *value;
                                    }
                                },
                                cx,
                            );
                        }))
                }),
            )
    }

    fn test_strip(&self, theme: &Theme, cx: &Context<Self>) -> impl IntoElement {
        let ink: Hsla = rgb(if theme.is_dark() { 0xb9e9d5 } else { 0x153a37 }).into();
        let backdrop = rgb(if theme.is_dark() { 0x172e2c } else { 0xe2f1eb });
        let line = rgb(if theme.is_dark() { 0x49766a } else { 0x9dbeae });
        let trace = self.test_offset.round() as i32;
        div()
            .id("wheel-tester")
            .rounded_lg()
            .bg(backdrop)
            .text_color(ink)
            .p_4()
            .flex()
            .flex_col()
            .gap_2()
            .child(
                Label::new("在这里滚动")
                    .text_color(ink)
                    .font_weight(FontWeight::SEMIBOLD),
            )
            .child(div().flex().gap_1().children((0..31_i32).map(|tick| {
                let active = tick == (15 + trace).rem_euclid(31);
                div()
                    .flex_1()
                    .h(px(if active {
                        25.
                    } else if tick % 5 == 0 {
                        16.
                    } else {
                        10.
                    }))
                    .rounded_sm()
                    .bg(if active { ink.into() } else { line })
                    .self_end()
            })))
            .child(
                Label::new(format!(
                    "横向 {:.0}  /  纵向 {:.0}",
                    self.testing.x.as_f32(),
                    self.testing.y.as_f32()
                ))
                .text_color(ink)
                .text_sm(),
            )
            .on_scroll(cx.listener(|this, event: &ScrollEvent, _, cx| {
                this.testing = event.delta.pixel_delta(px(12.));
                this.test_offset -= this.testing.y.as_f32() / 8.;
                this.test_offset += this.testing.x.as_f32() / 8.;
                cx.stop_propagation();
                cx.notify();
            }))
    }

    fn profile_selector(&self, theme: &Theme, cx: &Context<Self>) -> impl IntoElement {
        surface("wheel-profile-selector", theme)
            .child(Label::new("按应用设置").font_weight(FontWeight::SEMIBOLD))
            .child(
                div()
                    .flex()
                    .gap_2()
                    .child(
                        Button::new("global")
                            .label("全局")
                            .small()
                            .outline()
                            .on_click(cx.listener(|this, _, _, cx| {
                                this.current_app = None;
                                cx.notify();
                            })),
                    )
                    .child(
                        Button::new("add-app")
                            .label("添加应用…")
                            .small()
                            .ghost()
                            .on_click(
                                cx.listener(|this, _, window, cx| this.choose_profile(window, cx)),
                            ),
                    ),
            )
            .children(self.mouse.profiles.iter().map(|(id, profile)| {
                let id = id.clone();
                let label = match id.rsplit('.').next() {
                    Some(name) if !name.is_empty() => name.to_owned(),
                    _ => id.clone(),
                };
                let button = Button::new(SharedString::from(id.clone()))
                    .label(if profile.excluded {
                        format!("{label}（排除）")
                    } else {
                        label
                    })
                    .small()
                    .tooltip(id.clone())
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.current_app = Some(id.clone());
                        cx.notify();
                    }));
                button.ghost()
            }))
            .when_some(self.current_app.as_ref(), |content, id| {
                let excluded = self.mouse.excluded_bundle_ids.contains(id)
                    || self.mouse.profiles.get(id).is_some_and(|p| p.excluded);
                content
                    .child(note(id.clone(), theme))
                    .child(
                        Checkbox::new("force-profile")
                            .label("全局关闭时仍使用此应用规则")
                            .checked(
                                self.mouse
                                    .profiles
                                    .get(id)
                                    .is_some_and(|p| p.enabled == Some(true)),
                            )
                            .on_click(cx.listener(|this, checked: &bool, _, cx| {
                                this.change(
                                    |settings, app| {
                                        if let Some(profile) =
                                            app.and_then(|id| settings.profiles.get_mut(id))
                                        {
                                            profile.enabled = (*checked).then_some(true);
                                            if *checked {
                                                profile.excluded = false;
                                            }
                                        }
                                    },
                                    cx,
                                )
                            })),
                    )
                    .child(
                        Checkbox::new("exclude-profile")
                            .label("在此应用保留原始输入")
                            .checked(excluded)
                            .on_click(cx.listener(|this, value, _, cx| {
                                this.change(
                                    |settings, app| {
                                        if let Some(id) = app {
                                            settings
                                                .excluded_bundle_ids
                                                .retain(|existing| existing != id);
                                            settings
                                                .profiles
                                                .get_mut(id)
                                                .expect("profile")
                                                .excluded = *value;
                                        }
                                    },
                                    cx,
                                )
                            })),
                    )
                    .child(
                        Button::new("reset-profile")
                            .label("恢复继承全局设置")
                            .small()
                            .ghost()
                            .on_click(cx.listener(|this, _, _, cx| {
                                this.change(
                                    |settings, app| {
                                        if let Some(id) = app {
                                            settings
                                                .excluded_bundle_ids
                                                .retain(|existing| existing != id);
                                            settings.profiles.insert(
                                                id.to_owned(),
                                                AppProfile {
                                                    inherit_bindings: true,
                                                    ..Default::default()
                                                },
                                            );
                                        }
                                    },
                                    cx,
                                )
                            })),
                    )
            })
    }

    fn action_page(&self, theme: &Theme, cx: &Context<Self>) -> impl IntoElement {
        let can_record = self.runtime.active && !self.store.preview && self.capture.is_none();
        let profile = self
            .current_app
            .as_ref()
            .and_then(|id| self.mouse.profiles.get(id));
        let bindings = profile.map_or(self.mouse.bindings.as_slice(), |profile| {
            profile.bindings.as_slice()
        });
        surface("wheel-actions", theme)
            .child(
                div()
                    .flex()
                    .justify_between()
                    .items_center()
                    .child(Label::new("按钮与快捷键").font_weight(FontWeight::SEMIBOLD))
                    .child(
                        Button::new("capture-trigger")
                            .label("录制输入…")
                            .small()
                            .outline()
                            .disabled(!can_record)
                            .on_click(cx.listener(|this, _, _, cx| {
                                this.start_capture(Capture::Trigger, cx)
                            })),
                    ),
            )
            .when(
                self.runtime.active && !self.runtime.hid_trusted,
                |content| {
                    content.child(
                        div()
                            .flex()
                            .items_center()
                            .gap_2()
                            .child(note("录制 Logitech 专用按键需要输入监控权限", theme))
                            .child(
                                Button::new("authorize-logitech")
                                    .label("授权…")
                                    .small()
                                    .ghost()
                                    .disabled(self.store.preview)
                                    .on_click(
                                        cx.listener(|this, _, _, cx| this.permission(true, cx)),
                                    ),
                            ),
                    )
                },
            )
            .when_some(profile, |content, profile| {
                content.child(
                    Checkbox::new("inherit-actions")
                        .label("继承全局按钮绑定")
                        .checked(profile.inherit_bindings)
                        .on_click(cx.listener(|this, checked: &bool, _, cx| {
                            this.change(
                                |settings, id| {
                                    if let Some(profile) =
                                        id.and_then(|id| settings.profiles.get_mut(id))
                                    {
                                        profile.inherit_bindings = *checked;
                                    }
                                },
                                cx,
                            )
                        })),
                )
            })
            .children(bindings.iter().enumerate().map(|(index, entry)| {
                let trigger = entry.trigger;
                div()
                    .id(("binding", index))
                    .flex()
                    .gap_2()
                    .items_center()
                    .child(Label::new(trigger.title()).text_sm().w(px(110.)))
                    .child(Label::new(entry.action.title()).text_sm().flex_1())
                    .child(
                        Button::new(("delete-binding", index))
                            .label("移除")
                            .small()
                            .ghost()
                            .on_click(cx.listener(move |this, _, _, cx| {
                                this.change(
                                    |settings, id| {
                                        let bindings = match id {
                                            Some(id) => {
                                                &mut settings
                                                    .profiles
                                                    .get_mut(id)
                                                    .expect("profile")
                                                    .bindings
                                            }
                                            None => &mut settings.bindings,
                                        };
                                        bindings.retain(|entry| entry.trigger != trigger);
                                    },
                                    cx,
                                )
                            })),
                    )
            }))
            .child(
                div()
                    .flex()
                    .flex_wrap()
                    .gap_2()
                    .children([2_u16, 3, 4, 5].map(|button| {
                        let trigger = Trigger::Button(button);
                        let item = Button::new(("button", usize::from(button)))
                            .label(trigger.title())
                            .small()
                            .on_click(cx.listener(move |this, _, _, cx| {
                                this.target = Some(trigger);
                                cx.notify();
                            }));
                        if self.target == Some(trigger) {
                            item.primary()
                        } else {
                            item.outline()
                        }
                    })),
            )
            .when_some(self.target, |content, trigger| {
                content
                    .child(
                        Label::new(format!("为 {} 指定动作", trigger.title()))
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_sm(),
                    )
                    .child(Input::new(&self.arguments).w_full())
                    .child(
                        div()
                            .id("mouse-action-targets")
                            .flex()
                            .flex_wrap()
                            .gap_2()
                            .on_drop(cx.listener(|this, paths: &ExternalPaths, _, cx| {
                                if let Some(path) = paths.paths().first() {
                                    this.bind_path(path.clone(), false, cx);
                                }
                            }))
                            .child(
                                Button::new("capture-shortcut")
                                    .label("录制快捷键…")
                                    .outline()
                                    .small()
                                    .disabled(!can_record)
                                    .on_click(cx.listener(|this, _, _, cx| {
                                        this.start_capture(Capture::Shortcut, cx)
                                    })),
                            )
                            .child(
                                Button::new("add-open-action")
                                    .label("打开应用或文件…")
                                    .outline()
                                    .small()
                                    .on_click(cx.listener(|this, _, window, cx| {
                                        this.choose_action_path(false, window, cx)
                                    })),
                            )
                            .child(
                                Button::new("add-script-action")
                                    .label("运行脚本…")
                                    .outline()
                                    .small()
                                    .on_click(cx.listener(|this, _, window, cx| {
                                        this.choose_action_path(true, window, cx)
                                    })),
                            )
                            .children(
                                [
                                    (
                                        "向上滚动",
                                        Action::Scroll {
                                            vertical: 120,
                                            horizontal: 0,
                                        },
                                    ),
                                    (
                                        "向下滚动",
                                        Action::Scroll {
                                            vertical: -120,
                                            horizontal: 0,
                                        },
                                    ),
                                    (
                                        "向左滚动",
                                        Action::Scroll {
                                            vertical: 0,
                                            horizontal: 120,
                                        },
                                    ),
                                    (
                                        "向右滚动",
                                        Action::Scroll {
                                            vertical: 0,
                                            horizontal: -120,
                                        },
                                    ),
                                    ("中键点击", Action::Button { button: 2 }),
                                ]
                                .map(|(label, action)| {
                                    Button::new(label).label(label).ghost().small().on_click(
                                        cx.listener(move |this, _, _, cx| {
                                            this.bind(action.clone(), cx)
                                        }),
                                    )
                                }),
                            )
                            .children(SystemAction::ALL.map(|(label, action)| {
                                Button::new(label).label(label).ghost().small().on_click(
                                    cx.listener(move |this, _, _, cx| {
                                        this.bind(Action::System { action }, cx)
                                    }),
                                )
                            })),
                    )
            })
    }

    fn holds(&self, theme: &Theme, cx: &Context<Self>) -> impl IntoElement {
        let keys = self.effective().keys;
        surface("wheel-holds", theme)
            .child(Label::new("按住时临时调整").font_weight(FontWeight::SEMIBOLD))
            .children(
                [
                    ("切换为横向", keys.horizontal),
                    ("加速", keys.boost),
                    ("跳过平滑", keys.bypass),
                ]
                .into_iter()
                .enumerate()
                .map(|(index, (label, key))| {
                    div()
                        .id(("hold", index))
                        .flex()
                        .gap_2()
                        .items_center()
                        .child(Label::new(label).text_sm().flex_1())
                        .child(
                            Button::new(("record-hold", index))
                                .label(key.map_or("未设置".into(), Trigger::title))
                                .outline()
                                .small()
                                .disabled(
                                    !self.runtime.active
                                        || self.store.preview
                                        || self.capture.is_some(),
                                )
                                .on_click(cx.listener(move |this, _, _, cx| {
                                    this.start_capture(Capture::Hold(index), cx)
                                })),
                        )
                        .when(key.is_some(), |row| {
                            row.child(
                                Button::new(("unset-hold", index))
                                    .label("清除")
                                    .ghost()
                                    .small()
                                    .on_click(cx.listener(move |this, _, _, cx| {
                                        this.store_hold(index, None, cx)
                                    })),
                            )
                        })
                }),
            )
    }
}

impl Render for MousePage {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let theme = cx.theme();
        let status = if self.runtime.paused {
            "鼠标处理已暂停"
        } else if !self.mouse.has_active_rules() {
            "已关闭"
        } else if self.runtime.active {
            "正在处理滚轮输入"
        } else if !self.runtime.trusted {
            "等待辅助功能授权"
        } else {
            "等待菜单栏组件"
        };
        let page = match self.section {
            Section::Wheel => div()
                .flex()
                .flex_col()
                .gap_3()
                .child(self.direction(theme, cx))
                .child(self.tuning(theme, cx))
                .child(self.holds(theme, cx)),
            Section::Actions => div().child(self.action_page(theme, cx)),
        };
        let responsive = window.viewport_size().width >= px(1050.);
        div()
            .id("mouse-studio")
            .size_full()
            .flex()
            .flex_col()
            .min_h_0()
            .p_5()
            .gap_3()
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .flex_wrap()
                    .gap_2()
                    .child(section_title("鼠标滚动"))
                    .child(
                        div()
                            .flex()
                            .gap_3()
                            .items_center()
                            .child(note(status, theme))
                            .child(
                                Checkbox::new("enable-mouse-tools")
                                    .label("启用")
                                    .checked(self.mouse.enabled)
                                    .on_click(cx.listener(|this, checked: &bool, _, cx| {
                                        this.change(|settings, _| settings.enabled = *checked, cx);
                                    })),
                            )
                            .when(
                                self.mouse.has_active_rules() || self.runtime.paused,
                                |row| {
                                    row.child(
                                        Button::new("pause-mouse-processing")
                                            .label(if self.runtime.paused {
                                                "恢复处理"
                                            } else {
                                                "暂停处理"
                                            })
                                            .small()
                                            .outline()
                                            .disabled(self.store.preview)
                                            .on_click(
                                                cx.listener(|this, _, _, cx| this.toggle_pause(cx)),
                                            ),
                                    )
                                },
                            )
                            .when(
                                self.mouse.has_active_rules()
                                    && !self.runtime.trusted
                                    && !self.runtime.paused,
                                |row| {
                                    row.child(
                                        Button::new("authorize-mouse")
                                            .label("授权…")
                                            .small()
                                            .outline()
                                            .disabled(self.store.preview)
                                            .on_click(cx.listener(|this, _, _, cx| {
                                                this.permission(false, cx)
                                            })),
                                    )
                                },
                            ),
                    ),
            )
            .child(div().flex().gap_2().children(
                [("滚轮", Section::Wheel), ("按键动作", Section::Actions)].map(
                    |(label, section)| {
                        let button = Button::new(label)
                            .label(label)
                            .small()
                            .on_click(cx.listener(move |this, _, _, cx| {
                                this.section = section;
                                cx.notify();
                            }));
                        if section == self.section {
                            button.primary()
                        } else {
                            button.ghost()
                        }
                    },
                ),
            ))
            .when(self.capture.is_some(), |page| {
                page.child(
                    Button::new("cancel-recording")
                        .small()
                        .ghost()
                        .label("取消录制")
                        .on_click(cx.listener(|this, _, _, cx| this.cancel_capture(cx))),
                )
            })
            .when_some(
                self.message.as_ref().or(self.runtime.error.as_ref()),
                |content, message| content.child(note(message.clone(), theme)),
            )
            .child(
                div()
                    .id("mouse-studio-content")
                    .flex_1()
                    .min_h_0()
                    .overflow_y_scroll()
                    .pb_4()
                    .child(
                        div()
                            .flex()
                            .gap_3()
                            .when(!responsive, |row| row.flex_col())
                            .child(div().flex_1().min_w_0().child(page))
                            .child(
                                div()
                                    .flex()
                                    .flex_col()
                                    .gap_3()
                                    .when(responsive, |col| col.w(px(284.)).flex_shrink_0())
                                    .child(self.test_strip(theme, cx))
                                    .child(self.profile_selector(theme, cx)),
                            ),
                    ),
            )
    }
}

fn surface(id: &'static str, theme: &Theme) -> Stateful<Div> {
    div()
        .id(id)
        .flex()
        .flex_col()
        .gap_3()
        .p_4()
        .rounded_lg()
        .border_1()
        .border_color(theme.border)
        .bg(theme.background)
}
