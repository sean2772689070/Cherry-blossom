use std::{
    cell::RefCell,
    collections::{BTreeSet, HashMap},
    path::PathBuf,
    rc::Rc,
};

use anyhow::{Context as _, Result, ensure};
use cherry_blossom::finder_settings::{FileType, FinderSettings, OpenApp};
use gpui_kit::base::Disableable as _;
use gpui_kit::component::{
    ActiveTheme, Sizable as _, Theme, WindowExt as _,
    button::{Button, ButtonVariant, ButtonVariants},
    checkbox::Checkbox,
    input::{Input, InputState},
    label::Label,
};
use gpui_kit::prelude::FluentBuilder as _;
use gpui_kit::*;

use crate::{
    maintenance::{
        Cancellation, Item,
        apps::{self, Inventory},
        archive,
        files::{self, Scan},
        finder,
        history::{self, Candidate, Receipt},
        tools,
    },
    metrics,
    platform::{self, agent, system},
    store::{Metric, Migration, Preferences, Store},
};

use super::{Page, note, section_title};

const PAGE_SIZE: usize = 40;

#[derive(Default)]
struct Report {
    items: Vec<Item>,
    selection: BTreeSet<usize>,
    offset: usize,
    message: String,
    failed: bool,
}

struct Job {
    page: Page,
    cancellation: Cancellation,
    _task: Task<()>,
}

enum Operation {
    Scan(Scan, PathBuf, u64, u64),
    Apps(Inventory, Option<PathBuf>),
    AppPreview(PathBuf),
    Trash(Vec<Candidate>),
    Restore(Receipt),
    History,
    Startup,
    StartupChange(PathBuf, bool),
    Development,
    LegacyDevelopment,
    MigrateLegacy(tools::legacy::Legacy),
    TerminalPaths,
    CheckUpdates,
    Update(Vec<String>),
    DevelopmentJobs,
    RetryJobs,
    CancelJobs,
    ArchiveInspect(PathBuf, Option<String>),
    Extract(PathBuf, archive::Destination, Option<String>),
    Compress(Vec<PathBuf>, PathBuf, archive::Compression),
    Finder(PathBuf, &'static str),
    FinderTerminal(PathBuf),
    FinderVisibility(finder::Visibility),
    FinderOpenWith(PathBuf, Vec<PathBuf>),
    FinderConfiguredApp(OpenApp, Vec<PathBuf>),
    FinderConfiguredFile(PathBuf, FileType),
    FinderDirectory(PathBuf),
    FinderDelete(finder::PermanentDeletion),
    Login(bool),
    RegisterFan,
    FanStatus,
    Fan(crate::platform::hardware::FanRequest),
}

impl Operation {
    fn execute(self, store: &Store, cancel: &Cancellation) -> Result<Report> {
        let results = |items| {
            Ok(Report {
                items,
                ..Report::default()
            })
        };
        let message = |message| {
            Ok(Report {
                message,
                ..Report::default()
            })
        };
        match self {
            Self::Scan(mode, path, days, minimum) => {
                let result = files::scan(mode, &path, &store.home, days, minimum, cancel)?;
                let suffix = if result.truncated {
                    " · 结果已截断"
                } else {
                    ""
                };
                Ok(Report {
                    items: result.items,
                    message: format!(
                        "扫描 {} 个文件 · 跳过 {} 项{suffix}",
                        result.visited, result.skipped
                    ),
                    ..Report::default()
                })
            }
            Self::Apps(mode, path) => {
                results(apps::inventory(mode, &store.home, path.as_deref(), cancel)?)
            }
            Self::AppPreview(path) => results(apps::uninstall_preview(&path, store, cancel)?),
            Self::Trash(items) => message(history::recycle(&items, store, cancel)?),
            Self::Restore(item) => {
                history::restore(&item, store)?;
                Ok(Report {
                    items: history::list(store)?,
                    message: "已恢复原位置".into(),
                    ..Report::default()
                })
            }
            Self::History => results(history::list(store)?),
            Self::StartupChange(path, enable) => Ok(Report {
                message: tools::set_startup(&path, enable, store, cancel)?,
                items: tools::startup(store, cancel)?,
                ..Report::default()
            }),
            Self::Startup => results(tools::startup(store, cancel)?),
            Self::TerminalPaths => message(tools::repair_terminal(store, cancel)?),
            Self::Development => results(tools::environments(cancel)?),
            Self::LegacyDevelopment => results(tools::legacy::inventory(store, cancel)?),
            Self::MigrateLegacy(legacy) => message(legacy.execute(store, cancel)?),
            Self::CheckUpdates => results(tools::updates(cancel)?),
            Self::Update(languages) => {
                message(crate::maintenance::jobs::enqueue(languages, store)?)
            }
            Self::DevelopmentJobs => results(crate::maintenance::jobs::list(store)?),
            Self::RetryJobs => message(crate::maintenance::jobs::retry(store)?),
            Self::CancelJobs => message(crate::maintenance::jobs::cancel_waiting(store)?),
            Self::ArchiveInspect(path, password) => {
                results(archive::inspect(&path, password.as_deref(), cancel)?)
            }
            Self::Extract(path, target, password) => {
                ensure!(!store.preview, "预览模式下仅可查看归档");
                let result = archive::extract(&path, target, password.as_deref(), cancel)?;
                let mut text = format!("解压完成 · {}", result.path.display());
                if let Some(backup) = result.previous {
                    text.push_str(&format!("\n原目录备份 · {}", backup.display()));
                }
                message(text)
            }
            Self::Compress(paths, output, options) => {
                ensure!(!store.preview, "预览模式下仅可查看归档");
                message(format!(
                    "压缩完成 · {}",
                    archive::compress(&paths, &output, options, cancel)?.display()
                ))
            }
            Self::Finder(path, kind) => {
                ensure!(!store.preview, "预览模式下不会创建文件");
                message(format!(
                    "已创建 {}",
                    system::new_finder_item(&path, kind)?.display()
                ))
            }
            Self::FinderTerminal(path) => {
                ensure!(!store.preview, "预览模式下不会启动终端");
                message(finder::open_terminal(&path)?)
            }
            Self::FinderVisibility(change) => message(change.apply(cancel)?),
            Self::FinderOpenWith(application, paths) => {
                ensure!(!store.preview, "预览模式下不会启动所选应用");
                message(finder::open_with(&application, &paths)?)
            }
            Self::FinderConfiguredApp(app, paths) => {
                ensure!(!store.preview, "预览模式下不会打开应用");
                message(finder::launch_configured(&app, &paths)?)
            }
            Self::FinderConfiguredFile(folder, entry) => {
                ensure!(!store.preview, "预览模式下不会创建项目");
                let path = finder::create_custom(&folder, &entry)?;
                if let Some(app) = entry.open_app_path {
                    finder::open_with(&app, std::slice::from_ref(&path))
                        .with_context(|| format!("文件已创建 · {}", path.display()))?;
                } else {
                    let _ = system::reveal(&path);
                }
                message(format!("已创建 · {}", path.display()))
            }
            Self::FinderDirectory(path) => {
                ensure!(!store.preview && path.is_dir(), "目标目录不可用");
                let status = std::process::Command::new("/usr/bin/open")
                    .arg("--")
                    .arg(&path)
                    .status()?;
                ensure!(status.success(), "无法打开访达目录");
                message(path.display().to_string())
            }
            Self::FinderDelete(plan) => message(plan.apply(store, cancel)?),
            Self::Login(enable) => {
                ensure!(!store.preview, "预览模式下不注册登录项");
                message(agent::launch_item(enable)?)
            }
            Self::RegisterFan => {
                ensure!(!store.preview, "预览模式下不注册风扇服务");
                message(platform::hardware::register()?)
            }
            Self::FanStatus => message(platform::hardware::status()?),
            Self::Fan(request) => {
                ensure!(!store.preview, "预览模式下不写入风扇控制");
                message(platform::hardware::request(request, store)?)
            }
        }
    }
}

#[derive(Clone, Copy)]
enum Pick {
    Root,
    Archive,
    ExtractionFolder,
    CompressionFiles(archive::Format),
    FinderFolder,
    FinderApplication,
    Disk,
}

#[derive(Default)]
pub enum Navigation {
    #[default]
    Default,
    Archive(Option<PathBuf>),
    Finder(Option<PathBuf>, Option<String>),
    FinderAction(String, Vec<PathBuf>),
    Compress(Vec<PathBuf>),
}

pub struct Workspace {
    store: Store,
    page: Page,
    reports: HashMap<Page, Report>,
    job: Option<Job>,
    pending_confirmation: bool,
    path: PathBuf,
    custom: bool,
    archive: Option<PathBuf>,
    incoming_files: Vec<PathBuf>,
    finder_selection: Vec<PathBuf>,
    preferences: Preferences,
    password: Entity<InputState>,
    archive_level: Entity<InputState>,
    archive_volume: Entity<InputState>,
    archive_clean: bool,
    archive_aes: bool,
    fan_start: Entity<InputState>,
    fan_end: Entity<InputState>,
    argument: Entity<InputState>,
    min_size: Entity<InputState>,
    days: Entity<InputState>,
    migration: Option<String>,
    photo_preview: Vec<PathBuf>,
}

impl Workspace {
    pub fn new(
        store: Store,
        page: Page,
        navigation: Navigation,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let password = cx.new(|cx| {
            InputState::new(window, cx)
                .placeholder("归档密码（可选）")
                .masked(true)
        });
        let archive_level = cx.new(|cx| InputState::new(window, cx).placeholder("压缩级别 0–9"));
        let archive_volume = cx.new(|cx| InputState::new(window, cx).placeholder("分卷 MiB"));
        let fan_start = cx.new(|cx| InputState::new(window, cx).placeholder("提速温度 °C"));
        let fan_end = cx.new(|cx| InputState::new(window, cx).placeholder("最高转速温度 °C"));
        let argument = cx.new(|cx| InputState::new(window, cx).placeholder("工具@版本或固定转速"));
        let min_size = cx.new(|cx| InputState::new(window, cx).placeholder("最小大小（MiB）"));
        let days = cx.new(|cx| InputState::new(window, cx).placeholder("至少多久未修改（天）"));
        let mut path = store.home.clone();
        let mut custom = false;
        let mut archive = None;
        let mut incoming_files = Vec::new();
        let mut finder_selection = Vec::new();
        match navigation {
            Navigation::Archive(file) => archive = file,
            Navigation::Finder(Some(folder), kind) => {
                path = folder;
                custom = true;
                if let Some(kind) = kind {
                    let kind = match kind.as_str() {
                        "text" => Some("text"),
                        "markdown" => Some("markdown"),
                        "folder" => Some("folder"),
                        "docx" => Some("docx"),
                        "xlsx" => Some("xlsx"),
                        "pptx" => Some("pptx"),
                        _ => None,
                    };
                    if let Some(kind) = kind
                        && !store.preview
                    {
                        cx.defer_in(window, |this, window, cx| {
                            this.confirm(
                                Operation::Finder(this.path.clone(), kind),
                                "在访达中新建项目？",
                                &this.path.display().to_string(),
                                window,
                                cx,
                            );
                        });
                    }
                }
            }
            Navigation::FinderAction(action, paths) => {
                finder_selection = paths;
                if !store.preview {
                    cx.defer_in(window, move |this, window, cx| {
                        this.finder_action(&action, window, cx);
                    });
                }
            }
            Navigation::Compress(paths) => incoming_files = paths,
            _ => (),
        }
        Self {
            path,
            preferences: store.preferences(),
            store,
            page,
            archive,
            incoming_files,
            finder_selection,
            reports: HashMap::new(),
            job: None,
            pending_confirmation: false,
            custom,
            password,
            archive_level,
            archive_volume,
            archive_clean: true,
            archive_aes: true,
            fan_start,
            fan_end,
            argument,
            min_size,
            days,
            migration: None,
            photo_preview: Vec::new(),
        }
    }

