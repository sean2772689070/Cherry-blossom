use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
};

use anyhow::{Context, Result, ensure};
use sysinfo::{ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind};
use walkdir::WalkDir;

use super::{
    Cancellation, Item,
    history::{Candidate, Purpose},
};

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Inventory {
    Installed,
    Copies,
    Installers,
    Orphans,
}

struct AppBundle {
    path: PathBuf,
    bundle: String,
    name: String,
    version: String,
}

pub fn inventory(
    mode: Inventory,
    home: &Path,
    custom: Option<&Path>,
    cancel: &Cancellation,
) -> Result<Vec<Item>> {
    let mut roots = application_roots(home)?;
    if let Some(custom) = custom {
        roots.push(custom.canonicalize()?);
    }
    if mode == Inventory::Installers {
        roots.extend([home.join("Downloads"), home.join("Desktop")]);
        return installers(&roots, cancel);
    }

    let mut apps = BTreeMap::<String, Vec<AppBundle>>::new();
    for root in roots {
        if !root.is_dir() {
            continue;
        }
        let mut entries = WalkDir::new(root)
            .min_depth(1)
            .max_depth(5)
            .follow_links(false)
            .into_iter();
        while let Some(entry) = entries.next() {
            cancel.check()?;
            let Ok(entry) = entry else { continue };
            if entry.file_type().is_dir()
                && entry
                    .path()
                    .extension()
                    .is_some_and(|extension| extension == "app")
            {
                entries.skip_current_dir();
                if let Some(bundle) = read_bundle(entry.path()) {
                    let versions = apps.entry(bundle.bundle.clone()).or_default();
                    if !versions.iter().any(|current| current.path == bundle.path) {
                        versions.push(bundle);
                    }
                }
            }
        }
    }
    if mode == Inventory::Orphans {
        return possible_orphans(home, &apps, cancel);
    }
    let mut result = Vec::new();
    for (_, versions) in apps {
        if mode == Inventory::Copies && versions.len() < 2 {
            continue;
        }
        for app in versions {
            let (_, estimate) = size(&app.path, cancel)?;
            let mut entry = Item::info(
                app.name,
                format!("{} · {} · {}", app.version, app.bundle, app.path.display()),
            );
            entry.path = Some(app.path.clone());
            entry.bytes = Some(estimate);
            entry.candidate = Candidate::capture(&app.path, Purpose::Application).ok();
            result.push(entry);
        }
    }
    result.sort_by_cached_key(|item| item.title.to_lowercase());
    Ok(result)
}

fn application_roots(home: &Path) -> Result<Vec<PathBuf>> {
    let mut roots = vec![PathBuf::from("/Applications"), home.join("Applications")];
    for volume in fs::read_dir("/Volumes")? {
        roots.push(volume?.path().join("Applications"));
    }
    Ok(roots)
}

struct Ownership {
    ids: BTreeSet<String>,
    shared: BTreeSet<String>,
}

fn ownership(app: &Path, home: &Path, cancel: &Cancellation) -> Result<Ownership> {
    let ids = bundle_identifiers(app, cancel)?;
    let mut roots = application_roots(home)?;
    roots.extend([
        "/System/Applications".into(),
        "/System/Library/CoreServices".into(),
    ]);
    if let Some(folder) = app.parent() {
        roots.push(folder.to_owned());
    }
    let mut visited = BTreeSet::new();
    let mut shared = BTreeSet::new();
    let mut file_count = 0;
    for root in roots {
        let root = match root.canonicalize() {
            Ok(root) => root,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error.into()),
        };
        let mut entries = WalkDir::new(root)
            .min_depth(1)
            .max_depth(6)
            .follow_links(false)
            .same_file_system(true)
            .into_iter();
        while let Some(entry) = entries.next() {
            cancel.check()?;
            let entry = entry?;
            file_count += 1;
            ensure!(file_count <= 200_000, "应用归属扫描未能完整结束");
            if !entry
                .path()
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("app"))
            {
                continue;
            }
            if entry.file_type().is_dir() {
                entries.skip_current_dir();
            }
            let candidate = entry.path().canonicalize()?;
            if candidate != app && visited.insert(candidate.clone()) {
                let other = bundle_identifiers(&candidate, cancel)?;
                shared.extend(ids.intersection(&other).cloned());
            }
        }
    }
    Ok(Ownership { ids, shared })
}

