use std::{
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

use gpui_kit::base::Disableable as _;
use gpui_kit::component::{
    ActiveTheme, Icon, Sizable, Theme, WindowExt,
    button::{Button, ButtonVariant, ButtonVariants},
    label::Label,
};
use gpui_kit::prelude::FluentBuilder as _;
use gpui_kit::*;

use crate::{
    metrics::{self, Collector, Reading, Snapshot},
    platform::{agent, hardware, monitor_link, system},
    store::{Metric, Store},
};

use super::{
    Close, REFRESH_INTERVAL,
    monitor::{MonitorColors, TrendRange, meter, peak, swap_label, trend},
    note,
};

#[derive(Clone, Copy, PartialEq, Eq)]
enum Tab {
    Overview,
    Tools,
}

impl Tab {
    fn title(self) -> &'static str {
        match self {
            Self::Overview => "概览",
            Self::Tools => "工具",
        }
    }
}

#[derive(Clone)]
enum Operation {
    QuitApplication(PathBuf),
    Fan(hardware::FanRequest),
    Reclaim,
}

pub struct QuickPanel {
    store: Store,
    focus: FocusHandle,
    tab: Tab,
    expanded: Option<Metric>,
    snapshot: Snapshot,
    paused: bool,
    pinned: bool,
    acquired_focus: bool,
    all_apps: bool,
    options: bool,
    confirming: bool,
    busy: bool,
    last_reclaim: Option<Instant>,
    message: Option<String>,
    rank: Arc<AtomicBool>,
    _sampling: Task<()>,
}

impl QuickPanel {
    pub fn new(store: Store, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let focus = cx.focus_handle();
        window.focus(&focus, cx);
        cx.observe_window_activation(window, |this, window, _| {
            if window.is_window_active() {
                this.acquired_focus = true;
            } else if this.acquired_focus && !this.pinned && !this.confirming && !this.busy {
                window.remove_window();
            }
        })
        .detach();
        let rank = Arc::new(AtomicBool::new(false));
        let sample_ranking = rank.clone();
        let collector = Arc::new(Mutex::new(None::<Collector>));
        let sample_store = store.clone();
        let executor = cx.background_executor().clone();
        let sampling = cx.spawn_in(window, async move |view, cx| {
            loop {
                let source = collector.clone();
                let store = sample_store.clone();
                let include_ranking = sample_ranking.load(Ordering::Relaxed);
                let (snapshot, paused) = executor
                    .spawn(async move {
                        let paused = monitor_link::paused(&store);
                        if let Ok(snapshot) = monitor_link::ready_snapshot(&store, include_ranking)
                            && !snapshot.history.is_empty()
                        {
                            return (Some(snapshot), paused);
                        }
                        if paused {
                            return (None, paused);
                        }
                        let Some(mut source) = source.lock().ok() else {
                            return (None, paused);
                        };
                        if source.is_none() {
                            *source = Collector::new().ok();
                        }
                        (
                            source
                                .as_mut()
                                .map(|source| source.poll(include_ranking, true).clone()),
                            paused,
                        )
                    })
                    .await;
                if !matches!(
                    cx.update(|_, cx| view.update(cx, |this, cx| {
                        if let Some(snapshot) = snapshot {
                            this.snapshot = snapshot;
                        }
                        this.paused = paused;
                        cx.notify();
                    })),
                    Ok(Ok(()))
                ) {
                    break;
                }
                executor.timer(REFRESH_INTERVAL).await;
            }
        });
        Self {
            store,
            focus,
            tab: Tab::Overview,
            expanded: None,
            snapshot: Snapshot::default(),
            paused: false,
            pinned: false,
            acquired_focus: false,
            all_apps: false,
            options: false,
            confirming: false,
            busy: false,
            last_reclaim: None,
            message: None,
            rank,
            _sampling: sampling,
        }
    }

    fn report(&mut self, result: anyhow::Result<String>, cx: &mut Context<Self>) {
        self.message = Some(result.unwrap_or_else(|error| format!("{error:#}")));
        cx.notify();
    }