    pub fn migration_completed(
        &mut self,
        migration: Result<Migration>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.preferences = self.store.preferences();
        let saved = self.store.data.join("previous-v1/fan.json");
        if let Ok(config) = crate::store::read_json::<serde_json::Value>(&saved) {
            for (field, state) in [("start", &self.fan_start), ("end", &self.fan_end)] {
                if let Some(value) = config[field]
                    .as_f64()
                    .filter(|value| (30. ..=80.).contains(value))
                {
                    state.update(cx, |state, cx| {
                        if state.value().is_empty() {
                            state.set_value(format!("{value:.0}"), window, cx);
                        }
                    });
                }
            }
        }
        self.migration = match migration {
            Ok(result) if !result.saved.is_empty() || !result.issues.is_empty() => Some(format!(
                "已备份 {} 个旧记录文件，{} 项需核对",
                result.saved.len(),
                result.issues.len()
            )),
            Ok(_) => None,
            Err(error) => Some(format!("迁移未完成 · {error:#}")),
        };
        cx.notify();
    }

    pub fn navigate(&mut self, page: Page, _: &mut Window, cx: &mut Context<Self>) {
        self.page = page;
        self.photo_preview.clear();
        cx.notify();
    }

    fn launch(&mut self, operation: Operation, window: &Window, cx: &mut Context<Self>) {
        if self.job.is_some() {
            return;
        }
        self.photo_preview.clear();
        let page = self.page;
        let cancel = Cancellation::default();
        let token = cancel.clone();
        let store = self.store.clone();
        let task = cx.spawn_in(window, async move |view, cx| {
            let result = cx
                .background_executor()
                .spawn(async move { operation.execute(&store, &token) })
                .await;
            let _ = cx.update(|_, cx| {
                view.update(cx, |this, cx| {
                    let report = match result {
                        Ok(report) => report,
                        Err(error) => Report {
                            message: format!("{error:#}"),
                            failed: true,
                            ..Report::default()
                        },
                    };
                    this.reports.insert(page, report);
                    this.job = None;
                    cx.notify();
                })
            });
        });
        self.job = Some(Job {
            page,
            cancellation: cancel,
            _task: task,
        });
        cx.notify();
    }

