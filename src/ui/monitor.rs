use std::sync::{Arc, Mutex};

use gpui_kit::component::{
    ActiveTheme, Theme,
    chart::LineChart,
    label::Label,
    table::{Column, DataTable, TableDelegate, TableState},
};
use gpui_kit::prelude::FluentBuilder as _;
use gpui_kit::*;

use super::{Page, REFRESH_INTERVAL, note, petal, section_title};
use crate::metrics::{self, Collector, ProcessGroup, Reading, Snapshot};

pub struct Monitor {
    page: Page,
    collector: Arc<Mutex<Option<Collector>>>,
    snapshot: Snapshot,
    sampling: Option<Task<()>>,
    ranking: Entity<TableState<Ranking>>,
    _visibility: Subscription,
}

impl Monitor {
    pub fn new(page: Page, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let ranking = cx.new(|cx| {
            TableState::new(Ranking::default(), window, cx)
                .col_movable(false)
                .col_resizable(false)
                .row_selectable(false)
                .col_selectable(false)
        });
        let visibility = cx.observe_window_visibility(window, |view, visibility, window, cx| {
            view.schedule(visibility.is_visible(), window, cx);
        });
        let mut state = Self {
            page,
            collector: Arc::new(Mutex::new(Collector::new().ok())),
            snapshot: Snapshot::default(),
            ranking,
            sampling: None,
            _visibility: visibility,
        };
        state.schedule(window.visibility().is_visible(), window, cx);
        state
    }

    pub fn navigate(&mut self, page: Page, window: &mut Window, cx: &mut Context<Self>) {
        let resume = self.page.monitors() != page.monitors();
        self.page = page;
        if resume {
            self.schedule(window.visibility().is_visible(), window, cx);
        }
        cx.notify();
    }

    fn schedule(&mut self, visible: bool, window: &Window, cx: &Context<Self>) {
        if !visible || !self.page.monitors() {
            self.sampling.take();
            return;
        }
        if self.sampling.is_some() {
            return;
        }

        let collector = self.collector.clone();
        let executor = cx.background_executor().clone();
        self.sampling = Some(cx.spawn_in(window, async move |view, cx| {
            let mut resumed = true;
            loop {
                let collector = collector.clone();
                let snapshot = executor
                    .spawn(async move {
                        let mut source = collector.lock().expect("采样线程异常退出");
                        let Some(collector) = source.as_mut() else {
                            return Snapshot::default();
                        };
                        if resumed {
                            collector.reset();
                        }
                        collector.poll(true, true).clone()
                    })
                    .await;
                resumed = false;
                let updated = cx.update(|_, cx| {
                    view.update(cx, |this, cx| {
                        this.receive(snapshot, cx);
                    })
                });
                if !matches!(updated, Ok(Ok(()))) {
                    break;
                }
                executor.timer(REFRESH_INTERVAL).await;
            }
        }));
    }

    fn receive(&mut self, mut snapshot: Snapshot, cx: &mut Context<Self>) {
        let processes = std::mem::take(&mut snapshot.processes);
        self.ranking.update(cx, |table, cx| {
            let first_update = table.delegate().0.is_empty() && !processes.is_empty();
            table.delegate_mut().0 = processes;
            table.refresh(cx);
            if first_update {
                table.scroll_to_row(0, cx);
            }
        });
        self.snapshot = snapshot;
        cx.notify();
    }