    fn open_page(&mut self, flag: &'static str, window: &mut Window, cx: &mut Context<Self>) {
        match agent::launch_feature(&self.store, flag, &[]) {
            Ok(_) if !self.pinned => window.remove_window(),
            Ok(_) => {}
            Err(error) => self.report(Err(error), cx),
        }
    }

    fn change_pause(&mut self, cx: &mut Context<Self>) {
        match monitor_link::set_paused(&self.store, !self.paused) {
            Ok(()) => {
                self.paused = !self.paused;
                cx.notify();
            }
            Err(error) => self.report(Err(error), cx),
        }
    }

    fn execute(&mut self, operation: Operation, window: &mut Window, cx: &mut Context<Self>) {
        if self.busy || self.store.preview {
            return;
        }
        if matches!(operation, Operation::Reclaim) {
            if self
                .last_reclaim
                .is_some_and(|last| last.elapsed() < Duration::from_secs(60))
            {
                self.report(Ok("请间隔 60 秒再整理内存。".into()), cx);
                return;
            }
            self.last_reclaim = Some(Instant::now());
        }
        if let Operation::QuitApplication(path) = &operation {
            self.report(
                system::quit_application(path).map(|()| "已请求正常退出应用。".into()),
                cx,
            );
            return;
        }
        self.busy = true;
        let store = self.store.clone();
        let executor = cx.background_executor().clone();
        cx.spawn_in(window, async move |view, cx| {
            let result = executor
                .spawn(async move {
                    match operation {
                        Operation::Fan(request) => hardware::request(request, &store),
                        Operation::Reclaim => system::reclaim_memory(),
                        Operation::QuitApplication(_) => unreachable!(),
                    }
                })
                .await;
            let _ = cx.update(|_, cx| {
                view.update(cx, |this, cx| {
                    this.busy = false;
                    this.report(result, cx);
                })
            });
        })
        .detach();
        cx.notify();
    }

