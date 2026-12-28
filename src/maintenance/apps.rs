use std::{
    collections::BTreeMap,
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

pub fn app_preferences_exclusive(
    path: &Path,
    bundle: &str,
    home: &Path,
    cancel: &Cancellation,
) -> Result<bool> {
    let mut roots = application_roots(home)?;
    roots.extend([
        "/System/Applications".into(),
        "/System/Library/CoreServices".into(),
    ]);
    if let Some(folder) = path.parent() {
        roots.push(folder.to_owned());
    }
    let mut visited = 0;
    for root in roots {
        let root = match root.canonicalize() {
            Ok(root) => root,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error.into()),
        };
        let mut entries = WalkDir::new(root)
            .min_depth(1)
            .max_depth(5)
            .follow_links(false)
            .same_file_system(true)
            .into_iter();
        while let Some(entry) = entries.next() {
            cancel.check()?;
            let entry = entry?;
            visited += 1;
            ensure!(visited <= 100_000, "应用归属扫描未能完整结束");
            if entry.path() == path
                || !entry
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
            if candidate != path
                && let Some(other) = read_bundle(&candidate)
                && other.bundle == bundle
            {
                return Ok(false);
            }
        }
    }
    Ok(true)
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
    let mut items = Vec::new();
    let mut bundle = Item::info(app.name, format!("应用本体 · {}", path.display()));
    bundle.candidate = Some(Candidate::capture(&path, Purpose::Application)?);
    bundle.path = Some(path.clone());
    items.push(bundle);
    ensure!(
        app.bundle
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b".-_".contains(&byte)),
        "应用标识无法用于核对关联文件"
    );
    if app.bundle.starts_with("com.apple.") {
        return Ok(items);
    }
    let home = store.home.canonicalize()?;
    let preference = home
        .join("Library/Preferences")
        .join(format!("{}.plist", app.bundle));
    if let Ok(metadata) = preference.symlink_metadata()
        && metadata.is_file()
        && !metadata.is_symlink()
    {
        let mut item = Item::info(
            app.bundle.clone(),
            format!("应用偏好 · {}", preference.display()),
        );
        item.path = Some(preference.clone());
        match app_preferences_exclusive(&path, &app.bundle, &home, cancel) {
            Ok(true) => {
                item.candidate = Some(Candidate::app_preference(&preference, &path, app.bundle)?)
            }
            Ok(false) => item.context = "多个安装共享此偏好，已保留".into(),
            Err(error) => {
                cancel.check()?;
                item.context = format!("应用归属无法确认，已保留 · {error:#}");
            }
        }
        items.push(item);
    }
    Ok(items)
}

pub fn bundle_identifier(path: &Path) -> Option<String> {
    read_bundle(path).map(|app| app.bundle)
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
        bundle != "local.sean.MiniCare" && !bundle.starts_with("com.apple."),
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