    fn overview(&self, theme: &Theme) -> impl IntoElement {
        let snapshot = &self.snapshot;
        let sample = snapshot.history.back().copied().unwrap_or_default();
        let colors = MonitorColors::new(theme);
        let memory_caption = snapshot
            .memory_details
            .map(|details| format!("压力 {}", details.pressure_text()))
            .unwrap_or_else(|| "内存占用".into());
        let signals = [
            (
                "cpu",
                "处理器",
                sample.cpu,
                "CPU 使用率".to_owned(),
                colors.cpu,
                (|p: &Reading| p.cpu) as Signal,
            ),
            (
                "gpu",
                "图形",
                sample.gpu,
                "GPU 使用率".to_owned(),
                colors.gpu,
                (|p: &Reading| p.gpu) as Signal,
            ),
            (
                "memory",
                "内存",
                sample.memory,
                memory_caption,
                colors.memory,
                (|p: &Reading| p.memory) as Signal,
            ),
        ];
        let summary = panel(theme)
            .gap_3()
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .gap_2()
                    .child(Label::new("系统负载").font_weight(FontWeight::SEMIBOLD))
                    .child(note("最近 90 次采样", theme)),
            )
            .child(div().flex().gap_3().children(signals.map(
                |(id, name, value, caption, color, history)| {
                    div()
                        .id(id)
                        .flex_1()
                        .min_w_0()
                        .flex()
                        .flex_col()
                        .gap_1()
                        .p_2()
                        .rounded_md()
                        .bg(color.opacity(0.08))
                        .child(note(name, theme))
                        .child(
                            Label::new(metrics::percentage(value))
                                .text_2xl()
                                .font_weight(FontWeight::SEMIBOLD),
                        )
                        .child(
                            div()
                                .h(px(40.))
                                .child(chart(snapshot, id, name, history, color, 100.)),
                        )
                        .child(note(caption, theme))
                },
            )));
        let network = panel(theme)
            .child(Label::new("网络吞吐").font_weight(FontWeight::SEMIBOLD))
            .child(
                div().flex().gap_4().children(
                    [
                        (
                            "rx-history",
                            "下载",
                            sample.receive,
                            (|p: &Reading| p.receive) as Signal,
                            colors.network,
                        ),
                        (
                            "tx-history",
                            "上传",
                            sample.transmit,
                            (|p: &Reading| p.transmit) as Signal,
                            colors.gpu,
                        ),
                    ]
                    .map(|(id, title, value, history, color)| {
                        div()
                            .id(title)
                            .flex_1()
                            .min_w_0()
                            .child(rate(title, value, color, theme))
                            .child(div().h(px(32.)).child(chart(
                                snapshot,
                                id,
                                title,
                                history,
                                color,
                                snapshot.network_peak(),
                            )))
                    }),
                ),
            );
        let swap = swap_label(snapshot);
        let ram = if snapshot.memory_total == 0 {
            "—".into()
        } else {
            format!(
                "{} / {}",
                metrics::capacity(snapshot.memory_used),
                metrics::capacity(snapshot.memory_total)
            )
        };
        let disk = snapshot
            .system_volume()
            .map_or_else(|| "—".into(), |disk| metrics::capacity(disk.available));
        let summary_strip = div().flex().gap_4().px_2().py_1().children(
            [("内存用量", ram), ("交换空间", swap), ("内置盘可用", disk)].map(|(title, value)| {
                div()
                    .id(title)
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .child(note(title, theme))
                    .child(
                        Label::new(value)
                            .font_weight(FontWeight::MEDIUM)
                            .text_sm()
                            .truncate(),
                    )
            }),
        );
        div()
            .flex()
            .flex_col()
            .gap_3()
            .child(summary)
            .child(network)
            .child(summary_strip)
    }

    fn hardware(&self, window: &Window, theme: &Theme) -> impl IntoElement {
        let snapshot = &self.snapshot;
        let hardware = &snapshot.hardware;
        let wide = window.viewport_size().width >= px(1080.);
        let colors = MonitorColors::new(theme);
        let thermal = panel(theme)
            .flex_1()
            .min_w_0()
            .child(Label::new("散热与图形").font_weight(FontWeight::SEMIBOLD))
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .gap_2()
                    .child(
                        Label::new(
                            hardware
                                .temperature
                                .map_or_else(|| "—".into(), |value| format!("{value:.1} °C")),
                        )
                        .text_2xl()
                        .font_weight(FontWeight::SEMIBOLD),
                    )
                    .child(note("CPU 温度", theme)),
            )
            .child(div().h(px(55.)).child(chart(
                snapshot,
                "temperature",
                "CPU 温度趋势",
                |p| p.temperature,
                colors.cpu,
                100.,
            )))
            .child(detail(
                "GPU 使用率",
                &metrics::percentage(hardware.gpu),
                theme,
            ))
            .when(hardware.fans.is_empty(), |this| {
                this.child(note("当前没有可读的风扇转速", theme))
            })
            .children(hardware.fans.iter().enumerate().map(|(index, rpm)| {
                detail(
                    &format!("风扇 {}", index + 1),
                    &format!("{rpm:.0} RPM"),
                    theme,
                )
            }));
        let cores =
            panel(theme)
                .flex_1()
                .min_w_0()
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_between()
                        .gap_2()
                        .child(Label::new("逐核负载").font_weight(FontWeight::SEMIBOLD))
                        .when(!snapshot.cores.is_empty(), |row| {
                            row.child(note(format!("{} 核", snapshot.cores.len()), theme))
                        }),
                )
                .when(snapshot.cores.is_empty(), |section| {
                    section.child(note("正在读取处理器核心", theme))
                })
                .children(snapshot.cores.chunks(2).enumerate().map(|(row, cores)| {
                    div().id(("core-row", row)).flex().gap_3().children(
                        cores.iter().enumerate().map(|(column, usage)| {
                            let index = row * 2 + column + 1;
                            div()
                                .id(("cpu-core", index))
                                .flex_1()
                                .min_w_0()
                                .flex()
                                .flex_col()
                                .gap_1()
                                .child(
                                    div()
                                        .flex()
                                        .items_center()
                                        .justify_between()
                                        .child(note(format!("核心 {index}"), theme))
                                        .child(Label::new(format!("{usage:.0}%")).text_sm()),
                                )
                                .child(meter(Some(f64::from(*usage)), colors.cpu))
                        }),
                    )
                }));
        let storage = panel(theme)
            .child(Label::new("磁盘容量").font_weight(FontWeight::SEMIBOLD))
            .when(snapshot.volumes.is_empty(), |section| {
                section.child(note("正在读取挂载卷", theme))
            })
            .children(snapshot.volumes.iter().map(|volume| {
                div()
                    .id(SharedString::from(volume.mount.display().to_string()))
                    .flex()
                    .flex_col()
                    .gap_1()
                    .border_t_1()
                    .border_color(theme.border)
                    .py_2()
                    .child(
                        div()
                            .flex()
                            .justify_between()
                            .gap_2()
                            .child(Label::new(volume.name.clone()).font_weight(FontWeight::MEDIUM))
                            .child(note(
                                format!(
                                    "{} 可用 / {}",
                                    metrics::capacity(volume.available),
                                    metrics::capacity(volume.capacity)
                                ),
                                theme,
                            )),
                    )
                    .child(note(
                        match volume.filesystem.as_str() {
                            "" => volume.mount.display().to_string(),
                            filesystem => format!("{} · {filesystem}", volume.mount.display()),
                        },
                        theme,
                    ))
                    .child(meter(volume.used_ratio(), colors.memory))
            }));
        div()
            .id("hardware")
            .size_full()
            .flex()
            .flex_col()
            .gap_3()
            .overflow_y_scroll()
            .child(
                div()
                    .flex()
                    .gap_3()
                    .when(!wide, |row| row.flex_col())
                    .child(thermal)
                    .child(cores),
            )
            .child(storage)
    }
}

