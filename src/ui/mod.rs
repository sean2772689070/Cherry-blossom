mod fans;
mod monitor;
mod mouse;
mod quick;
mod work;

use std::time::Duration;

use gpui_kit::component::{
    ActiveTheme, Icon, Theme,
    label::Label,
    sidebar::{Sidebar, SidebarGroup, SidebarHeader, SidebarMenu, SidebarMenuItem},
};
use gpui_kit::prelude::FluentBuilder as _;
use gpui_kit::*;

use crate::store::Store;
use monitor::Monitor;
use work::Workspace;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Page {
    Overview,
    Processes,
    Hardware,
    Storage,
    Files,
    Cleanup,
    Apps,
    History,
    Privacy,
    Startup,
    Development,
    Archives,
    Finder,
    Mouse,
    Fans,
    Settings,
}

impl Page {
    pub const GROUPS: [(&'static str, &'static [Self]); 3] = [
        ("监控", &[Self::Overview, Self::Processes, Self::Hardware]),
        (
            "维护",
            &[
                Self::Storage,
                Self::Files,
                Self::Cleanup,
                Self::Apps,
                Self::History,
                Self::Privacy,
                Self::Startup,
            ],
        ),
        (
            "工具",
            &[
                Self::Development,
                Self::Archives,
                Self::Finder,
                Self::Mouse,
                Self::Fans,
                Self::Settings,
            ],
        ),
    ];

    pub fn name(self) -> &'static str {
        match self {
            Self::Overview => "系统概览",
            Self::Processes => "应用进程",
            Self::Hardware => "硬件与磁盘",
            Self::Storage => "空间分析",
            Self::Files => "文件整理",
            Self::Cleanup => "安全清理",
            Self::Apps => "应用管理",
            Self::History => "恢复记录",
            Self::Privacy => "隐私清理",
            Self::Startup => "启动项目",
            Self::Development => "开发环境",
            Self::Archives => "压缩与解压",
            Self::Finder => "访达工具",
            Self::Mouse => "鼠标滚动",
            Self::Fans => "风扇控制",
            Self::Settings => "监控设置",
        }
    }

    pub fn icon(self) -> assets::IconName {
        use assets::IconName::*;
        match self {
            Self::Overview => LayoutDashboard,
            Self::Processes => List,
            Self::Hardware => Cpu,
            Self::Storage => HardDrive,
            Self::Files => Files,
            Self::Cleanup => Brush,
            Self::Apps => Boxes,
            Self::History => Clock,
            Self::Privacy => Shield,
            Self::Startup => Power,
            Self::Development => Terminal,
            Self::Archives => Archive,
            Self::Finder => Folder,
            Self::Mouse => Mouse,
            Self::Fans => Fan,
            Self::Settings => Settings2,
        }
    }

    pub fn monitors(self) -> bool {
        matches!(self, Self::Overview | Self::Processes | Self::Hardware)
    }
}

actions!(
    cherry,
    [Quit, Close, GoOverview, GoProcesses, GoPreferences]
);

