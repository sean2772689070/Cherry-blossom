use std::time::Duration;

use gpui_kit::base::Disableable as _;
use gpui_kit::component::{
    ActiveTheme, WindowExt,
    button::Button,
    input::{Input, InputState},
    label::Label,
};
use gpui_kit::prelude::FluentBuilder as _;
use gpui_kit::*;

use super::{
    monitor::{MonitorColors, TrendRange, panel, trend},
    note, section_title,
};
use crate::{
    metrics::Snapshot,
    platform::{
        hardware::{self, FanMode, FanRequest, FanService},
        monitor_link,
    },
    store::Store,
};

pub struct FansPage {
    store: Store,
    service: Option<FanService>,
    snapshot: Snapshot,
    temperature: Option<f64>,
    reading: Option<f64>,
    speed: Entity<InputState>,
    start: Entity<InputState>,
    end: Entity<InputState>,
    feedback: Option<(String, bool)>,
    busy: bool,
    confirming: bool,
    _monitor: Task<()>,
}

impl FansPage {
    pub fn new(store: Store, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let (start, end) = hardware::curve_settings(&store);
        let input =
            |placeholder, value: Option<u8>, window: &mut Window, cx: &mut Context<Self>| {
                cx.new(|cx| {
                    let mut input = InputState::new(window, cx).placeholder(placeholder);
                    if let Some(value) = value {
                        input.set_value(value.to_string(), window, cx);
                    }
                    input
                })
            };
        let speed = input("RPM", None, window, cx);
        let start = input("°C", Some(start), window, cx);
        let end = input("°C", Some(end), window, cx);
        let source = store.clone();
        let executor = cx.background_executor().clone();
        let monitor = cx.spawn_in(window, async move |view, cx| {
            loop {
                let source = source.clone();
                let (service, snapshot, temperature, reading) = executor
                    .spawn(async move {
                        let snapshot = monitor_link::ready_snapshot(&source, false).ok();
                        let temperature =
                            snapshot.as_ref().and_then(|data| data.hardware.temperature);
                        let reading = snapshot
                            .as_ref()
                            .and_then(|data| data.hardware.fans.first().copied());
                        (hardware::fan_service(), snapshot, temperature, reading)
                    })
                    .await;
                if !matches!(
                    cx.update(|_, cx| view.update(cx, |this, cx| {
                        if !this.busy {
                            this.service = Some(service);
                        }
                        if let Some(snapshot) = snapshot {
                            this.snapshot = snapshot;
                        }
                        this.temperature = temperature;
                        this.reading = reading;
                        cx.notify();
                    })),
                    Ok(Ok(()))
                ) {
                    break;
                }
                executor.timer(Duration::from_secs(2)).await;
            }
        });
        Self {
            store,
            service: None,
            snapshot: Snapshot::default(),
            temperature: None,
            reading: None,
            speed,
            start,
            end,
            feedback: None,
            busy: false,
            confirming: false,
            _monitor: monitor,
        }
    }

    fn run(&mut self, request: Option<FanRequest>, window: &mut Window, cx: &mut Context<Self>) {
        if self.busy || self.store.preview {
            return;
        }
        if request.is_some() && !matches!(self.service, Some(FanService::Ready { .. })) {
            return;
        }
        self.busy = true;
        self.feedback = None;
        let store = self.store.clone();
        cx.spawn_in(window, async move |view, cx| {
            let (result, service) = cx
                .background_executor()
                .spawn(async move {
                    let result = request
                        .map_or_else(hardware::register, |mode| hardware::request(mode, &store));
                    (result, hardware::fan_service())
                })
                .await;
            let _ = cx.update(|_, cx| {
                view.update(cx, |this, cx| {
                    this.busy = false;
                    this.service = Some(service);
                    this.feedback = Some(match result {
                        Ok(note) => (note, false),
                        Err(error) => (format!("{error:#}"), true),
                    });
                    cx.notify();
                })
            });
        })
        .detach();
        cx.notify();
    }

    fn confirm(&mut self, request: FanRequest, window: &mut Window, cx: &mut Context<Self>) {
        if self.confirming || self.busy || self.store.preview {
            return;
        }
        let title = match request {
            FanRequest::Fixed(rpm) => format!("将风扇设为 {rpm} RPM？"),
            FanRequest::Curve { start, end } => format!("启用 {start}–{end} °C 温控曲线？"),
            FanRequest::Automatic => return,
        };
        self.confirming = true;
        let view = cx.entity().downgrade();
        window.open_alert_dialog(cx, move |alert, _, _| {
            let confirmed = view.clone();
            let closed = view.clone();
            alert
                .confirm()
                .title(title.clone())
                .description("读数异常、温度过高或失去连接时，助手会恢复系统自动调速。")
                .centered()
                .ok_text("启用手动控制")
                .cancel_text("取消")
                .on_ok(move |_, window, cx| {
                    let _ = confirmed.update(cx, |this, cx| this.run(Some(request), window, cx));
                    true
                })
                .on_close(move |_, _, cx| {
                    let _ = closed.update(cx, |this, cx| {
                        this.confirming = false;
                        cx.notify();
                    });
                })
        });
        cx.notify();
    }