    fn confirm(
        &mut self,
        operation: Operation,
        title: String,
        detail: &'static str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.confirming || self.busy || self.store.preview {
            return;
        }
        self.confirming = true;
        let view = cx.entity().downgrade();
        window.open_alert_dialog(cx, move |alert, _, _| {
            let confirm_view = view.clone();
            let close_view = view.clone();
            let operation = operation.clone();
            alert
                .confirm()
                .title(title.clone())
                .description(detail)
                .centered()
                .ok_variant(ButtonVariant::Danger)
                .ok_text("继续")
                .cancel_text("取消")
                .on_ok(move |_, window, cx| {
                    let _ = confirm_view
                        .update(cx, |this, cx| this.execute(operation.clone(), window, cx));
                    true
                })
                .on_close(move |_, _, cx| {
                    let _ = close_view.update(cx, |this, cx| {
                        this.confirming = false;
                        cx.notify();
                    });
                })
        });
    }

    fn copy_tool(&mut self, which: &'static str, cx: &mut Context<Self>) {
        let text = if which == "status" {
            let snapshot = &self.snapshot;
            let sample = snapshot.history.back().copied().unwrap_or_default();
            Some(format!(
                "CPU {} · GPU {} · 内存 {} / {} · 温度 {} · 风扇 {} · 网络 ↓{} ↑{}",
                metrics::percentage(sample.cpu),
                metrics::percentage(sample.gpu),
                metrics::capacity(snapshot.memory_used),
                metrics::capacity(snapshot.memory_total),
                temperature(snapshot),
                rpm(snapshot),
                metrics::transfer(sample.receive),
                metrics::transfer(sample.transmit)
            ))
        } else {
            cx.read_from_clipboard()
                .and_then(|item| item.text())
                .map(|text| {
                    if which == "trim" {
                        text.trim().to_owned()
                    } else {
                        text
                    }
                })
        };
        if let Some(text) = text {
            cx.write_to_clipboard(ClipboardItem::new_string(text));
            self.report(Ok("已复制到剪贴板。".into()), cx);
        } else {
            self.report(Ok("剪贴板中没有文本。".into()), cx);
        }
    }

    fn overview(&self, theme: &Theme, cx: &Context<Self>) -> impl IntoElement {
        use assets::IconName::*;
        let snapshot = &self.snapshot;
        let sample = snapshot.history.back().copied().unwrap_or_default();
        let colors = MonitorColors::new(theme);
        let preferences = self.store.preferences();
        let disk = snapshot.menu_disk(&preferences.disk_path);
        let disk_ratio = disk.and_then(|volume| volume.used_ratio());
        let ram_capacity = if snapshot.memory_total == 0 {
            "—".into()
        } else {
            format!(
                "{} / {}",
                metrics::capacity(snapshot.memory_used),
                metrics::capacity(snapshot.memory_total)
            )
        };
        let network = format!(
            "↓ {}   ↑ {}",
            metrics::transfer(sample.receive),
            metrics::transfer(sample.transmit)
        );
        let io = format!(
            "读 {}   写 {}",
            metrics::transfer(sample.disk_read),
            metrics::transfer(sample.disk_write)
        );
        let rpm_value = rpm(snapshot);
        let sensor = temperature(snapshot);
        let rows = [
            (
                Metric::Cpu,
                Cpu,
                "CPU 使用率",
                sensor.clone(),
                metrics::percentage(sample.cpu),
                colors.cpu,
                sample.cpu,
            ),
            (
                Metric::Gpu,
                Gpu,
                "GPU 使用率",
                "图形处理器".into(),
                metrics::percentage(sample.gpu),
                colors.gpu,
                sample.gpu,
            ),
            (
                Metric::Memory,
                MemoryStick,
                "内存占用",
                ram_capacity,
                metrics::percentage(sample.memory),
                colors.memory,
                sample.memory,
            ),
            (
                Metric::Network,
                Globe,
                "网络流量",
                network,
                format!("{} 接口", snapshot.interfaces.len()),
                colors.gpu,
                None,
            ),
            (
                Metric::Disk,
                HardDrive,
                "磁盘容量",
                disk.map_or_else(
                    || "—".into(),
                    |v| format!("{} 可用", metrics::capacity(v.available)),
                ),
                metrics::percentage(disk_ratio),
                colors.network,
                disk_ratio,
            ),
            (
                Metric::DiskIo,
                Activity,
                "磁盘读写",
                io,
                String::new(),
                colors.memory,
                None,
            ),
            (
                Metric::Temperature,
                Thermometer,
                "CPU 温度",
                "处理器传感器".into(),
                sensor,
                colors.cpu,
                snapshot.hardware.temperature,
            ),
            (
                Metric::Fan,
                Fan,
                "风扇转速",
                String::new(),
                rpm_value,
                colors.gpu,
                None,
            ),
        ];
        let mut rows = rows;
        rows.sort_by_key(|(metric, ..)| {
            preferences
                .metrics
                .iter()
                .position(|selected| selected.overview_group() == *metric)
                .unwrap_or(usize::MAX)
        });
        div().flex().flex_col().gap(px(5.)).children(rows.map(
            |(metric, icon, name, subtitle, value, color, ratio)| {
                let expanded = self.expanded == Some(metric);
                div()
                    .id(metric.abbreviation())
                    .rounded_lg()
                    .bg(theme.muted.opacity(0.55))
                    .border_1()
                    .border_color(if expanded {
                        color.opacity(0.35)
                    } else {
                        theme.border.opacity(0.45)
                    })
                    .child(
                        Button::new(SharedString::from(format!(
                            "quick-metric-{}",
                            metric.abbreviation()
                        )))
                        .accessibility_label(name)
                        .ghost()
                        .w_full()
                        .h(px(48.))
                        .child(
                            div()
                                .flex()
                                .w_full()
                                .items_center()
                                .gap_2()
                                .child(
                                    div()
                                        .flex_none()
                                        .flex()
                                        .items_center()
                                        .justify_center()
                                        .size(px(27.))
                                        .rounded_md()
                                        .bg(color.opacity(0.12))
                                        .child(Icon::new(icon).size(px(15.)).text_color(color)),
                                )
                                .child(
                                    div()
                                        .flex_1()
                                        .min_w_0()
                                        .flex()
                                        .flex_col()
                                        .items_start()
                                        .child(
                                            Label::new(name)
                                                .text_sm()
                                                .font_weight(FontWeight::MEDIUM),
                                        )
                                        .when(!subtitle.is_empty(), |label| {
                                            label.child(note(subtitle, theme).text_xs().truncate())
                                        }),
                                )
                                .when(!value.is_empty(), |row| {
                                    row.child(
                                        Label::new(value)
                                            .text_sm()
                                            .font_weight(FontWeight::SEMIBOLD),
                                    )
                                })
                                .when_some(ratio, |row, ratio| {
                                    row.child(div().w(px(32.)).child(meter(Some(ratio), color)))
                                })
                                .child(
                                    Icon::new(if expanded { ChevronDown } else { ChevronRight })
                                        .size(px(13.))
                                        .text_color(theme.muted_foreground),
                                ),
                        )
                        .on_click(cx.listener(move |this, _, _, cx| {
                            this.expanded = if this.expanded == Some(metric) {
                                None
                            } else {
                                Some(metric)
                            };
                            cx.notify();
                        })),
                    )
                    .when(expanded, |row| {
                        row.child(div().px_3().pb_2().child(self.details(metric, theme, cx)))
                    })
            },
        ))
    }

    fn details(&self, metric: Metric, theme: &Theme, cx: &Context<Self>) -> AnyElement {
        let snapshot = &self.snapshot;
        let colors = MonitorColors::new(theme);
        match metric.overview_group() {
            Metric::Memory => self.memory(theme).into_any_element(),
            Metric::Fan => {
                let actions = div()
                    .flex()
                    .flex_wrap()
                    .items_center()
                    .gap_2()
                    .child(
                        Button::new("auto-fan")
                            .label("系统自动")
                            .small()
                            .outline()
                            .disabled(self.store.preview || self.busy)
                            .on_click(cx.listener(|this, _, window, cx| {
                                this.execute(
                                    Operation::Fan(hardware::FanRequest::Automatic),
                                    window,
                                    cx,
                                )
                            })),
                    )
                    .child(
                        Button::new("curve-fan")
                            .label("温度曲线…")
                            .small()
                            .outline()
                            .disabled(self.store.preview || self.busy)
                            .on_click(cx.listener(|this, _, window, cx| {
                                let (start, end) = hardware::curve_settings(&this.store);
                                this.confirm(
                                    Operation::Fan(hardware::FanRequest::Curve { start, end }),
                                    format!("启用 {start}–{end} °C 温控曲线？"),
                                    "温控服务会在过热、读数异常或失联时恢复系统自动。",
                                    window,
                                    cx,
                                )
                            })),
                    )
                    .child(self.detail_link("风扇设置", "--fans", cx));
                div()
                    .flex()
                    .flex_col()
                    .gap_2()
                    .child(div().h(px(40.)).child(trend(
                        snapshot,
                        TrendRange::Recent,
                        "quick-fan",
                        "转速趋势",
                        |p| p.fan_rpm,
                        colors.gpu,
                        4200.,
                    )))
                    .child(actions)
                    .into_any_element()
            }
            Metric::Disk => div()
                .flex()
                .flex_col()
                .gap_1()
                .children(
                    snapshot
                        .volumes
                        .iter()
                        .enumerate()
                        .filter(|(_, disk)| {
                            disk.mount != std::path::Path::new("/")
                                || !snapshot.volumes.iter().any(|v| {
                                    v.mount == std::path::Path::new("/System/Volumes/Data")
                                })
                        })
                        .map(|(index, disk)| {
                            metric_row(
                                ("volume", index),
                                &disk.name,
                                format!(
                                    "{} 可用 / {}",
                                    metrics::capacity(disk.available),
                                    metrics::capacity(disk.capacity)
                                ),
                                theme,
                            )
                        }),
                )
                .child(self.detail_link("硬件与磁盘", "--hardware", cx))
                .into_any_element(),
            Metric::Network | Metric::DiskIo => {
                type Signal = fn(&Reading) -> Option<f64>;
                let (first, second): ((&str, Signal), (&str, Signal)) = if metric == Metric::Network
                {
                    (("下载", |p| p.receive), ("上传", |p| p.transmit))
                } else {
                    (("读取", |p| p.disk_read), ("写入", |p| p.disk_write))
                };
                let maximum = peak(snapshot, TrendRange::Recent, &[first.1, second.1]);
                div()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .child(
                        div()
                            .flex()
                            .gap_3()
                            .children([first, second].map(|(title, signal)| {
                                div()
                                    .id(title)
                                    .flex_1()
                                    .min_w_0()
                                    .flex()
                                    .flex_col()
                                    .gap_1()
                                    .child(note(title, theme).text_xs())
                                    .child(div().h(px(35.)).child(trend(
                                        snapshot,
                                        TrendRange::Recent,
                                        title,
                                        title,
                                        signal,
                                        colors.gpu,
                                        maximum,
                                    )))
                            })),
                    )
                    .when(metric == Metric::Network, |body| {
                        body.children(
                            snapshot
                                .interfaces
                                .iter()
                                .filter(|interface| !interface.addresses.is_empty())
                                .take(3)
                                .enumerate()
                                .map(|(index, interface)| {
                                    metric_row(
                                        ("interface", index),
                                        &interface.name,
                                        format!(
                                            "↓ {}  ↑ {}",
                                            metrics::transfer(interface.receive),
                                            metrics::transfer(interface.transmit)
                                        ),
                                        theme,
                                    )
                                }),
                        )
                    })
                    .child(self.detail_link("硬件与磁盘", "--hardware", cx))
                    .into_any_element()
            }
            Metric::Cpu | Metric::Gpu | Metric::Temperature => {
                let (label, signal, color): (_, fn(&Reading) -> Option<f64>, _) = match metric {
                    Metric::Cpu => ("CPU 近 5 分钟", |p| p.cpu, colors.cpu),
                    Metric::Gpu => ("GPU 近 5 分钟", |p| p.gpu, colors.gpu),
                    _ => ("温度近 5 分钟", |p| p.temperature, colors.cpu),
                };
                div()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .child(note(label, theme).text_xs())
                    .child(div().h(px(42.)).child(trend(
                        snapshot,
                        TrendRange::Recent,
                        label,
                        label,
                        signal,
                        color,
                        100.,
                    )))
                    .child(self.detail_link("硬件与磁盘", "--hardware", cx))
                    .into_any_element()
            }
            Metric::NetworkDown | Metric::NetworkUp | Metric::DiskRead | Metric::DiskWrite => {
                unreachable!("menu bar directions map to a grouped overview row")
            }
        }
    }

    fn detail_link(&self, label: &'static str, flag: &'static str, cx: &Context<Self>) -> Button {
        Button::new("quick-details")
            .label(label)
            .small()
            .ghost()
            .icon(assets::IconName::ArrowUpRight)
            .on_click(cx.listener(move |this, _, window, cx| this.open_page(flag, window, cx)))
    }

    fn memory(&self, theme: &Theme) -> impl IntoElement {
        let snapshot = &self.snapshot;
        let stats = snapshot.memory_details;
        let pair = |values: Option<(u64, u64)>| {
            values.map_or_else(
                || "—".into(),
                |(a, b)| format!("{} / {}", metrics::capacity(a), metrics::capacity(b)),
            )
        };
        panel_group(theme)
            .child(metric_row(
                "memory-used",
                "内存占用",
                if snapshot.memory_total == 0 {
                    "—".into()
                } else {
                    format!(
                        "{} / {}",
                        metrics::capacity(snapshot.memory_used),
                        metrics::capacity(snapshot.memory_total)
                    )
                },
                theme,
            ))
            .child(metric_row(
                "memory-pressure",
                "内存压力",
                stats.map_or("不可用", |s| s.pressure_text()).into(),
                theme,
            ))
            .child(metric_row(
                "memory-swap",
                "交换空间",
                swap_label(snapshot),
                theme,
            ))
            .child(metric_row(
                "memory-app",
                "应用与有线",
                pair(stats.map(|s| (s.app, s.wired))),
                theme,
            ))
            .child(metric_row(
                "memory-cache",
                "压缩与缓存",
                pair(stats.map(|s| (s.compressed, s.cached))),
                theme,
            ))
    }

    fn memory_tools(&self, theme: &Theme, cx: &Context<Self>) -> impl IntoElement {
        let snapshot = &self.snapshot;
        let limit = if self.all_apps {
            snapshot.processes.len()
        } else {
            3
        };
        panel_group(theme)
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .pt_2()
                    .child(
                        Label::new("应用内存排行")
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_sm(),
                    )
                    .when(snapshot.processes.len() > 3, |row| {
                        row.child(
                            Button::new("more-apps")
                                .label(if self.all_apps {
                                    "收起"
                                } else {
                                    "查看更多"
                                })
                                .small()
                                .ghost()
                                .on_click(cx.listener(|this, _, _, cx| {
                                    this.all_apps = !this.all_apps;
                                    cx.notify();
                                })),
                        )
                    }),
            )
            .when(snapshot.processes.is_empty(), |group| {
                group.child(note("正在读取应用内存", theme))
            })
            .children(
                snapshot
                    .processes
                    .iter()
                    .take(limit)
                    .enumerate()
                    .map(|(i, process)| {
                        let name = process.name.clone();
                        let path = process.path.clone();
                        div()
                            .id(("rank", i))
                            .flex()
                            .gap_2()
                            .items_center()
                            .py_1()
                            .child(
                                div()
                                    .flex_1()
                                    .min_w_0()
                                    .child(Label::new(name.clone()).text_sm().truncate()),
                            )
                            .child(note(metrics::capacity(process.memory), theme))
                            .when(system::can_quit_application(&path), |row| {
                                row.child(
                                    Button::new(("quit-app", i))
                                        .label("退出")
                                        .small()
                                        .ghost()
                                        .disabled(self.store.preview || self.busy)
                                        .on_click(cx.listener(move |this, _, window, cx| {
                                            this.confirm(
                                                Operation::QuitApplication(path.clone()),
                                                format!("退出 {name}？"),
                                                "应用会按自己的流程处理未保存的内容。",
                                                window,
                                                cx,
                                            );
                                        })),
                                )
                            })
                    }),
            )
            .child(
                Button::new("reclaim")
                    .label(if self.busy {
                        "正在整理…"
                    } else {
                        "整理内存"
                    })
                    .small()
                    .outline()
                    .disabled(self.store.preview || self.busy)
                    .on_click(cx.listener(|this, _, window, cx| {
                        this.execute(Operation::Reclaim, window, cx)
                    })),
            )
    }

    fn tools(&self, theme: &Theme, cx: &Context<Self>) -> impl IntoElement {
        let shortcuts = panel_group(theme)
            .child(
                Label::new("剪贴板与文件")
                    .text_sm()
                    .font_weight(FontWeight::SEMIBOLD),
            )
            .children(
                [
                    ("status", "复制本机状态"),
                    ("plain", "剪贴板转为纯文本"),
                    ("trim", "去除文本首尾空白"),
                ]
                .map(|(id, title)| {
                    Button::new(id)
                        .label(title)
                        .small()
                        .ghost()
                        .on_click(cx.listener(move |this, _, _, cx| this.copy_tool(id, cx)))
                }),
            )
            .child(
                Button::new("downloads")
                    .label("打开下载文件夹")
                    .small()
                    .ghost()
                    .on_click(cx.listener(|this, _, window, cx| {
                        match system::open_folder(&this.store.home.join("Downloads")) {
                            Ok(()) if !this.pinned => window.remove_window(),
                            Ok(()) => {}
                            Err(error) => this.report(Err(error), cx),
                        }
                    })),
            )
            .children(
                [
                    ("--archives", "压缩与解压"),
                    ("--development", "开发环境与版本更新"),
                    ("--cleanup", "垃圾扫描与清理"),
                ]
                .map(|(flag, title)| {
                    Button::new(flag).label(title).small().ghost().on_click(
                        cx.listener(move |this, _, window, cx| this.open_page(flag, window, cx)),
                    )
                }),
            );
        div()
            .flex()
            .flex_col()
            .gap_2()
            .child(shortcuts)
            .child(self.memory_tools(theme, cx))
    }

    fn select(&mut self, tab: Tab, cx: &mut Context<Self>) {
        self.tab = tab;
        self.rank.store(tab == Tab::Tools, Ordering::Relaxed);
        self.message = None;
        cx.notify();
    }
}