fn bundle_identifiers(bundle: &Path, cancel: &Cancellation) -> Result<BTreeSet<String>> {
    let main = read_bundle(bundle)
        .with_context(|| format!("无法核实应用元数据 · {}", bundle.display()))?;
    let mut ids = BTreeSet::from([main.bundle]);
    for location in [
        "PlugIns",
        "XPCServices",
        "Library/LoginItems",
        "Library/LaunchServices",
        "Library/SystemExtensions",
        "Frameworks",
        "Helpers",
    ] {
        let directory = bundle.join("Contents").join(location);
        if !directory.is_dir() {
            continue;
        }
        for entry in WalkDir::new(&directory)
            .min_depth(1)
            .max_depth(7)
            .follow_links(false)
        {
            cancel.check()?;
            let entry = entry?;
            if !entry.file_type().is_dir()
                || !entry.path().extension().is_some_and(|ext| {
                    ["app", "appex", "xpc", "systemextension"]
                        .iter()
                        .any(|value| ext.eq_ignore_ascii_case(value))
                })
            {
                continue;
            }
            if let Some(component) = read_bundle(entry.path()) {
                ids.insert(component.bundle);
            } else {
                anyhow::bail!("无法核对应用的嵌入组件 · {}", entry.path().display());
            }
        }
    }
    Ok(ids)
}

const ASSOCIATIONS: &[(&str, &str, &str)] = &[
    ("Caches", "", "缓存"),
    ("Caches", ".ShipIt", "更新缓存"),
    ("Logs", "", "日志"),
    ("Preferences", ".plist", "偏好设置"),
    ("Saved Application State", ".savedState", "保存的窗口状态"),
    ("Application Support", "", "应用支持数据"),
    ("Containers", "", "沙盒容器"),
    ("HTTPStorages", "", "网络存储"),
    ("HTTPStorages", ".binarycookies", "网络 Cookie"),
    ("HTTPStorages", ".binarycookies-wal", "网络 Cookie 日志"),
    ("HTTPStorages", ".binarycookies-shm", "网络 Cookie 索引"),
    ("WebKit", "", "WebKit 数据"),
    ("Application Scripts", "", "应用脚本"),
];

fn valid_identifier(value: &str) -> bool {
    value.contains('.')
        && !value.starts_with('.')
        && !value.starts_with("com.apple.")
        && !value
            .to_ascii_lowercase()
            .starts_with("local.sean.minicare")
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b".-_".contains(&byte))
}

fn container_id(path: &Path) -> Option<String> {
    if !path.symlink_metadata().ok()?.is_dir() {
        return None;
    }
    let info =
        plist::Value::from_file(path.join(".com.apple.containermanagerd.metadata.plist")).ok()?;
    info.as_dictionary()?
        .get("MCMMetadataIdentifier")?
        .as_string()
        .map(str::to_owned)
}

fn related_assets(
    home: &Path,
    ids: &BTreeSet<String>,
    cancel: &Cancellation,
) -> Result<BTreeMap<PathBuf, (String, &'static str)>> {
    let library = home.join("Library");
    let mut assets = BTreeMap::new();
    for id in ids.iter().filter(|id| valid_identifier(id)) {
        for (folder, suffix, kind) in ASSOCIATIONS {
            let path = library.join(folder).join(format!("{id}{suffix}"));
            if path.symlink_metadata().is_ok() {
                assets.insert(path, (id.to_owned(), *kind));
            }
        }
    }
    for (folder, title) in [
        ("Containers", "沙盒容器"),
        ("Preferences/ByHost", "本机偏好"),
    ] {
        let Ok(entries) = fs::read_dir(library.join(folder)) else {
            continue;
        };
        for entry in entries {
            cancel.check()?;
            let entry = entry?;
            let id = if folder == "Containers" {
                container_id(&entry.path())
            } else {
                let file = entry.file_name();
                file.to_str()
                    .and_then(|name| name.strip_suffix(".plist"))
                    .and_then(|name| name.rsplit_once('.'))
                    .filter(|(_, uuid)| uuid::Uuid::parse_str(uuid).is_ok())
                    .map(|(id, _)| id.to_owned())
            };
            if let Some(id) = id.filter(|id| valid_identifier(id) && ids.contains(id)) {
                assets.insert(entry.path(), (id, title));
            }
        }
    }
    Ok(assets)
}