pub fn run(store: Store, flags: Vec<String>) {
    let quick = flags.first().is_some_and(|argument| argument == "--panel");
    let page = match flags.first().map(String::as_str) {
        Some("--finder" | "--finder-action") => Page::Finder,
        Some("--settings") => Page::Settings,
        Some("--archives" | "--compress-finder") => Page::Archives,
        Some("--hardware") => Page::Hardware,
        Some("--mouse") => Page::Mouse,
        Some("--fans") => Page::Fans,
        Some("--development") => Page::Development,
        Some("--cleanup") => Page::Cleanup,
        _ => Page::Overview,
    };
    let anchor = quick
        .then(|| crate::platform::system::PanelAnchor::from_arguments(&flags))
        .flatten();
    let navigation = match flags.first().map(String::as_str) {
        Some("--archives") => work::Navigation::Archive(flags.get(1).map(std::path::PathBuf::from)),
        Some("--finder") => work::Navigation::Finder(
            flags.get(1).map(std::path::PathBuf::from),
            flags.get(2).cloned(),
        ),
        Some("--finder-action") => work::Navigation::FinderAction(
            flags.get(1).cloned().unwrap_or_default(),
            flags
                .iter()
                .skip(2)
                .take(80)
                .map(std::path::PathBuf::from)
                .collect(),
        ),
        Some("--compress-finder") => {
            work::Navigation::Compress(flags.iter().skip(1).map(std::path::PathBuf::from).collect())
        }
        _ => work::Navigation::Default,
    };
    let embedded = std::env::current_exe().is_ok_and(|path| {
        path.ancestors()
            .any(|path| path.extension().is_some_and(|ext| ext == "app"))
    });
    if !store.preview && !quick && embedded {
        std::thread::spawn(|| {
            let _ = crate::platform::agent::launch_from_app();
        });
    }

    let app = application()
        .with_assets(assets::AllAssets)
        .with_quit_mode(QuitMode::LastWindowClosed);
    app.on_open_urls({
        let preview = store.preview;
        move |urls| crate::platform::system::receive_urls(urls, preview)
    });
    app.run(move |cx| {
        gpui_kit::init(cx);
        Theme::sync_system_appearance(None, cx);
        if quick {
            cx.set_activation_policy(ActivationPolicy::Accessory);
        }
        cx.activate(true);
        cx.bind_keys([
            KeyBinding::new("cmd-q", Quit, None),
            KeyBinding::new("cmd-w", Close, None),
            KeyBinding::new("cmd-1", GoOverview, None),
            KeyBinding::new("cmd-2", GoProcesses, None),
            KeyBinding::new("cmd-,", GoPreferences, None),
        ]);
        cx.on_action(|_: &Quit, cx| cx.quit());
        cx.set_menus([Menu::new("Cherry blossom").items([
            MenuItem::action("设置…", GoPreferences),
            MenuItem::separator(),
            MenuItem::action("退出", Quit),
        ])]);
        let size = if quick {
            size(px(400.), px(540.))
        } else {
            size(px(1180.), px(780.))
        };
        let options = WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(Bounds::centered(None, size, cx))),
            show: !quick,
            window_min_size: (!quick).then(|| gpui_kit::size(px(850.), px(580.))),
            kind: if quick {
                WindowKind::Floating
            } else {
                WindowKind::Normal
            },
            titlebar: (!quick).then(|| TitlebarOptions {
                title: Some("Cherry blossom".into()),
                ..Default::default()
            }),
            is_resizable: !quick,
            is_minimizable: !quick,
            ..Default::default()
        };
        let task = open_window(options, cx, move |window, cx| {
            let view: AnyView = if quick {
                cx.new(|cx| quick::QuickPanel::new(store, window, cx))
                    .into()
            } else {
                cx.new(|cx| Shell::new(store, page, navigation, window, cx))
                    .into()
            };
            cx.new(|_| WindowScene(view))
        });
        cx.spawn(async move |cx| match task.await {
            Ok((handle, _)) if quick => {
                cx.update(|cx| {
                    cx.activate(true);
                    let _ = handle.update(cx, |_, window, _| {
                        crate::platform::system::present_panel(window, anchor)
                    });
                });
            }
            Ok(_) => (),
            Err(error) => {
                eprintln!("无法打开 Cherry blossom 窗口 · {error:#}");
                cx.update(|cx| cx.quit());
            }
        })
        .detach();
        cx.activate(true);
    });
}

struct WindowScene(AnyView);

impl Render for WindowScene {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        self.0.clone()
    }
}

struct Shell {
    focus: FocusHandle,
    page: Page,
    monitor: Entity<Monitor>,
    mouse: Option<Entity<mouse::MousePage>>,
    fans: Option<Entity<fans::FansPage>>,
    store: Store,
    workspace: Entity<Workspace>,
}