impl Render for QuickPanel {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let theme = cx.theme();
        let state = if self.paused {
            "采样暂停"
        } else if self
            .snapshot
            .history
            .back()
            .is_some_and(|point| point.cpu.is_some())
        {
            "实时"
        } else {
            "正在读取"
        };
        let body = match self.tab {
            Tab::Overview => self.overview(theme, cx).into_any_element(),
            Tab::Tools => self.tools(theme, cx).into_any_element(),
        };
        let content_id = match self.tab {
            Tab::Overview => "quick-overview",
            Tab::Tools => "quick-tools",
        };
        div()
            .id("quick-panel")
            .track_focus(&self.focus)
            .size_full()
            .flex()
            .flex_col()
            .bg(theme.background)
            .text_color(theme.foreground)
            .overflow_hidden()
            .on_action(|_: &Close, window, _| window.remove_window())
            .capture_key_down(cx.listener(|this, event: &KeyDownEvent, window, cx| {
                if event.keystroke.key == "escape" && !event.is_held && !this.confirming {
                    cx.stop_propagation();
                    if this.options {
                        this.options = false;
                        cx.notify();
                    } else {
                        window.remove_window();
                    }
                }
            }))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .px_4()
                    .py_2()
                    .child(
                        div()
                            .flex_1()
                            .flex()
                            .flex_col()
                            .child(Label::new("快速面板").font_weight(FontWeight::SEMIBOLD))
                            .child(
                                div()
                                    .flex()
                                    .items_center()
                                    .gap_1()
                                    .child(div().size(px(5.)).rounded_full().bg(if self.paused {
                                        theme.muted_foreground
                                    } else {
                                        panel_accent(theme)
                                    }))
                                    .child(note(state, theme)),
                            ),
                    )
                    .child(
                        Button::new("pin")
                            .label(if self.pinned {
                                "取消固定"
                            } else {
                                "固定"
                            })
                            .ghost()
                            .small()
                            .on_click(cx.listener(|this, _, _, cx| {
                                this.pinned = !this.pinned;
                                cx.notify();
                            })),
                    )
                    .child(
                        Button::new("panel-menu")
                            .icon(assets::IconName::Settings2)
                            .tooltip("设置与退出")
                            .ghost()
                            .small()
                            .on_click(cx.listener(|this, _, _, cx| {
                                this.options = !this.options;
                                cx.notify();
                            })),
                    )
                    .child(
                        Button::new("close")
                            .icon(assets::IconName::X)
                            .ghost()
                            .small()
                            .tooltip("关闭快速面板")
                            .on_click(|_, window, _| window.remove_window()),
                    ),
            )
            .when(self.options, |panel| {
                panel.child(
                    div()
                        .id("panel-options")
                        .flex()
                        .flex_wrap()
                        .gap_1()
                        .px_4()
                        .pb_2()
                        .child(
                            Button::new("panel-settings")
                                .label("状态栏设置…")
                                .small()
                                .ghost()
                                .on_click(cx.listener(|this, _, window, cx| {
                                    this.open_page("--settings", window, cx)
                                })),
                        )
                        .child(
                            Button::new("panel-pause")
                                .label(if self.paused {
                                    "恢复指标采样"
                                } else {
                                    "暂停指标采样"
                                })
                                .small()
                                .ghost()
                                .on_click(cx.listener(|this, _, _, cx| this.change_pause(cx))),
                        )
                        .child(
                            Button::new("quit-all")
                                .label("彻底退出")
                                .small()
                                .ghost()
                                .disabled(self.store.preview)
                                .on_click(cx.listener(
                                    |this, _, window, cx| match monitor_link::quit(&this.store) {
                                        Ok(()) => {
                                            system::quit_main_windows();
                                            window.remove_window();
                                        }
                                        Err(error) => this.report(Err(error), cx),
                                    },
                                )),
                        ),
                )
            })
            .child(
                div().px_4().pb_2().child(
                    div()
                        .flex()
                        .gap_1()
                        .p_1()
                        .rounded_lg()
                        .bg(theme.muted)
                        .children([Tab::Overview, Tab::Tools].map(|tab| {
                            let button = Button::new(tab.title())
                                .label(tab.title())
                                .small()
                                .flex_1()
                                .on_click(cx.listener(move |this, _, _, cx| this.select(tab, cx)));
                            if tab == self.tab {
                                button.outline()
                            } else {
                                button.ghost()
                            }
                        })),
                ),
            )
            .when_some(self.message.as_ref(), |panel, message| {
                panel.child(
                    div()
                        .id("quick-result")
                        .px_4()
                        .py_1()
                        .child(note(message.clone(), theme)),
                )
            })
            .child(
                div()
                    .id(content_id)
                    .flex_1()
                    .min_h_0()
                    .overflow_y_scroll()
                    .px_4()
                    .pb_2()
                    .child(body),
            )
            .child(
                div()
                    .border_t_1()
                    .border_color(theme.border)
                    .px_4()
                    .py_2()
                    .child(
                        Button::new("open-overview")
                            .label("打开主窗口")
                            .ghost()
                            .small()
                            .w_full()
                            .icon(assets::IconName::ArrowUpRight)
                            .on_click(cx.listener(|this, _, window, cx| {
                                this.open_page("--overview", window, cx)
                            })),
                    ),
            )
    }
}

