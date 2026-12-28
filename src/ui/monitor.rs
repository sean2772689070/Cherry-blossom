use std::sync::{Arc, Mutex};

use gpui_kit::component::{
    ActiveTheme, Theme,
    button::{Button, ButtonVariants},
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
    quick: bool,
    pinned: bool,
    acquired_focus: bool,
    collector: Arc<Mutex<Option<Collector>>>,
    snapshot: Snapshot,
    sampling: Option<Task<()>>,
    ranking: Entity<TableState<Ranking>>,
    _visibility: Subscription,
}

impl Monitor {
    pub fn new(page: Page, quick: bool, window: &mut Window, cx: &mut Context<Self>) -> Self {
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
        if quick {
            cx.observe_window_activation(window, |view, window, _| {
                if window.is_window_active() {
                    view.acquired_focus = true;
                } else if view.acquired_focus && !view.pinned {
                    window.remove_window();
                }
            })
            .detach();
        }
        let mut state = Self {
            page,
            quick,
            pinned: false,
            acquired_focus: window.is_window_active(),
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
        if !visible || !self.page.monitors() || self.page == Page::Fans {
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

    fn overview(&self, window: &Window, theme: &Theme) -> impl IntoElement {
        let sample = self.snapshot.history.back().copied().unwrap_or_default();
        let accent = petal(theme);
        let cool = rgb(if theme.is_dark() { 0x86b7f3 } else { 0x275b9a }).into();
        let mint = rgb(if theme.is_dark() { 0x69d7c8 } else { 0x187366 }).into();
        let up = rgb(if theme.is_dark() { 0xe7b375 } else { 0x986024 }).into();
        let peak = self.snapshot.history.iter().fold(1024_f64, |peak, point| {
            peak.max(point.receive.unwrap_or_default())
                .max(point.transmit.unwrap_or_default())
        });
        let cpu = metrics::percentage(sample.cpu);
        let memory = metrics::percentage(sample.memory);
        let ram = if self.snapshot.memory_total == 0 {
            "正在读取容量".into()
        } else {
            format!(
                "{} / {}",
                metrics::capacity(self.snapshot.memory_used),
                metrics::capacity(self.snapshot.memory_total)
            )
        };
        let chart = |id, title, value, color, maximum| {
            chart(&self.snapshot, id, title, value, color, maximum)
        };

        let processor = metric_tile("cpu", "处理器", cpu, "系统 CPU 使用率", accent, theme).child(
            div().h_24().child(chart(
                "cpu-history",
                "处理器趋势",
                |sample: &Reading| sample.cpu,
                accent,
                100.,
            )),
        );
        let memory = metric_tile("memory", "内存", memory, &ram, cool, theme).child(
            div().h_24().child(chart(
                "memory-history",
                "内存趋势",
                |sample| sample.memory,
                cool,
                100.,
            )),
        );
        let network = tile(theme)
            .id("network-tile")
            .flex_1()
            .min_w_0()
            .child(note("网络吞吐", theme))
            .child(rate("下载", sample.receive, mint, theme))
            .child(div().h_10().child(chart(
                "rx-history",
                "网络下载趋势",
                |sample| sample.receive,
                mint,
                peak,
            )))
            .child(rate("上传", sample.transmit, up, theme))
            .child(div().h_10().child(chart(
                "tx-history",
                "网络上传趋势",
                |sample| sample.transmit,
                up,
                peak,
            )));

        let wide = !self.quick && window.viewport_size().width >= px(1000.);
        let meters = div().flex().gap_3().child(processor).child(memory);
        let stack = div().flex().flex_col().gap_3().flex_shrink_0();
        if wide {
            stack.child(meters.child(network))
        } else {
            stack.child(meters).child(network)
        }
    }

    fn hardware(&self, theme: &Theme) -> impl IntoElement {
        let hardware = &self.snapshot.hardware;
        let rows = hardware.fans.iter().enumerate().map(|(index, rpm)| {
            detail(
                &format!("风扇 {}", index + 1),
                &format!("{rpm:.0} RPM"),
                theme,
            )
        });
        div()
            .id("hardware")
            .size_full()
            .flex()
            .flex_col()
            .gap_3()
            .overflow_y_scroll()
            .child(
                tile(theme)
                    .child(Label::new("图形与温度").font_weight(FontWeight::SEMIBOLD))
                    .child(detail("GPU", &metrics::percentage(hardware.gpu), theme))
                    .child(detail(
                        "CPU 温度",
                        &hardware
                            .temperature
                            .map_or_else(|| "不可用".into(), |value| format!("{value:.1} °C")),
                        theme,
                    ))
                    .when(hardware.fans.is_empty(), |this| {
                        this.child(note("当前设备没有可读的风扇转速", theme))
                    })
                    .children(rows),
            )
            .child(
                tile(theme)
                    .child(Label::new("处理器核心").font_weight(FontWeight::SEMIBOLD))
                    .children(
                        self.snapshot
                            .cores
                            .iter()
                            .enumerate()
                            .map(|(index, usage)| {
                                detail(
                                    &format!("核心 {}", index + 1),
                                    &format!("{usage:.1}%"),
                                    theme,
                                )
                            }),
                    ),
            )
            .child(
                tile(theme)
                    .child(Label::new("本机卷").font_weight(FontWeight::SEMIBOLD))
                    .children(self.snapshot.volumes.iter().map(|volume| {
                        detail(
                            &format!("{} · {}", volume.name, volume.mount.display()),
                            &format!(
                                "{} 可用 / {}",
                                metrics::capacity(volume.available),
                                metrics::capacity(volume.capacity)
                            ),
                            theme,
                        )
                    })),
            )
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
            .child(section_title(if self.quick {
                "快速监控"
            } else {
                self.page.name()
            }))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_3()
                    .child(note(
                        if ready {
                            "每秒更新"
                        } else {
                            "正在建立采样基线…"
                        },
                        theme,
                    ))
                    .when(self.quick, |this| {
                        this.child(
                            Button::new("close-panel")
                                .ghost()
                                .icon(assets::IconName::X)
                                .on_click(|_, window, _| window.remove_window()),
                        )
                    }),
            );
        let tabs = || {
            div()
                .flex()
                .items_center()
                .gap_2()
                .children(
                    [Page::Overview, Page::Processes, Page::Hardware].map(|page| {
                        let button =
                            Button::new(page.name())
                                .label(page.name())
                                .on_click(cx.listener(move |this, _, window, cx| {
                                    this.navigate(page, window, cx)
                                }));
                        if self.page == page {
                            button.primary()
                        } else {
                            button.ghost()
                        }
                    }),
                )
                .child(
                    Button::new("pin-panel")
                        .label(if self.pinned {
                            "取消固定"
                        } else {
                            "固定面板"
                        })
                        .ghost()
                        .on_click(cx.listener(|this, _, _, cx| {
                            this.pinned = !this.pinned;
                            cx.notify();
                        })),
                )
        };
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
            .child(header)
            .when(self.quick, |content| content.child(tabs()));
        content = match self.page {
            Page::Hardware => content.child(div().flex_1().min_h_0().child(self.hardware(theme))),
            Page::Processes => content.child(div().flex_1().min_h_0().child(ranking())),
            _ if self.quick => content.child(self.overview(window, theme)),
            _ => content.child(self.overview(window, theme)).child(
                div()
                    .flex_1()
                    .min_h_0()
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
                            .child(Label::new("应用内存排行").font_weight(FontWeight::MEDIUM))
                            .child(note(
                                format!("{} 个应用", self.ranking.read(cx).delegate().0.len()),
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
        };
        content
    }
}

fn tile(theme: &Theme) -> Div {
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

fn metric_tile(
    id: &'static str,
    title: &'static str,
    value: String,
    context: &str,
    color: Hsla,
    theme: &Theme,
) -> Stateful<Div> {
    tile(theme)
        .id(id)
        .flex_1()
        .min_w_0()
        .child(note(title, theme))
        .child(
            Label::new(value)
                .text_3xl()
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(color),
        )
        .child(note(context.to_owned(), theme))
}

fn detail(title: &str, value: &str, theme: &Theme) -> Div {
    div()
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

fn chart(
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