impl Render for Monitor {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let theme = cx.theme();
        let ready = self.snapshot.history.len() > 1;
        let header = div()
            .flex()
            .items_center()
            .justify_between()
            .gap_3()
            .flex_shrink_0()
            .child(section_title(self.page.name()))
            .child(note(
                if ready {
                    "每秒更新"
                } else {
                    "正在建立采样基线…"
                },
                theme,
            ));
        let ranking = || {
            DataTable::new(&self.ranking)
                .accessibility_label("按内存使用排序的应用进程")
                .stripe(true)
                .bordered(false)
                .scrollbar_visible(true, false)
        };
        let mut content = div()
            .size_full()
            .flex()
            .flex_col()
            .min_h_0()
            .gap_4()
            .p_5()
            .child(header);
        content = match self.page {
            Page::Hardware => {
                content.child(div().flex_1().min_h_0().child(self.hardware(window, theme)))
            }
            Page::Processes => content.child(div().flex_1().min_h_0().child(ranking())),
            _ => content.child(
                div()
                    .id("overview-content")
                    .flex_1()
                    .min_h_0()
                    .overflow_y_scroll()
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap_3()
                            .child(self.overview(theme))
                            .child(
                                div()
                                    .h(px(335.))
                                    .flex_shrink_0()
                                    .flex()
                                    .flex_col()
                                    .overflow_hidden()
                                    .rounded_lg()
                                    .border_1()
                                    .border_color(theme.border)
                                    .child(
                                        div()
                                            .flex()
                                            .items_center()
                                            .justify_between()
                                            .flex_shrink_0()
                                            .px_4()
                                            .py_2()
                                            .child(
                                                Label::new("应用内存排行")
                                                    .font_weight(FontWeight::MEDIUM),
                                            )
                                            .child(note(
                                                format!(
                                                    "{} 个应用",
                                                    self.ranking.read(cx).delegate().0.len()
                                                ),
                                                theme,
                                            )),
                                    )
                                    .child(
                                        div()
                                            .flex_1()
                                            .min_h_0()
                                            .border_t_1()
                                            .border_color(theme.border)
                                            .child(ranking()),
                                    ),
                            ),
                    ),
            ),
        };
        content
    }
}

pub(super) fn panel(theme: &Theme) -> Div {
    div()
        .flex()
        .flex_col()
        .gap_2()
        .p_4()
        .rounded_lg()
        .border_1()
        .border_color(theme.border)
        .bg(theme.popover)
}