    fn invalid(&mut self, message: &str, cx: &mut Context<Self>) {
        self.feedback = Some((message.into(), true));
        cx.notify();
    }
}

impl Render for FansPage {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let theme = cx.theme();
        let (connection, mode, rpm, target) = match self.service {
            Some(FanService::Ready { mode, rpm, target }) => (
                "控制服务已连接",
                match mode {
                    FanMode::Automatic => "系统自动",
                    FanMode::Manual => "手动控制中",
                    FanMode::Curve => "手动温控曲线",
                    FanMode::Fixed => "固定转速",
                    FanMode::Unknown => "读取模式失败",
                },
                rpm,
                if mode == FanMode::Automatic {
                    None
                } else {
                    target
                },
            ),
            Some(FanService::NeedsApproval) => {
                ("等待 macOS 批准控制服务", "模式未读取", None, None)
            }
            Some(FanService::NeedsRegistration) => ("控制服务尚未注册", "模式未读取", None, None),
            Some(FanService::Starting) => ("已注册，等待控制服务连接", "模式未读取", None, None),
            Some(FanService::Unavailable) => ("控制服务不可用", "模式未读取", None, None),
            None => ("正在检测控制服务", "正在读取", None, None),
        };
        let rpm = rpm
            .or(self.reading)
            .map_or_else(|| "—".into(), |value| format!("{value:.0} RPM"));
        let temperature = self
            .temperature
            .map_or_else(|| "—".into(), |value| format!("{value:.0} °C"));
        let ready = matches!(self.service, Some(FanService::Ready { .. }));
        let blocked = self.busy || !ready || self.store.preview;
        let wide = window.viewport_size().width >= px(1040.);
        let colors = MonitorColors::new(theme);
        let recent = panel(theme)
            .child(Label::new("近 5 分钟散热趋势").font_weight(FontWeight::SEMIBOLD))
            .child(
                div().flex().gap_4().children(
                    [
                        (
                            "fan-temp-history",
                            "CPU 温度",
                            (|p: &crate::metrics::Reading| p.temperature)
                                as fn(&crate::metrics::Reading) -> Option<f64>,
                            colors.cpu,
                            100.,
                        ),
                        (
                            "fan-rpm-history",
                            "风扇转速",
                            (|p: &crate::metrics::Reading| p.fan_rpm)
                                as fn(&crate::metrics::Reading) -> Option<f64>,
                            colors.memory,
                            4200.,
                        ),
                    ]
                    .map(|(id, label, read, color, maximum)| {
                        div()
                            .id(label)
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .flex_col()
                            .gap_1()
                            .child(note(label, theme))
                            .child(div().h(px(45.)).child(trend(
                                &self.snapshot,
                                TrendRange::Recent,
                                id,
                                label,
                                read,
                                color,
                                maximum,
                            )))
                    }),
                ),
            );
        let fixed = panel(theme)
            .flex_1()
            .min_w_0()
            .child(Label::new("固定转速").font_weight(FontWeight::SEMIBOLD))
            .child(note("输入 1000–4200 RPM，实际范围由固件决定。", theme))
            .child(
                div()
                    .flex()
                    .flex_wrap()
                    .gap_2()
                    .items_center()
                    .child(Input::new(&self.speed).w(rems(7.)))
                    .child(
                        Button::new("fixed-speed")
                            .label("设定转速…")
                            .outline()
                            .disabled(blocked)
                            .on_click(cx.listener(|this, _, window, cx| {
                                match this.speed.read(cx).value().trim().parse::<u16>() {
                                    Ok(rpm @ 1000..=4200) => {
                                        this.confirm(FanRequest::Fixed(rpm), window, cx)
                                    }
                                    _ => this.invalid("请输入 1000–4200 之间的整数转速。", cx),
                                }
                            })),
                    ),
            );
        let curve = panel(theme)
            .flex_1()
            .min_w_0()
            .child(Label::new("温控曲线").font_weight(FontWeight::SEMIBOLD))
            .child(note(
                "按温度自动提速。阈值为 30–80 °C，至少相差 10 °C。",
                theme,
            ))
            .child(
                div()
                    .flex()
                    .flex_wrap()
                    .gap_3()
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap_1()
                            .child(note("开始提速", theme))
                            .child(Input::new(&self.start).w(rems(6.))),
                    )
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap_1()
                            .child(note("最高转速", theme))
                            .child(Input::new(&self.end).w(rems(6.))),
                    ),
            )
            .child(
                Button::new("enable-curve")
                    .label("启用温控曲线…")
                    .outline()
                    .disabled(blocked)
                    .on_click(cx.listener(|this, _, window, cx| {
                        let start = this.start.read(cx).value().trim().parse::<u8>();
                        let end = this.end.read(cx).value().trim().parse::<u8>();
                        if let (Ok(start @ 30..=70), Ok(end @ 40..=80)) = (start, end)
                            && end.saturating_sub(start) >= 10
                        {
                            this.confirm(FanRequest::Curve { start, end }, window, cx);
                        } else {
                            this.invalid("请输入相差至少 10 °C 的两个有效阈值。", cx);
                        }
                    })),
            );
        div()
            .id("fans-page")
            .size_full()
            .min_h_0()
            .overflow_y_scroll()
            .p_5()
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap_4()
                    .child(section_title("风扇控制"))
                    .child(
                        panel(theme)
                            .child(
                                div()
                                    .flex()
                                    .flex_wrap()
                                    .items_center()
                                    .justify_between()
                                    .gap_2()
                                    .child(note(connection, theme))
                                    .when(
                                        self.service == Some(FanService::NeedsRegistration),
                                        |row| {
                                            row.child(
                                                Button::new("register-fan")
                                                    .label("注册控制服务")
                                                    .outline()
                                                    .disabled(self.store.preview || self.busy)
                                                    .on_click(cx.listener(
                                                        |this, _, window, cx| {
                                                            this.run(None, window, cx)
                                                        },
                                                    )),
                                            )
                                        },
                                    )
                                    .when(
                                        matches!(
                                            self.service,
                                            Some(FanService::NeedsApproval | FanService::Starting)
                                        ),
                                        |row| {
                                            row.child(
                                                Button::new("fan-login-settings")
                                                    .label("打开登录项与扩展")
                                                    .outline()
                                                    .disabled(self.store.preview)
                                                    .on_click(|_, _, _| {
                                                        hardware::open_login_settings()
                                                    }),
                                            )
                                        },
                                    ),
                            )
                            .child(
                                div().flex().flex_wrap().gap_6().py_2().children(
                                    [
                                        ("当前模式", mode.to_owned()),
                                        ("风扇转速", rpm),
                                        (
                                            "目标转速",
                                            target.map_or_else(
                                                || "—".into(),
                                                |value| format!("{value:.0} RPM"),
                                            ),
                                        ),
                                        ("CPU 温度", temperature),
                                    ]
                                    .map(|(name, value)| {
                                        div()
                                            .id(name)
                                            .flex_1()
                                            .min_w(rems(7.))
                                            .flex()
                                            .flex_col()
                                            .gap_1()
                                            .child(note(name, theme))
                                            .child(
                                                Label::new(value)
                                                    .text_2xl()
                                                    .font_weight(FontWeight::SEMIBOLD),
                                            )
                                    }),
                                ),
                            )
                            .child(
                                div()
                                    .flex()
                                    .flex_wrap()
                                    .items_center()
                                    .gap_3()
                                    .child(
                                        Button::new("fan-auto")
                                            .label("恢复系统自动")
                                            .outline()
                                            .disabled(
                                                blocked
                                                    || matches!(
                                                        self.service,
                                                        Some(FanService::Ready {
                                                            mode: FanMode::Automatic,
                                                            ..
                                                        })
                                                    ),
                                            )
                                            .on_click(cx.listener(|this, _, window, cx| {
                                                this.run(Some(FanRequest::Automatic), window, cx)
                                            })),
                                    )
                                    .child(note(
                                        if self.busy {
                                            "正在处理…"
                                        } else {
                                            "手动调速须逐次确认。"
                                        },
                                        theme,
                                    )),
                            ),
                    )
                    .child(recent)
                    .when_some(self.feedback.as_ref(), |body, (message, failed)| {
                        body.child(
                            Label::new(message.clone())
                                .text_sm()
                                .text_color(if *failed {
                                    theme.danger
                                } else {
                                    theme.foreground
                                }),
                        )
                    })
                    .child(
                        div()
                            .flex()
                            .gap_3()
                            .when(!wide, |row| row.flex_col())
                            .child(fixed)
                            .child(curve),
                    ),
            )
    }
}