fn panel_accent(theme: &Theme) -> Hsla {
    rgb(if theme.is_dark() { 0x77ddca } else { 0x08756a }).into()
}

fn panel_group(theme: &Theme) -> Div {
    div()
        .flex()
        .flex_col()
        .gap_1()
        .rounded_lg()
        .border_1()
        .border_color(theme.border)
        .px_3()
        .py_2()
}

fn metric_row(
    id: impl Into<ElementId>,
    title: &str,
    value: String,
    theme: &Theme,
) -> Stateful<Div> {
    div()
        .id(id)
        .flex()
        .items_center()
        .gap_3()
        .justify_between()
        .border_b_1()
        .border_color(theme.border)
        .py_1()
        .child(
            div()
                .flex_1()
                .min_w_0()
                .child(Label::new(title.to_owned()).text_sm().truncate()),
        )
        .child(Label::new(value).text_sm().font_weight(FontWeight::MEDIUM))
}

fn temperature(snapshot: &Snapshot) -> String {
    snapshot
        .hardware
        .temperature
        .map_or_else(|| "—".into(), |value| format!("{value:.0} °C"))
}

fn rpm(snapshot: &Snapshot) -> String {
    if snapshot.hardware.fans.is_empty() {
        "—".into()
    } else {
        snapshot
            .hardware
            .fans
            .iter()
            .map(|rpm| format!("{rpm:.0}"))
            .collect::<Vec<_>>()
            .join(" / ")
            + " RPM"
    }
}