    fn complain(&mut self, error: impl std::fmt::Display, cx: &mut Context<Self>) {
        let report = self.reports.entry(self.page).or_default();
        report.failed = true;
        report.message = error.to_string();
        cx.notify();
    }

    fn confirm(
        &mut self,
        operation: Operation,
        title: &str,
        detail: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.job.is_some() || self.pending_confirmation {
            return;
        }
        self.pending_confirmation = true;
        let page = self.page;
        let view = cx.entity().downgrade();
        let title = title.to_owned();
        let detail = detail.to_owned();
        let pending = Rc::new(RefCell::new(Some(operation)));
        window.open_alert_dialog(cx, move |alert, _, _| {
            let confirm_view = view.clone();
            let close_view = view.clone();
            let pending = pending.clone();
            alert
                .confirm()
                .title(title.clone())
                .description(detail.clone())
                .centered()
                .ok_text("继续")
                .cancel_text("取消")
                .ok_variant(ButtonVariant::Danger)
                .on_ok(move |_, window, cx| {
                    let _ = confirm_view.update(cx, |this, cx| {
                        if this.page == page
                            && let Some(operation) = pending.borrow_mut().take()
                        {
                            this.launch(operation, window, cx);
                        }
                    });
                    true
                })
                .on_close(move |_, _, cx| {
                    let _ = close_view.update(cx, |this, cx| {
                        this.pending_confirmation = false;
                        cx.notify();
                    });
                })
        });
        cx.notify();
    }

    fn finder_action(&mut self, action: &str, window: &mut Window, cx: &mut Context<Self>) {
        let Some(path) = self.finder_selection.first() else {
            return;
        };
        match action {
            "terminal" => match finder::terminal_folder(path) {
                Ok(folder) => {
                    let detail = folder.display().to_string();
                    self.confirm(
                        Operation::FinderTerminal(folder),
                        "在终端中打开此目录？",
                        &detail,
                        window,
                        cx,
                    );
                }
                Err(error) => self.complain(error, cx),
            },
            "hide" | "unhide" => {
                let hide = action == "hide";
                match finder::Visibility::preview(&self.finder_selection, hide, &self.store) {
                    Ok(change) => self.confirm(
                        Operation::FinderVisibility(change),
                        if hide {
                            "隐藏所选访达项目？"
                        } else {
                            "显示所选访达项目？"
                        },
                        &finder_selection_summary(&self.finder_selection),
                        window,
                        cx,
                    ),
                    Err(error) => self.complain(error, cx),
                }
            }
            "delete-direct" => {
                match finder::PermanentDeletion::preview(&self.finder_selection, &self.store) {
                    Ok(plan) => self.confirm(
                        Operation::FinderDelete(plan),
                        "永久删除所选项目？",
                        &format!(
                            "所选文件不会进入废纸篓，无法通过 Cherry blossom 恢复。\n\n{}",
                            finder_selection_summary(&self.finder_selection)
                        ),
                        window,
                        cx,
                    ),
                    Err(error) => self.complain(error, cx),
                }
            }
            _ => {
                if let Some((kind, id)) = action.split_once(':') {
                    match self.configured_finder_action(kind, id) {
                        Ok((operation, title, detail)) => {
                            self.confirm(operation, title, &detail, window, cx)
                        }
                        Err(error) => self.complain(error, cx),
                    }
                }
            }
        }
    }

    fn configured_finder_action(
        &self,
        kind: &str,
        id: &str,
    ) -> Result<(Operation, &'static str, String)> {
        let settings = finder::load(&self.store)?;
        ensure!(settings.enabled, "访达工具已停用");
        match kind {
            "custom-file" => {
                let entry = settings
                    .file_types
                    .into_iter()
                    .find(|value| value.id == id)
                    .context("找不到文件模板快捷项")?;
                let folder = self
                    .finder_selection
                    .first()
                    .cloned()
                    .context("找不到访达目标目录")?;
                let detail = format!("{} · {}", entry.name, folder.display());
                Ok((
                    Operation::FinderConfiguredFile(folder, entry),
                    "在此目录新建文件？",
                    detail,
                ))
            }
            "custom-app" => {
                let app = settings
                    .applications
                    .into_iter()
                    .find(|value| value.id == id)
                    .context("找不到应用快捷项")?;
                let mut paths = self.finder_selection.clone();
                if app
                    .path
                    .file_name()
                    .is_some_and(|name| name == "Terminal.app")
                {
                    paths = paths
                        .iter()
                        .map(|path| finder::terminal_folder(path))
                        .collect::<Result<_>>()?;
                    paths.sort_unstable();
                    paths.dedup();
                }
                let detail = format!("{}\n{}", app.name, finder_selection_summary(&paths));
                Ok((
                    Operation::FinderConfiguredApp(app, paths),
                    "用此应用打开访达项目？",
                    detail,
                ))
            }
            "custom-directory" => {
                let entry = settings
                    .directories
                    .into_iter()
                    .find(|value| value.id == id)
                    .context("找不到目录快捷项")?;
                let detail = entry.path.display().to_string();
                Ok((
                    Operation::FinderDirectory(entry.path),
                    "打开此访达目录？",
                    detail,
                ))
            }
            _ => anyhow::bail!("未知的访达快捷项"),
        }
    }

    fn change_finder_settings(
        &mut self,
        change: impl FnOnce(&mut FinderSettings),
        cx: &mut Context<Self>,
    ) {
        match (|| {
            let mut settings = finder::load(&self.store)?;
            change(&mut settings);
            finder::save(&self.store, &settings)
        })() {
            Ok(()) => {
                self.reports.entry(Page::Finder).or_default().message = "访达设置已保存".into();
                cx.notify();
            }
            Err(error) => self.complain(error, cx),
        }
    }

    fn choose(&mut self, pick: Pick, window: &Window, cx: &mut Context<Self>) {
        let options = PathPromptOptions {
            files: matches!(
                pick,
                Pick::Archive | Pick::CompressionFiles(_) | Pick::FinderApplication
            ),
            directories: !matches!(pick, Pick::Archive | Pick::FinderApplication),
            multiple: matches!(pick, Pick::CompressionFiles(_)),
            prompt: Some(
                match pick {
                    Pick::ExtractionFolder => "选择解压位置",
                    Pick::FinderApplication => "选择打开方式",
                    _ => "选择",
                }
                .into(),
            ),
        };
        let page = self.page;
        let receiver = cx.prompt_for_paths(options);
        cx.spawn_in(window, async move |view, cx| {
            let Ok(Ok(Some(paths))) = receiver.await else {
                return;
            };
            let Some(path) = paths.first().cloned() else {
                return;
            };
            let _ = cx.update(|window, cx| {
                view.update(cx, |this, cx| {
                    if this.page != page {
                        return;
                    }
                    match pick {
                        Pick::Archive => {
                            this.archive = Some(path);
                            this.inspect_archive(window, cx);
                        }
                        Pick::ExtractionFolder => {
                            if let Some(archive) = this.archive.clone() {
                                match archive::Destination::preview(&archive, &path) {
                                    Ok(target) => {
                                        let details = target.confirmation();
                                        this.confirm(
                                            Operation::Extract(archive, target, this.password(cx)),
                                            "解压到所选目录？",
                                            &details,
                                            window,
                                            cx,
                                        );
                                    }
                                    Err(error) => this.complain(error, cx),
                                }
                            }
                        }
                        Pick::CompressionFiles(format) => {
                            this.confirm_compression(paths, format, window, cx);
                        }
                        Pick::FinderApplication => {
                            let files = this.finder_selection.clone();
                            let detail =
                                format!("{}\n{}", path.display(), finder_selection_summary(&files));
                            this.confirm(
                                Operation::FinderOpenWith(path, files),
                                "用此应用打开所选项目？",
                                &detail,
                                window,
                                cx,
                            );
                        }
                        Pick::Disk => {
                            this.preferences.disk_path = path;
                            this.save(cx);
                        }
                        Pick::Root | Pick::FinderFolder => {
                            this.path = path;
                            this.custom = true;
                        }
                    }
                    cx.notify();
                })
            });
        })
        .detach();
    }