type Signal = fn(&Reading) -> Option<f64>;

pub(super) struct MonitorColors {
    pub cpu: Hsla,
    pub gpu: Hsla,
    pub memory: Hsla,
    pub network: Hsla,
}

impl MonitorColors {
    pub fn new(theme: &Theme) -> Self {
        let color = |light, dark| rgb(if theme.is_dark() { dark } else { light }).into();
        Self {
            cpu: petal(theme),
            gpu: color(0x315e9c, 0x9bbcff),
            memory: color(0x127a65, 0x73d8bd),
            network: color(0x886020, 0xeac182),
        }
    }
}

pub(super) fn swap_label(snapshot: &Snapshot) -> String {
    if snapshot.memory_total == 0 {
        "—".into()
    } else if snapshot.swap_total == 0 {
        "未分配".into()
    } else {
        format!(
            "{} / {}",
            metrics::capacity(snapshot.swap_used),
            metrics::capacity(snapshot.swap_total)
        )
    }
}

pub(super) fn meter(percent: Option<f64>, color: Hsla) -> Div {
    div()
        .w_full()
        .h(px(4.))
        .rounded_full()
        .bg(color.opacity(0.16))
        .child(div().h_full().rounded_full().bg(color).w(relative(
            (percent.unwrap_or_default() / 100.).clamp(0., 1.) as f32,
        )))
}

fn detail(title: &str, value: &str, theme: &Theme) -> Stateful<Div> {
    div()
        .id(SharedString::from(title.to_owned()))
        .flex()
        .items_center()
        .justify_between()
        .gap_3()
        .border_t_1()
        .border_color(theme.border)
        .py_2()
        .child(Label::new(title.to_owned()).text_sm())
        .child(note(value.to_owned(), theme))
}

fn rate(label: &'static str, number: Option<f64>, color: Hsla, theme: &Theme) -> Div {
    div()
        .flex()
        .justify_between()
        .gap_2()
        .child(note(label, theme))
        .child(
            Label::new(metrics::transfer(number))
                .text_sm()
                .text_color(color),
        )
}

pub(super) fn chart(
    snapshot: &Snapshot,
    id: &'static str,
    label: &'static str,
    y: fn(&Reading) -> Option<f64>,
    color: Hsla,
    maximum: f64,
) -> impl IntoElement {
    LineChart::new(
        snapshot
            .history
            .iter()
            .enumerate()
            .filter_map(move |(point, sample)| {
                y(sample).map(|value| (SharedString::from(point.to_string()), value))
            }),
    )
    .id(id)
    .accessibility_label(label)
    .x(|point| point.0.clone())
    .y(|point| point.1)
    .stroke(color)
    .y_domain(0., maximum)
    .x_axis(false)
    .linear()
    .grid_columns(6)
    .y_padding(2., 2.)
    .appear(false)
    .interactive(false)
}

#[derive(Default)]
struct Ranking(Vec<ProcessGroup>);

impl Ranking {
    fn text(&self, row: usize, column: usize) -> SharedString {
        let row = &self.0[row];
        match column {
            0 => row.name.clone(),
            1 => row.count.to_string(),
            2 => format!("{:.1}%", row.cpu),
            3 => metrics::capacity(row.memory),
            _ => unreachable!(),
        }
        .into()
    }
}

impl TableDelegate for Ranking {
    fn columns_count(&self, _: &App) -> usize {
        4
    }
    fn rows_count(&self, _: &App) -> usize {
        self.0.len()
    }
    fn column(&self, column: usize, _: &App) -> Column {
        match column {
            0 => Column::new("app", "应用").width(px(180.)),
            1 => Column::new("count", "进程").width(px(55.)).text_right(),
            2 => Column::new("cpu", "CPU").width(px(75.)).text_right(),
            3 => Column::new("rss", "内存占用").width(px(95.)).text_right(),
            _ => unreachable!(),
        }
    }
    fn fill_column(&self, column: usize, _: &App) -> bool {
        column == 0
    }
    fn cell_label(&self, row: usize, column: usize, _: &App) -> Option<SharedString> {
        Some(self.text(row, column))
    }
    fn render_td(
        &mut self,
        row: usize,
        column: usize,
        _: &mut Window,
        _: &mut Context<TableState<Self>>,
    ) -> impl IntoElement {
        div().truncate().child(self.text(row, column))
    }
    fn render_th(
        &mut self,
        column: usize,
        _: &mut Window,
        cx: &mut Context<TableState<Self>>,
    ) -> impl IntoElement {
        note(self.column(column, cx).name, cx.theme()).w_full()
    }
}