pub(super) fn validate_asset(
    asset: &Path,
    app: &Path,
    id: &str,
    home: &Path,
    cancel: &Cancellation,
) -> Result<bool> {
    if running(app)? || system_components(app, &bundle_identifiers(app, cancel)?).is_some() {
        return Ok(false);
    }
    let owners = ownership(app, home, cancel)?;
    if !owners.ids.contains(id) || owners.shared.contains(id) {
        return Ok(false);
    }
    Ok(related_assets(home, &BTreeSet::from([id.to_owned()]), cancel)?.contains_key(asset))
}

pub(super) fn may_remove_application(app: &Path, cancel: &Cancellation) -> Result<bool> {
    Ok(!running(app)? && system_components(app, &bundle_identifiers(app, cancel)?).is_none())
}

fn system_components(app: &Path, ids: &BTreeSet<String>) -> Option<String> {
    if ["Library/SystemExtensions", "Library/Extensions"]
        .iter()
        .any(|folder| {
            fs::read_dir(app.join("Contents").join(folder))
                .is_ok_and(|mut entries| entries.next().is_some())
        })
    {
        return Some("应用包含系统扩展，需要按原厂流程停用".into());
    }
    for directory in ["/Library/LaunchDaemons", "/Library/LaunchAgents"] {
        let entries = match fs::read_dir(directory) {
            Ok(entries) => entries,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(_) => return Some("系统启动项无法核对".into()),
        };
        for entry in entries
            .flatten()
            .filter(|entry| entry.path().extension().is_some_and(|ext| ext == "plist"))
        {
            let Ok(info) = plist::Value::from_file(entry.path()) else {
                continue;
            };
            let Some(info) = info.as_dictionary() else {
                continue;
            };
            let label = info
                .get("Label")
                .and_then(plist::Value::as_string)
                .unwrap_or_default();
            let program = info
                .get("Program")
                .and_then(plist::Value::as_string)
                .or_else(|| {
                    info.get("ProgramArguments")?
                        .as_array()?
                        .first()?
                        .as_string()
                })
                .unwrap_or_default();
            if ids.iter().any(|id| {
                id == label
                    || label
                        .strip_prefix(id)
                        .is_some_and(|suffix| suffix.starts_with('.'))
            }) || Path::new(program).starts_with(app)
            {
                return Some(format!("发现系统启动项 {label}，需要按原厂流程移除"));
            }
        }
    }
    None
}

fn read_bundle(path: &Path) -> Option<AppBundle> {
    let value = plist::Value::from_file(path.join("Contents/Info.plist")).ok()?;
    let info = value.as_dictionary()?;
    let string = |key| {
        info.get(key)
            .and_then(plist::Value::as_string)
            .map(str::to_owned)
    };
    let bundle = string("CFBundleIdentifier")?;
    let name = string("CFBundleDisplayName")
        .or_else(|| string("CFBundleName"))
        .unwrap_or_else(|| {
            path.file_stem()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned()
        });
    let version = string("CFBundleShortVersionString")
        .or_else(|| string("CFBundleVersion"))
        .unwrap_or_else(|| "未知版本".into());
    Some(AppBundle {
        path: path.canonicalize().ok()?,
        bundle,
        name,
        version,
    })
}