    fn confirm_compression(
        &mut self,
        paths: Vec<PathBuf>,
        format: archive::Format,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if let Some(folder) = paths
            .first()
            .and_then(|path| path.parent())
            .map(PathBuf::from)
        {
            let level = self.archive_level.read(cx).value();
            let level = if level.is_empty() {
                Some(5)
            } else {
                level.parse::<u8>().ok().filter(|value| *value <= 9)
            };
            let Some(level) = level else {
                self.complain("压缩级别须在 0 至 9 之间", cx);
                return;
            };
            let volume = self.archive_volume.read(cx).value();
            let volume_mib = if volume.is_empty() {
                None
            } else {
                match volume.parse::<u32>() {
                    Ok(size @ 1..=100_000) => Some(size),
                    _ => {
                        self.complain("分卷大小须在 1 至 100,000 MiB 之间", cx);
                        return;
                    }
                }
            };
            let password = self.password(cx);
            let encryption = match (&password, format, self.archive_aes) {
                (None, _, _) => "无密码",
                (_, archive::Format::SevenZip, _) | (_, _, true) => "AES-256",
                _ => "ZipCrypto",
            };
            let detail = format!(
                "将 {} 项压缩到 {}\n级别 {level} · {encryption}{}",
                paths.len(),
                folder.display(),
                volume_mib
                    .map(|size| format!(" · 每卷 {size} MiB"))
                    .unwrap_or_default()
            );
            self.confirm(
                Operation::Compress(
                    paths,
                    folder,
                    archive::Compression {
                        format,
                        password,
                        level,
                        volume_mib,
                        exclude_metadata: self.archive_clean,
                        zip_aes: self.archive_aes,
                    },
                ),
                &format!("创建 {} 归档？", format.extension()),
                &detail,
                window,
                cx,
            );
        }
    }

    fn password(&self, cx: &App) -> Option<String> {
        let password = self.password.read(cx).value();
        (!password.is_empty()).then(|| password.to_string())
    }

    fn inspect_archive(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(path) = self.archive.clone() {
            self.launch(
                Operation::ArchiveInspect(path, self.password(cx)),
                window,
                cx,
            );
        }
    }

    fn scan(&mut self, mode: Scan, window: &mut Window, cx: &mut Context<Self>) {
        let days = self
            .days
            .read(cx)
            .value()
            .parse::<u64>()
            .unwrap_or(if mode == Scan::Cleanup { 0 } else { 90 });
        let default = match mode {
            Scan::Large => 100,
            Scan::Space => 32,
            _ => 0,
        };
        let minimum = self
            .min_size
            .read(cx)
            .value()
            .parse::<u64>()
            .unwrap_or(default)
            .saturating_mul(1024 * 1024);
        self.launch(
            Operation::Scan(mode, self.path.clone(), days, minimum),
            window,
            cx,
        );
    }

    fn trash_selected(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(report) = self.reports.get(&self.page) else {
            return;
        };
        let items: Vec<_> = report
            .selection
            .iter()
            .filter_map(|index| report.items.get(*index)?.candidate.clone())
            .collect();
        if items.is_empty() {
            return;
        }
        let mut detail = format!("已选择 {} 项。移动前会再次核对文件身份。", items.len());
        for item in items.iter().take(5) {
            detail.push_str(&format!("\n{}", item.path.display()));
        }
        if items.len() > 5 {
            detail.push_str("\n其余项目见列表中已勾选的行。");
        }
        self.confirm(Operation::Trash(items), "移到废纸篓？", &detail, window, cx);
    }

    fn save(&mut self, cx: &mut Context<Self>) {
        let result = self.store.save_preferences(&self.preferences);
        let report = self.reports.entry(self.page).or_default();
        report.failed = result.is_err();
        report.message = result
            .err()
            .map_or_else(|| "设置已保存".into(), |error| error.to_string());
        cx.notify();
    }
}

impl Drop for Workspace {
    fn drop(&mut self) {
        if let Some(job) = &self.job {
            job.cancellation.cancel();
        }
    }
}

impl Render for Workspace {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let theme = cx.theme();
        let report = self.reports.get(&self.page);
        let header = div()
            .flex()
            .items_center()
            .justify_between()
            .gap_3()
            .flex_shrink_0()
            .child(section_title(self.page.name()))
            .when_some(self.job.as_ref().map(|job| job.page), |header, page| {
                header.child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .child(note(format!("{} · 正在处理", page.name()), theme))
                        .child(
                            Button::new("stop-job")
                                .small()
                                .ghost()
                                .label("取消")
                                .on_click(cx.listener(|this, _, _, _| {
                                    if let Some(job) = this.job.as_ref() {
                                        job.cancellation.cancel();
                                    }
                                })),
                        ),
                )
            });

        let mut content = div()
            .size_full()
            .flex()
            .flex_col()
            .min_h_0()
            .gap_3()
            .p_5()
            .child(header)
            .child(self.toolbar(cx));
        if let Some(message) = report.filter(|report| !report.message.is_empty()) {
            let color = if message.failed {
                theme.danger
            } else {
                theme.muted_foreground
            };
            content = content.child(
                div()
                    .id("job-message")
                    .max_h(rems(7.))
                    .overflow_y_scroll()
                    .rounded_md()
                    .border_1()
                    .border_color(theme.border)
                    .p_3()
                    .child(
                        Label::new(message.message.clone())
                            .text_sm()
                            .text_color(color),
                    ),
            );
        }
        if !self.photo_preview.is_empty() {
            content = content.child(self.photos(theme, cx));
        }
        match self.page {
            Page::Settings | Page::Mouse => content.child(self.settings(theme, cx)),
            _ => content.child(self.results(theme, cx)),
        }
    }
}