impl Shell {
    fn new(
        store: Store,
        page: Page,
        navigation: work::Navigation,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let focus = cx.focus_handle();
        window.focus(&focus, cx);
        let monitor = cx.new(|cx| Monitor::new(store.clone(), page, window, cx));
        let mouse = (page == Page::Mouse)
            .then(|| cx.new(|cx| mouse::MousePage::new(store.clone(), window, cx)));
        let fans = (page == Page::Fans)
            .then(|| cx.new(|cx| fans::FansPage::new(store.clone(), window, cx)));
        let shell_store = store.clone();
        let workspace = cx.new(|cx| Workspace::new(store.clone(), page, navigation, window, cx));
        cx.observe_window_appearance(window, |_, window, cx| {
            Theme::sync_system_appearance(Some(window), cx)
        })
        .detach();
        if !store.preview {
            let workspace_for_migration = workspace.downgrade();
            cx.spawn_in(window, async move |_, cx| {
                let migration = cx
                    .background_executor()
                    .spawn(async move { store.migrate() })
                    .await;
                let _ = cx.update(|_, cx| {
                    workspace_for_migration.update(cx, |workspace, cx| {
                        workspace.migration_completed(migration, cx);
                    })
                });
            })
            .detach();
        }
        Self {
            focus,
            page,
            monitor,
            mouse,
            fans,
            store: shell_store,
            workspace,
        }
    }

    fn navigate(&mut self, page: Page, window: &mut Window, cx: &mut Context<Self>) {
        if self.page == page {
            return;
        }
        self.page = page;
        self.mouse = (page == Page::Mouse)
            .then(|| cx.new(|cx| mouse::MousePage::new(self.store.clone(), window, cx)));
        self.fans = (page == Page::Fans)
            .then(|| cx.new(|cx| fans::FansPage::new(self.store.clone(), window, cx)));
        self.monitor
            .update(cx, |monitor, cx| monitor.navigate(page, window, cx));
        self.workspace
            .update(cx, |workspace, cx| workspace.navigate(page, window, cx));
        cx.notify();
    }
}

impl Render for Shell {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let theme = cx.theme();
        let selected = self.page;
        let mut view = div()
            .id("workspace")
            .track_focus(&self.focus)
            .size_full()
            .flex()
            .bg(theme.background)
            .text_color(theme.foreground)
            .on_action(|_: &Close, window, _| window.remove_window());
        view = view
            .on_action(cx.listener(|this, _: &GoOverview, window, cx| {
                this.navigate(Page::Overview, window, cx)
            }))
            .on_action(cx.listener(|this, _: &GoProcesses, window, cx| {
                this.navigate(Page::Processes, window, cx)
            }))
            .on_action(cx.listener(|this, _: &GoPreferences, window, cx| {
                this.navigate(Page::Settings, window, cx)
            }));
        let sidebar = Sidebar::new("cherry-navigation")
            .w(rems(12.625))
            .header(
                SidebarHeader::new().child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .px_2()
                        .py_3()
                        .child(Icon::new(assets::IconName::Flower2).text_color(petal(theme)))
                        .child(Label::new("Cherry blossom").font_weight(FontWeight::SEMIBOLD)),
                ),
            )
            .children(Page::GROUPS.into_iter().map(|(name, pages)| {
                SidebarGroup::new(name).child(SidebarMenu::new().children(
                    pages.iter().copied().map(|page| {
                        SidebarMenuItem::new(page.name())
                            .icon(page.icon())
                            .active(selected == page)
                            .on_click(cx.listener(move |shell, _, window, cx| {
                                shell.navigate(page, window, cx)
                            }))
                    }),
                ))
            }));

        view.child(sidebar).child(
            div()
                .flex_1()
                .min_w_0()
                .h_full()
                .overflow_hidden()
                .when_else(
                    self.page.monitors(),
                    |content| content.child(self.monitor.clone()),
                    |content| {
                        if let Some(mouse) = &self.mouse {
                            content.child(mouse.clone())
                        } else if let Some(fans) = &self.fans {
                            content.child(fans.clone())
                        } else {
                            content.child(self.workspace.clone())
                        }
                    },
                ),
        )
    }
}

fn section_title(title: &str) -> Label {
    Label::new(title.to_owned())
        .text_xl()
        .font_weight(FontWeight::SEMIBOLD)
}

fn petal(theme: &Theme) -> Hsla {
    rgb(if theme.is_dark() { 0xf296ae } else { 0xa83b60 }).into()
}

#[track_caller]
fn note(value: impl Into<SharedString>, theme: &Theme) -> Label {
    Label::new(value)
        .text_sm()
        .text_color(theme.muted_foreground)
}

const REFRESH_INTERVAL: Duration = Duration::from_secs(1);