pub fn uninstall_preview(
    path: &Path,
    store: &crate::store::Store,
    cancel: &Cancellation,
) -> Result<Vec<Item>> {
    let path = path.canonicalize()?;
    let app = read_bundle(&path).context("无法确认应用身份")?;
    ensure!(!running(&path)?, "请先退出 {}", app.name);
    ensure!(valid_identifier(&app.bundle), "应用标识受保护或无法核对");
    let home = store.home.canonicalize()?;
    let selected = bundle_identifiers(&path, cancel)?;
    let system_reason = system_components(&path, &selected);
    let owners = ownership(&path, &home, cancel);
    cancel.check()?;
    let mut bundle = Item::info(app.name, format!("应用本体 · {}", path.display()));
    if let Some(reason) = system_reason.as_ref() {
        bundle.context.push_str(&format!(" · {reason}"));
    } else {
        bundle.candidate = Some(Candidate::capture(&path, Purpose::Application)?);
    }
    bundle.path = Some(path.clone());
    let mut items = vec![bundle];
    for (asset, (id, title)) in related_assets(&home, &selected, cancel)? {
        let mut item = Item::info(title, format!("{id} · {}", asset.display()));
        item.path = Some(asset.clone());
        let blocked = match &owners {
            _ if system_reason.is_some() => system_reason.as_deref(),
            Ok(owners) if owners.shared.contains(&id) => Some("其他应用实例或组件共享此标识"),
            Err(_) => Some("应用清单不完整，关联数据已保留"),
            _ if !asset.canonicalize().is_ok_and(|target| target == asset) => {
                Some("路径包含符号链接或无法访问")
            }
            _ => None,
        };
        if let Some(reason) = blocked {
            item.context.push_str(&format!(" · {reason}"));
        } else {
            item.candidate = Candidate::app_asset(&asset, &path, id).ok();
        }
        items.push(item);
    }
    Ok(items)
}

pub fn running(path: &Path) -> Result<bool> {
    let mut system = System::new()?;
    let count = system.refresh_processes_specifics(
        ProcessesToUpdate::All,
        true,
        ProcessRefreshKind::nothing().with_exe(UpdateKind::Always),
    );
    ensure!(count > 0, "无法核对正在运行的应用");
    let bundle = read_bundle(path).context("应用信息无法重新验证")?.bundle;
    ensure!(
        valid_identifier(&bundle),
        "请通过系统访达管理当前正在运行的 Cherry blossom"
    );
    for process in system.processes().values() {
        if let Some(executable) = process.exe()
            && (executable.starts_with(path)
                || executable
                    .canonicalize()
                    .is_ok_and(|exe| exe.starts_with(path)))
        {
            return Ok(true);
        }
    }
    Ok(false)
}

fn possible_orphans(
    home: &Path,
    installed: &BTreeMap<String, Vec<AppBundle>>,
    cancel: &Cancellation,
) -> Result<Vec<Item>> {
    let mut result = Vec::new();
    let root = home.join("Library/Caches");
    for entry in fs::read_dir(root)?.flatten() {
        cancel.check()?;
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with("com.apple.")
            || name.split('.').count() < 3
            || installed.contains_key(&name)
        {
            continue;
        }
        let mut item = Item::info(name, format!("缓存归属待核对 · {}", entry.path().display()));
        item.path = Some(entry.path());
        result.push(item);
    }
    result.sort_by_cached_key(|item| item.title.to_lowercase());
    Ok(result)
}

fn installers(roots: &[PathBuf], cancel: &Cancellation) -> Result<Vec<Item>> {
    let mut result = Vec::new();
    for root in roots {
        for entry in WalkDir::new(root)
            .min_depth(1)
            .max_depth(3)
            .follow_links(false)
            .into_iter()
            .flatten()
        {
            cancel.check()?;
            let path = entry.path();
            if !entry.file_type().is_file()
                || !path.extension().is_some_and(|extension| {
                    ["pkg", "dmg", "mpkg"]
                        .iter()
                        .any(|kind| extension.eq_ignore_ascii_case(kind))
                })
            {
                continue;
            }
            let mut item = Item::info(
                entry.file_name().to_string_lossy(),
                path.display().to_string(),
            );
            item.path = Some(path.into());
            item.bytes = entry.metadata().ok().map(|metadata| metadata.len());
            item.candidate = Candidate::capture(path, Purpose::UserFile).ok();
            result.push(item);
        }
    }
    Ok(result)
}

fn size(path: &Path, cancel: &Cancellation) -> Result<(usize, u64)> {
    let mut count = 0;
    let mut bytes = 0_u64;
    for entry in WalkDir::new(path)
        .follow_links(false)
        .same_file_system(true)
    {
        cancel.check()?;
        if let Ok(entry) = entry
            && entry.file_type().is_file()
        {
            count += 1;
            bytes = bytes.saturating_add(entry.metadata().ok().map_or(0, |value| value.len()));
        }
    }
    Ok((count, bytes))
}