impl Workspace {
    fn toolbar(&self, cx: &Context<Self>) -> impl IntoElement {
        let theme = cx.theme();
        let busy = self.job.is_some() || self.pending_confirmation;
        let pick = |id, title, choice| {
            Button::new(id)
                .label(title)
                .outline()
                .disabled(busy)
                .on_click(cx.listener(move |this, _, window, cx| this.choose(choice, window, cx)))
        };
        let scan = |id, title, mode| {
            Button::new(id)
                .label(title)
                .disabled(busy)
                .on_click(cx.listener(move |this, _, window, cx| this.scan(mode, window, cx)))
        };
        let apps = |id, title, mode| {
            Button::new(id)
                .label(title)
                .disabled(busy)
                .on_click(cx.listener(move |this, _, window, cx| {
                    this.launch(
                        Operation::Apps(mode, this.custom.then(|| this.path.clone())),
                        window,
                        cx,
                    )
                }))
        };
        let selection = self
            .reports
            .get(&self.page)
            .map_or(0, |report| report.selection.len());
        let bar = div().flex().items_center().flex_wrap().gap_2();
        let location = || note(self.path.display().to_string(), theme).truncate();
        let controls = match self.page {
            Page::Storage => bar
                .child(pick("space-dir", "选择位置", Pick::Root))
                .child(scan("space", "分析空间", Scan::Space).primary())
                .child(location()),
            Page::Files => bar
                .child(pick("files-dir", "选择位置", Pick::Root))
                .child(scan("large", "大文件", Scan::Large))
                .child(scan("old", "长时间未修改", Scan::Old))
                .child(scan("duplicates", "重复文件", Scan::Duplicate))
                .child(scan("photos", "相似照片", Scan::Photos))
                .child(Input::new(&self.min_size).w(rems(9.)))
                .child(Input::new(&self.days).w(rems(10.)))
                .child(location()),
            Page::Cleanup => bar
                .child(scan("cache", "扫描缓存与日志", Scan::Cleanup).primary())
                .child(Input::new(&self.days).w(rems(11.))),
            Page::Privacy => bar
                .child(scan("privacy", "扫描浏览器历史与 Cookie", Scan::Privacy).primary())
                .child(scan("chat-cache", "扫描微信与 QQ 缓存", Scan::ChatCache))
                .child(scan("chat-attachments", "分析微信与 QQ 附件", Scan::Chat)),
            Page::Apps => bar
                .child(apps("installed", "已安装", Inventory::Installed).primary())
                .child(apps("copies", "重复安装", Inventory::Copies))
                .child(apps("orphans", "疑似残留", Inventory::Orphans))
                .child(apps("installers", "安装包", Inventory::Installers))
                .child(pick("apps-root", "添加扫描位置", Pick::Root))
                .when(self.custom, |bar| bar.child(location())),
            Page::History => bar.child(
                Button::new("history")
                    .label("读取恢复记录")
                    .primary()
                    .disabled(busy)
                    .on_click(cx.listener(|this, _, window, cx| {
                        this.launch(Operation::History, window, cx)
                    })),
            ),
            Page::Startup => bar
                .child(
                    Button::new("startup")
                        .label("扫描启动项目")
                        .primary()
                        .disabled(busy)
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.launch(Operation::Startup, window, cx)
                        })),
                )
                .children([true, false].map(|enable| {
                    Button::new(if enable { "on" } else { "off" })
                        .label(if enable {
                            "开启登录时监控"
                        } else {
                            "关闭登录时监控"
                        })
                        .disabled(busy || self.store.preview)
                        .on_click(cx.listener(move |this, _, window, cx| {
                            this.launch(Operation::Login(enable), window, cx)
                        }))
                })),
            Page::Development => bar
                .child(
                    Button::new("environment")
                        .label("检测本机环境")
                        .primary()
                        .disabled(busy)
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.launch(Operation::Development, window, cx)
                        })),
                )
                .child(
                    Button::new("updates")
                        .label("联网检查更新")
                        .disabled(busy)
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.launch(Operation::CheckUpdates, window, cx)
                        })),
                )
                .child(
                    Button::new("legacy-environments")
                        .label("扫描旧工具链")
                        .disabled(busy)
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.launch(Operation::LegacyDevelopment, window, cx)
                        })),
                )
                .child(Input::new(&self.argument).w(rems(13.)))
                .child(
                    Button::new("apply-update")
                        .label("加入更新队列")
                        .disabled(busy || self.store.preview)
                        .on_click(cx.listener(|this, _, window, cx| {
                            let language =
                                this.argument.read(cx).value().trim().to_ascii_lowercase();
                            if language.is_empty() {
                                this.complain("请输入完整版本，例如 node@26.13.0", cx);
                            } else {
                                this.confirm(
                                    Operation::Update(
                                        language
                                            .split(|character: char| {
                                                character.is_whitespace()
                                                    || character == ','
                                                    || character == '，'
                                            })
                                            .filter(|part| !part.is_empty())
                                            .map(str::to_owned)
                                            .collect(),
                                    ),
                                    "更新开发工具链？",
                                    &language,
                                    window,
                                    cx,
                                );
                            }
                        })),
                )
                .child(
                    Button::new("fix-terminal")
                        .label("修复终端路径…")
                        .disabled(busy || self.store.preview)
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.confirm(
                                Operation::TerminalPaths,
                                "更新 zsh 工具入口？",
                                "仅更新 Cherry blossom 专用配置段。当前文件会先备份并检查语法。",
                                window,
                                cx,
                            )
                        })),
                )
                .children(
                    [
                        ("development-jobs", "后台任务", Operation::DevelopmentJobs),
                        ("retry-jobs", "重试失败项", Operation::RetryJobs),
                        ("cancel-queued", "取消等待项", Operation::CancelJobs),
                    ]
                    .into_iter()
                    .map(|(id, title, operation)| {
                        Button::new(id)
                            .label(title)
                            .disabled(busy)
                            .on_click(cx.listener(move |this, _, window, cx| {
                                let operation = match operation {
                                    Operation::DevelopmentJobs => Operation::DevelopmentJobs,
                                    Operation::RetryJobs => Operation::RetryJobs,
                                    Operation::CancelJobs => Operation::CancelJobs,
                                    _ => unreachable!(),
                                };
                                this.launch(operation, window, cx);
                            }))
                    }),
                ),
            Page::Archives => bar
                .child(pick("archive", "选择归档", Pick::Archive))
                .child(Input::new(&self.password).w(rems(10.)))
                .child(
                    Button::new("inspect")
                        .label("读取内容")
                        .disabled(busy || self.archive.is_none())
                        .on_click(
                            cx.listener(|this, _, window, cx| this.inspect_archive(window, cx)),
                        ),
                )
                .when(self.archive.is_some() && !self.store.preview, |this| {
                    this.child(pick("extract", "解压到…", Pick::ExtractionFolder))
                })
                .when(!self.store.preview, |this| {
                    this.child(Input::new(&self.archive_level).w(rems(8.)))
                        .child(Input::new(&self.archive_volume).w(rems(7.)))
                        .child(
                            Checkbox::new("strip-macos")
                                .label("排除 macOS 元数据")
                                .checked(self.archive_clean)
                                .on_click(cx.listener(|this, checked, _, cx| {
                                    this.archive_clean = *checked;
                                    cx.notify();
                                })),
                        )
                        .child(
                            Checkbox::new("zip-aes")
                                .label("ZIP 使用 AES")
                                .checked(self.archive_aes)
                                .on_click(cx.listener(|this, checked, _, cx| {
                                    this.archive_aes = *checked;
                                    cx.notify();
                                })),
                        )
                })
                .when(!self.store.preview, |this| {
                    this.children([
                        pick(
                            "compress-zip",
                            "创建 ZIP…",
                            Pick::CompressionFiles(archive::Format::Zip),
                        ),
                        pick(
                            "compress-7z",
                            "创建 7z…",
                            Pick::CompressionFiles(archive::Format::SevenZip),
                        ),
                    ])
                })
                .when(
                    !self.store.preview && !self.incoming_files.is_empty(),
                    |this| {
                        this.child(note(
                            format!("访达已选 {} 项", self.incoming_files.len()),
                            theme,
                        ))
                        .children(
                            [archive::Format::Zip, archive::Format::SevenZip].map(|format| {
                                Button::new(format!("finder-compress-{}", format.extension()))
                                    .label(format!("压缩所选项目为 {}…", format.extension()))
                                    .disabled(busy)
                                    .on_click(cx.listener(move |this, _, window, cx| {
                                        this.confirm_compression(
                                            this.incoming_files.clone(),
                                            format,
                                            window,
                                            cx,
                                        );
                                    }))
                            }),
                        )
                    },
                )
                .when_some(self.archive.as_ref(), |this, path| {
                    this.child(note(path.display().to_string(), theme).truncate())
                }),
            Page::Finder => bar
                .when(!self.finder_selection.is_empty(), |bar| {
                    bar.child(pick(
                        "finder-open-with",
                        "选择应用打开…",
                        Pick::FinderApplication,
                    ))
                    .child(note(
                        format!("访达已选 {} 项", self.finder_selection.len()),
                        theme,
                    ))
                })
                .child({
                    let settings = finder::load(&self.store).unwrap_or_default();
                    Checkbox::new("finder-enabled")
                        .label("启用访达菜单")
                        .checked(settings.enabled)
                        .on_click(cx.listener(|this, on, _, cx| {
                            this.change_finder_settings(|settings| settings.enabled = *on, cx)
                        }))
                })
                .child({
                    let settings = finder::load(&self.store).unwrap_or_default();
                    Checkbox::new("finder-delete-enabled")
                        .label("显示永久删除")
                        .checked(settings.enabled_action("delete-direct"))
                        .disabled(!settings.enabled)
                        .on_click(cx.listener(|this, on, _, cx| {
                            this.change_finder_settings(
                                |settings| {
                                    settings.actions.retain(|action| action != "delete-direct");
                                    if *on {
                                        settings.actions.push("delete-direct".into());
                                    }
                                },
                                cx,
                            )
                        }))
                })
                .child(
                    Button::new("finder-edit")
                        .label("编辑快捷项配置…")
                        .on_click(cx.listener(|this, _, _, cx| {
                            let path = this.store.data.join("finder.json");
                            if !path.exists() {
                                this.change_finder_settings(|_| (), cx);
                            }
                            let _ = std::process::Command::new("/usr/bin/open")
                                .args(["-t", "--"])
                                .arg(path)
                                .spawn();
                        })),
                )
                .child(pick("finder-path", "选择创建位置", Pick::FinderFolder))
                .children(
                    [
                        ("text", "文本"),
                        ("markdown", "Markdown"),
                        ("folder", "文件夹"),
                        ("docx", "Word"),
                        ("xlsx", "Excel"),
                        ("pptx", "PowerPoint"),
                    ]
                    .map(|(kind, title)| {
                        Button::new(kind)
                            .label(title)
                            .disabled(busy || !self.custom || self.store.preview)
                            .on_click(cx.listener(move |this, _, window, cx| {
                                this.launch(Operation::Finder(this.path.clone(), kind), window, cx)
                            }))
                    }),
                )
                .child(location()),
            Page::Fans => bar
                .child(
                    Button::new("fan-install")
                        .label("注册控制服务")
                        .disabled(busy || self.store.preview)
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.launch(Operation::RegisterFan, window, cx)
                        })),
                )
                .child(
                    Button::new("fan-auto")
                        .label("恢复系统自动")
                        .disabled(busy || self.store.preview)
                        .on_click(cx.listener(|this, _, window, cx| {
                            this.launch(
                                Operation::Fan(platform::hardware::FanRequest::Automatic),
                                window,
                                cx,
                            )
                        })),
                )
                .child(Input::new(&self.argument).w(rems(13.)))
                .child(
                    Button::new("fan-fixed")
                        .label("请求固定转速")
                        .disabled(busy || self.store.preview)
                        .on_click(cx.listener(|this, _, window, cx| {
                            if let Ok(rpm @ 1_000..=4_200) =
                                this.argument.read(cx).value().parse::<u16>()
                            {
                                this.confirm(
                                    Operation::Fan(platform::hardware::FanRequest::Fixed(rpm)),
                                    "启用固定转速？",
                                    "控制服务会在温度异常或控制失联后恢复系统自动模式。",
                                    window,
                                    cx,
                                );
                            } else {
                                this.complain("输入 1000 至 4200 之间的整数转速", cx);
                            }
                        })),
                )
                .child(Button::new("fan-status").label("查看控制状态")
                    .disabled(busy || self.store.preview)
                    .on_click(cx.listener(|this, _, window, cx| this.launch(Operation::FanStatus, window, cx))))
                .child(Input::new(&self.fan_start).w(rems(8.)))
                .child(Input::new(&self.fan_end).w(rems(10.)))
                .child(Button::new("fan-curve").label("启用温控曲线").disabled(busy || self.store.preview)
                    .on_click(cx.listener(|this, _, window, cx| {
                        let start = this.fan_start.read(cx).value();
                        let end = this.fan_end.read(cx).value();
                        let start = if start.is_empty() { Some(50) } else { start.parse::<u8>().ok() };
                        let end = if end.is_empty() { Some(75) } else { end.parse::<u8>().ok() };
                        if let (Some(start @ 30..=70), Some(end @ 40..=80)) = (start, end)
                            && end.saturating_sub(start) >= 10
                        {
                            this.confirm(
                                Operation::Fan(platform::hardware::FanRequest::Curve { start, end }),
                                "启用温控曲线？",
                                &format!("{start} °C 开始提速，{end} °C 到达固件上限，最高 4200 RPM。"),
                                window, cx,
                            );
                        } else {
                            this.complain("温度须在 30 至 80 °C，两个阈值至少相差 10 °C", cx);
                        }
                    }))),
            _ => bar,
        };
        controls
            .when(selection > 0 && !self.store.preview, |this| {
                this.child(
                    Button::new("trash-selection")
                        .danger()
                        .disabled(busy)
                        .label(format!("移到废纸篓 · {selection}"))
                        .on_click(
                            cx.listener(|this, _, window, cx| this.trash_selected(window, cx)),
                        ),
                )
            })
            .when(self.page == Page::Files && selection == 2, |this| {
                this.child(
                    Button::new("compare-photos")
                        .label("并排查看")
                        .on_click(cx.listener(|this, _, _, cx| {
                            let Some(report) = this.reports.get(&this.page) else {
                                return;
                            };
                            this.photo_preview = report
                                .selection
                                .iter()
                                .filter_map(|index| {
                                    let path = report.items.get(*index)?.path.clone()?;
                                    let kind =
                                        path.extension()?.to_string_lossy().to_ascii_lowercase();
                                    matches!(kind.as_str(), "jpg" | "jpeg" | "png" | "webp")
                                        .then_some(path)
                                })
                                .collect();
                            if this.photo_preview.len() != 2 {
                                this.complain("请选择两张支持预览的照片", cx);
                            }
                            cx.notify();
                        })),
                )
            })
    }

    fn photos(&self, theme: &Theme, cx: &Context<Self>) -> impl IntoElement {
        div()
            .flex()
            .items_start()
            .gap_3()
            .children(self.photo_preview.iter().map(|path| {
                div()
                    .flex_1()
                    .min_w_0()
                    .rounded_md()
                    .border_1()
                    .border_color(theme.border)
                    .p_2()
                    .child(
                        img(path.clone())
                            .w_full()
                            .h_32()
                            .object_fit(ObjectFit::Contain),
                    )
                    .child(
                        note(
                            path.file_name()
                                .unwrap_or_default()
                                .to_string_lossy()
                                .into_owned(),
                            theme,
                        )
                        .truncate(),
                    )
            }))
            .child(
                Button::new("hide-photo")
                    .ghost()
                    .icon(assets::IconName::X)
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.photo_preview.clear();
                        cx.notify();
                    })),
            )
    }

    fn results(&self, theme: &Theme, cx: &Context<Self>) -> impl IntoElement {
        let report = self.reports.get(&self.page);
        let items = report.map_or(&[][..], |report| report.items.as_slice());
        let offset = report.map_or(0, |report| report.offset);
        let busy = self.job.is_some() || self.pending_confirmation;
        let rows = items
            .iter()
            .enumerate()
            .skip(offset)
            .take(PAGE_SIZE)
            .map(|(index, item)| {
                let mut row = div()
                    .id(("result", index))
                    .flex()
                    .items_center()
                    .gap_3()
                    .px_4()
                    .py_2()
                    .border_b_1()
                    .border_color(theme.border);
                let direct_app = self.page == Page::Apps
                    && !item.context.starts_with("应用本体")
                    && item
                        .path
                        .as_ref()
                        .and_then(|path| path.extension())
                        .is_some_and(|extension| extension == "app");
                if item.candidate.is_some() && !direct_app {
                    row = row.child(
                        Checkbox::new(("select", index))
                            .checked(report.is_some_and(|r| r.selection.contains(&index)))
                            .disabled(busy)
                            .on_click(cx.listener(move |this, checked, _, cx| {
                                let report = this.reports.entry(this.page).or_default();
                                if *checked {
                                    report.selection.insert(index);
                                } else {
                                    report.selection.remove(&index);
                                }
                                cx.notify();
                            })),
                    );
                }
                row.child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .child(Label::new(item.title.clone()).truncate())
                        .child(note(item.context.clone(), theme).truncate()),
                )
                .when_some(item.legacy.clone(), |row, legacy| {
                    let detail = item.context.clone();
                    row.child(
                        Button::new(("legacy", index))
                            .small()
                            .label("迁移旧入口…")
                            .disabled(busy || self.store.preview)
                            .on_click(cx.listener(move |this, _, window, cx| {
                                this.confirm(
                                    Operation::MigrateLegacy(legacy.clone()),
                                    "迁移旧开发环境？",
                                    &detail,
                                    window,
                                    cx,
                                );
                            })),
                    )
                })
                .when_some(item.bytes, |row, bytes| {
                    row.child(note(metrics::capacity(bytes), theme))
                })
                .when_some(
                    item.path
                        .as_ref()
                        .filter(|path| {
                            self.page == Page::Apps
                                && !item.context.starts_with("应用本体")
                                && path.extension().is_some_and(|extension| extension == "app")
                        })
                        .cloned(),
                    |row, path| {
                        row.child(
                            Button::new(("uninstall", index))
                                .small()
                                .label("卸载预览")
                                .disabled(busy)
                                .on_click(cx.listener(move |this, _, window, cx| {
                                    this.launch(Operation::AppPreview(path.clone()), window, cx)
                                })),
                        )
                    },
                )
                .when_some(
                    item.path
                        .as_ref()
                        .filter(|path| {
                            self.page == Page::Startup
                                && path.parent()
                                    == Some(self.store.home.join("Library/LaunchAgents").as_path())
                        })
                        .cloned(),
                    |row, path| {
                        row.children([true, false].map(|enable| {
                            let path = path.clone();
                            let action = if enable { "启用" } else { "停用" };
                            Button::new((
                                if enable {
                                    "enable-agent"
                                } else {
                                    "disable-agent"
                                },
                                index,
                            ))
                            .small()
                            .label(action)
                            .disabled(busy || self.store.preview)
                            .on_click(cx.listener(
                                move |this, _, window, cx| {
                                    this.confirm(
                                        Operation::StartupChange(path.clone(), enable),
                                        &format!("{action}启动项目？"),
                                        &path.display().to_string(),
                                        window,
                                        cx,
                                    );
                                },
                            ))
                        }))
                    },
                )
                .when_some(item.path.clone(), |row, path| {
                    row.child(
                        Button::new(("reveal", index))
                            .small()
                            .ghost()
                            .label("访达")
                            .on_click(cx.listener(move |this, _, _, cx| {
                                if let Err(error) = system::reveal(&path) {
                                    this.complain(error, cx);
                                }
                            })),
                    )
                })
                .when_some(item.restore.clone(), |row, receipt| {
                    row.child(
                        Button::new(("recover", index))
                            .small()
                            .label("恢复")
                            .disabled(busy || self.store.preview)
                            .on_click(cx.listener(move |this, _, window, cx| {
                                this.confirm(
                                    Operation::Restore(receipt.clone()),
                                    "恢复到原位置？",
                                    &receipt.original.display().to_string(),
                                    window,
                                    cx,
                                );
                            })),
                    )
                })
            });
        let body = div()
            .id("work-results")
            .flex_1()
            .min_h_0()
            .overflow_y_scroll()
            .children(rows)
            .when(items.is_empty(), |this| {
                this.flex().items_center().justify_center().child(note(
                    if report.is_some() {
                        "暂无可显示的结果"
                    } else {
                        empty_message(self.page)
                    },
                    theme,
                ))
            });
        div()
            .flex_1()
            .min_h_0()
            .flex()
            .flex_col()
            .rounded_lg()
            .border_1()
            .border_color(theme.border)
            .overflow_hidden()
            .child(body)
            .when(items.len() > PAGE_SIZE, |this| {
                this.child(
                    div()
                        .flex()
                        .justify_between()
                        .items_center()
                        .px_3()
                        .py_2()
                        .border_t_1()
                        .border_color(theme.border)
                        .child(note(
                            format!(
                                "{}–{} / {}",
                                offset + 1,
                                (offset + PAGE_SIZE).min(items.len()),
                                items.len()
                            ),
                            theme,
                        ))
                        .child(
                            div()
                                .flex()
                                .gap_2()
                                .child(
                                    Button::new("previous")
                                        .small()
                                        .label("上一页")
                                        .disabled(offset == 0)
                                        .on_click(cx.listener(|this, _, _, cx| {
                                            if let Some(report) = this.reports.get_mut(&this.page) {
                                                report.offset =
                                                    report.offset.saturating_sub(PAGE_SIZE);
                                            }
                                            cx.notify();
                                        })),
                                )
                                .child(
                                    Button::new("next")
                                        .small()
                                        .label("下一页")
                                        .disabled(offset + PAGE_SIZE >= items.len())
                                        .on_click(cx.listener(|this, _, _, cx| {
                                            if let Some(report) = this.reports.get_mut(&this.page) {
                                                report.offset += PAGE_SIZE;
                                            }
                                            cx.notify();
                                        })),
                                ),
                        ),
                )
            })
    }

    fn settings(&self, theme: &Theme, cx: &Context<Self>) -> impl IntoElement {
        let surface = div()
            .id("settings-content")
            .flex_1()
            .min_h_0()
            .overflow_y_scroll()
            .flex()
            .flex_col()
            .gap_4()
            .p_4()
            .border_1()
            .border_color(theme.border)
            .rounded_lg();
        if self.page == Page::Mouse {
            let mouse = &self.preferences.mouse;
            return surface.child(Label::new("滚动方向").font_weight(FontWeight::SEMIBOLD))
                .children([("enabled", "启用鼠标工具", mouse.enabled), ("horizontal", "反转横向", mouse.reverse_horizontal),
                    ("vertical", "反转纵向", mouse.reverse_vertical), ("smooth-x", "平滑横向", mouse.smooth_horizontal),
                    ("smooth-y", "平滑纵向", mouse.smooth_vertical)].map(|(id, name, on)| {
                        Checkbox::new(id).label(name).checked(on).on_click(cx.listener(move |this, on, _, cx| {
                            let mouse = &mut this.preferences.mouse;
                            match id {
                                "enabled" => mouse.enabled = *on, "horizontal" => mouse.reverse_horizontal = *on,
                                "vertical" => mouse.reverse_vertical = *on, "smooth-x" => mouse.smooth_horizontal = *on,
                                "smooth-y" => mouse.smooth_vertical = *on, _ => (),
                            }
                            this.save(cx);
                        }))
                    }))
                .child(Button::new("mouse-permissions").label("打开辅助功能授权").on_click(|_, _, _| {
                    let _ = std::process::Command::new("/usr/bin/open")
                        .arg("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility").spawn();
                }));
        }
        let preferences = &self.preferences;
        surface
            .child(Label::new("菜单栏指标").font_weight(FontWeight::SEMIBOLD))
            .children(Metric::ALL.into_iter().map(|metric| {
                let position = preferences
                    .metrics
                    .iter()
                    .position(|active| *active == metric);
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(
                        Checkbox::new(metric.abbreviation())
                            .label(metric.title())
                            .checked(position.is_some())
                            .on_click(cx.listener(move |this, checked, _, cx| {
                                if *checked && !this.preferences.metrics.contains(&metric) {
                                    this.preferences.metrics.push(metric);
                                } else if !checked && this.preferences.metrics.len() > 1 {
                                    this.preferences.metrics.retain(|value| *value != metric);
                                }
                                this.save(cx);
                            })),
                    )
                    .when(position.is_some_and(|position| position > 0), |this| {
                        this.child(
                            Button::new(SharedString::from(format!(
                                "up-{}",
                                metric.abbreviation()
                            )))
                            .small()
                            .ghost()
                            .label("上移")
                            .on_click(cx.listener(
                                move |this, _, _, cx| {
                                    let metrics = &mut this.preferences.metrics;
                                    if let Some(index) =
                                        metrics.iter().position(|value| *value == metric)
                                        && index > 0
                                    {
                                        metrics.swap(index, index - 1);
                                    }
                                    this.save(cx);
                                },
                            )),
                        )
                    })
            }))
            .child(
                div()
                    .flex()
                    .gap_2()
                    .items_center()
                    .child(note(
                        format!("更新间隔 {:.0} 秒", preferences.interval),
                        theme,
                    ))
                    .child(
                        Button::new("slower")
                            .small()
                            .label("+")
                            .disabled(preferences.interval >= 10.)
                            .on_click(cx.listener(|this, _, _, cx| {
                                this.preferences.interval =
                                    (this.preferences.interval + 1.).min(10.);
                                this.save(cx);
                            })),
                    )
                    .child(
                        Button::new("faster")
                            .small()
                            .label("−")
                            .disabled(preferences.interval <= 1.)
                            .on_click(cx.listener(|this, _, _, cx| {
                                this.preferences.interval =
                                    (this.preferences.interval - 1.).max(1.);
                                this.save(cx);
                            })),
                    ),
            )
            .child(
                Checkbox::new("menu-labels")
                    .label("显示指标名称")
                    .checked(preferences.show_labels)
                    .on_click(cx.listener(|this, checked, _, cx| {
                        this.preferences.show_labels = *checked;
                        this.save(cx);
                    })),
            )
            .child(
                Checkbox::new("menu-dividers")
                    .label("显示分隔符")
                    .checked(preferences.separators)
                    .on_click(cx.listener(|this, checked, _, cx| {
                        this.preferences.separators = *checked;
                        this.save(cx);
                    })),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_3()
                    .child(Button::new("choose-disk").label("选择菜单栏磁盘").on_click(
                        cx.listener(|this, _, window, cx| this.choose(Pick::Disk, window, cx)),
                    ))
                    .child(note(preferences.disk_path.display().to_string(), theme)),
            )
            .when_some(self.migration.clone(), |this, migration| {
                this.child(note(migration, theme))
            })
    }
}

fn empty_message(page: Page) -> &'static str {
    match page {
        Page::Storage | Page::Files => "选择位置和扫描方式",
        Page::Cleanup | Page::Privacy => "扫描后勾选需要清理的文件",
        Page::Apps => "选择要检查的应用类别",
        Page::History => "读取已记录的清理、卸载和待恢复项",
        Page::Startup => "扫描系统和当前账户的启动项目",
        Page::Development => "检测工具链与终端实际使用的版本",
        Page::Archives => "选择归档查看内容，或选择文件创建压缩包",
        Page::Finder => "选择访达目录后可创建文件",
        Page::Fans => "风扇写入由有权限的控制服务执行",
        _ => "暂无数据",
    }
}

fn finder_selection_summary(paths: &[PathBuf]) -> String {
    let mut displayed = paths
        .iter()
        .take(8)
        .map(|path| path.display().to_string())
        .collect::<Vec<_>>();
    if paths.len() > displayed.len() {
        displayed.push(format!("以及其他 {} 项", paths.len() - displayed.len()));
    }
    displayed.join("\n")
}
