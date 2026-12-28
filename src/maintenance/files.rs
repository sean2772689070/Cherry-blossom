use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    fs::{self, File, OpenOptions},
    io::Read,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};

use anyhow::{Context, Result, ensure};
use walkdir::WalkDir;

use super::{
    Cancellation, Item,
    history::{Candidate, Purpose},
};

const RESULT_LIMIT: usize = 500;
const PHOTO_LIMIT: usize = 2_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Scan {
    Space,
    Large,
    Old,
    Duplicate,
    Photos,
    Cleanup,
    Privacy,
    Chat,
    ChatCache,
}

pub struct ScanResult {
    pub items: Vec<Item>,
    pub visited: usize,
    pub skipped: usize,
    pub truncated: bool,
}

pub fn scan(
    mode: Scan,
    root: &Path,
    home: &Path,
    days: u64,
    minimum: u64,
    cancel: &Cancellation,
) -> Result<ScanResult> {
    if mode == Scan::Chat {
        return chat_attachments(home, cancel);
    }
    if matches!(mode, Scan::Cleanup | Scan::Privacy | Scan::ChatCache) {
        return scan_policy(mode, home, days, cancel);
    }
    let roots = [root.canonicalize().context("无法打开扫描位置")?];
    let mut result = ScanResult {
        items: Vec::new(),
        visited: 0,
        skipped: 0,
        truncated: false,
    };
    let now = SystemTime::now();
    let age = Duration::from_secs(days.clamp(1, 3_650) * 86_400);
    let expired = |metadata: &fs::Metadata| {
        metadata
            .modified()
            .ok()
            .and_then(|date| now.duration_since(date).ok())
            .is_some_and(|elapsed| elapsed >= age)
    };
    let mut totals = BTreeMap::<PathBuf, u64>::new();
    let mut lengths = HashMap::<u64, Vec<PathBuf>>::new();
    let mut links = HashSet::new();
    let mut photos = Vec::new();

    'roots: for root in roots {
        if root.symlink_metadata().is_err() {
            continue;
        }
        for entry in WalkDir::new(&root)
            .min_depth(1)
            .follow_links(false)
            .same_file_system(true)
            .into_iter()
            .filter_entry(|entry| {
                entry.depth() == 0
                    || (entry.file_name() != ".Trash"
                        && !entry
                            .file_name()
                            .to_string_lossy()
                            .starts_with(".cherry-stage-"))
            })
        {
            cancel.check()?;
            let Ok(entry) = entry else {
                result.skipped += 1;
                continue;
            };
            let path = entry.path();
            let Ok(metadata) = entry.metadata() else {
                result.skipped += 1;
                continue;
            };
            if metadata.is_symlink() || !metadata.is_file() {
                continue;
            }
            result.visited += 1;
            if metadata.nlink() > 1 && !links.insert((metadata.dev(), metadata.ino())) {
                continue;
            }
            let size = metadata.len();
            let selected = match mode {
                Scan::Space => {
                    if let Ok(relative) = path.strip_prefix(&root)
                        && let Some(first) = relative.components().next()
                    {
                        let total = totals.entry(root.join(first)).or_default();
                        *total = total.saturating_add(metadata.blocks().saturating_mul(512));
                    }
                    size >= minimum.max(32 * 1024 * 1024)
                }
                Scan::Large => size >= minimum,
                Scan::Old => size >= minimum && expired(&metadata),
                Scan::Duplicate => {
                    if size >= minimum.max(1) {
                        lengths.entry(size).or_default().push(path.into());
                    }
                    false
                }
                Scan::Photos => {
                    if is_image(path) {
                        if photos.len() == PHOTO_LIMIT {
                            result.truncated = true;
                            break 'roots;
                        }
                        if let Some(signature) = fingerprint(path) {
                            photos.push((path.to_owned(), signature));
                        }
                    }
                    false
                }
                Scan::Cleanup | Scan::Privacy | Scan::Chat | Scan::ChatCache => unreachable!(),
            };
            if selected {
                let purpose = match mode {
                    Scan::Space => None,
                    Scan::Cleanup => Some(Purpose::Cache),
                    Scan::Privacy => Some(Purpose::Privacy),
                    _ => Some(Purpose::UserFile),
                };
                if result.items.len() >= RESULT_LIMIT {
                    result.truncated = true;
                    if let Some((index, smallest)) = result
                        .items
                        .iter()
                        .enumerate()
                        .min_by_key(|(_, item)| item.bytes)
                        && smallest.bytes.is_some_and(|smallest| smallest < size)
                    {
                        result.items[index] = file_item(path, size, "文件", purpose);
                    }
                } else {
                    result.items.push(file_item(path, size, "文件", purpose));
                }
            }
        }
    }
    match mode {
        Scan::Space => {
            let mut groups: Vec<_> = totals.into_iter().collect();
            groups.sort_by_key(|(_, size)| std::cmp::Reverse(*size));
            result.truncated |= groups.len() > 100;
            result
                .items
                .sort_by_key(|item| std::cmp::Reverse(item.bytes));
            let entries = groups
                .into_iter()
                .take(100)
                .map(|(path, size)| file_item(&path, size, "分配空间", None));
            result.items.splice(0..0, entries);
        }
        Scan::Duplicate => {
            let mut groups = Vec::new();
            for (_, paths) in lengths.into_iter().filter(|(_, paths)| paths.len() > 1) {
                let mut matches = BTreeMap::<[u8; 32], Vec<PathBuf>>::new();
                for path in paths {
                    cancel.check()?;
                    match digest(&path, cancel) {
                        Ok(hash) => matches.entry(hash).or_default().push(path),
                        Err(_) => {
                            cancel.check()?;
                            result.skipped += 1;
                        }
                    }
                }
                groups.extend(matches.into_values().filter(|paths| paths.len() > 1));
            }
            for (index, mut group) in groups.into_iter().enumerate() {
                group.sort();
                let mut items = group.into_iter().filter_map(|path| {
                    Some(file_item(
                        &path,
                        path.symlink_metadata().ok()?.len(),
                        &format!("重复组 {}", index + 1),
                        Some(Purpose::UserFile),
                    ))
                });
                extend_limited(&mut result, &mut items);
            }
        }
        Scan::Photos => {
            let mut seen = BTreeSet::new();
            for (index, (path, signature)) in photos.iter().enumerate() {
                cancel.check()?;
                let matches: Vec<_> = photos
                    .iter()
                    .enumerate()
                    .skip(index + 1)
                    .filter_map(|(other, (path, second))| {
                        (signature.1 == second.1 && (signature.0 ^ second.0).count_ones() <= 6)
                            .then_some((other, path))
                    })
                    .collect();
                if matches.is_empty() {
                    continue;
                }
                let mut items = std::iter::once((index, path))
                    .chain(matches)
                    .filter(|(id, _)| seen.insert(*id))
                    .map(|(_, path)| {
                        file_item(
                            path,
                            path.symlink_metadata().map_or(0, |metadata| metadata.len()),
                            &format!("疑似相似组 {}", index + 1),
                            Some(Purpose::UserFile),
                        )
                    });
                extend_limited(&mut result, &mut items);
            }
        }
        _ => result
            .items
            .sort_by_key(|item| std::cmp::Reverse(item.bytes)),
    }
    Ok(result)
}

fn chat_attachments(home: &Path, cancel: &Cancellation) -> Result<ScanResult> {
    let mut result = ScanResult {
        items: Vec::new(),
        visited: 0,
        skipped: 0,
        truncated: false,
    };
    let home = home.canonicalize()?;
    let sources = [
        (
            "微信",
            "Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files",
            ["msg/attach", "msg/file", "msg/video"],
        ),
        (
            "QQ",
            "Library/Containers/com.tencent.qq/Data/Library/Application Support/QQ",
            ["nt_data/Pic", "nt_data/File", "nt_data/Video"],
        ),
    ];
    let mut links = HashSet::new();
    for (app, location, directories) in sources {
        let root = home.join(location);
        if !plain_directory(&root) {
            continue;
        }
        let mut accounts = fs::read_dir(&root)?.collect::<std::io::Result<Vec<_>>>()?;
        accounts.sort_unstable_by_key(|item| item.file_name());
        let mut account_number = 0;
        for account in accounts {
            cancel.check()?;
            let paths = directories
                .iter()
                .zip(["图片与附件", "接收文件", "视频"])
                .map(|(suffix, title)| (account.path().join(suffix), title))
                .filter(|(path, _)| plain_directory(path))
                .collect::<Vec<_>>();
            if paths.is_empty() {
                continue;
            }
            account_number += 1;
            for (path, title) in paths {
                let mut bytes = 0_u64;
                for item in WalkDir::new(&path)
                    .min_depth(1)
                    .follow_links(false)
                    .same_file_system(true)
                {
                    cancel.check()?;
                    let Ok(metadata) = item.and_then(|item| item.metadata()) else {
                        result.skipped += 1;
                        continue;
                    };
                    if !metadata.is_file() {
                        continue;
                    }
                    result.visited += 1;
                    if metadata.nlink() == 1 || links.insert((metadata.dev(), metadata.ino())) {
                        bytes = bytes.saturating_add(metadata.blocks().saturating_mul(512));
                    }
                }
                let mut report = Item::info(
                    format!("{app} 账号 {account_number} · {title}"),
                    "附件分配空间",
                );
                report.path = Some(path);
                report.bytes = Some(bytes);
                result.items.push(report);
            }
        }
    }
    result
        .items
        .sort_by_key(|item| std::cmp::Reverse(item.bytes));
    Ok(result)
}

fn plain_directory(path: &Path) -> bool {
    path.symlink_metadata()
        .is_ok_and(|metadata| metadata.is_dir())
        && path.canonicalize().is_ok_and(|resolved| resolved == path)
}

fn scan_policy(mode: Scan, home: &Path, days: u64, cancel: &Cancellation) -> Result<ScanResult> {
    use super::policy::{self, Category};
    let (category, purpose, days) = match mode {
        Scan::Privacy => (Category::Privacy, Purpose::Privacy, 0),
        Scan::ChatCache => (Category::ChatCache, Purpose::ChatCache, 0),
        _ => (Category::Regenerable, Purpose::Cache, days),
    };
    let owners = policy::active_processes()?;
    let mut result = ScanResult {
        items: Vec::new(),
        visited: 0,
        skipped: 0,
        truncated: false,
    };
    let mut paths = BTreeSet::new();
    for rule in policy::rules(home, category) {
        if !rule
            .root
            .canonicalize()
            .is_ok_and(|actual| actual == rule.root)
        {
            continue;
        }
        if !rule.available(&owners) {
            result.skipped += 1;
            continue;
        }
        for entry in WalkDir::new(&rule.root)
            .min_depth(rule.minimum_depth())
            .max_depth(rule.depth)
            .follow_links(false)
            .same_file_system(true)
        {
            cancel.check()?;
            if result.visited >= 200_000 || result.items.len() >= RESULT_LIMIT {
                result.truncated = true;
                return Ok(result);
            }
            result.visited += 1;
            let Ok(entry) = entry else {
                result.skipped += 1;
                continue;
            };
            let path = entry.path();
            let Ok(metadata) = path.symlink_metadata() else {
                result.skipped += 1;
                continue;
            };
            if rule.matches(path, &metadata, days)
                && rule.verify_content(path).is_ok()
                && paths.insert(path.to_owned())
            {
                result
                    .items
                    .push(file_item(path, metadata.len(), rule.title, Some(purpose)));
            }
        }
    }
    result
        .items
        .sort_by_key(|item| std::cmp::Reverse(item.bytes));
    Ok(result)
}

fn extend_limited(result: &mut ScanResult, items: &mut impl Iterator<Item = Item>) {
    result
        .items
        .extend(items.take(RESULT_LIMIT.saturating_sub(result.items.len())));
    if items.next().is_some() {
        result.truncated = true;
    }
}

fn file_item(path: &Path, size: u64, description: &str, purpose: Option<Purpose>) -> Item {
    let mut item = Item::info(
        path.file_name()
            .unwrap_or(path.as_os_str())
            .to_string_lossy(),
        format!("{description} · {}", path.display()),
    );
    item.bytes = Some(size);
    item.path = Some(path.to_owned());
    item.candidate = purpose.and_then(|purpose| Candidate::capture(path, purpose).ok());
    item
}

fn digest(path: &Path, cancel: &Cancellation) -> Result<[u8; 32]> {
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?;
    let before = file.metadata()?;
    ensure!(before.is_file(), "需要普通文件");
    let mut hash = blake3::Hasher::new();
    let mut buffer = vec![0_u8; 128 * 1024];
    loop {
        cancel.check()?;
        let read = file.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        hash.update(&buffer[..read]);
    }
    let after = file.metadata()?;
    ensure!(
        (before.len(), before.mtime(), before.mtime_nsec())
            == (after.len(), after.mtime(), after.mtime_nsec()),
        "读取期间文件发生变化"
    );
    Ok(*hash.finalize().as_bytes())
}

fn is_image(path: &Path) -> bool {
    path.extension()
        .and_then(|extension| extension.to_str())
        .is_some_and(|extension| {
            ["jpg", "jpeg", "png", "webp"]
                .iter()
                .any(|kind| extension.eq_ignore_ascii_case(kind))
        })
}

fn fingerprint(path: &Path) -> Option<(u64, i32)> {
    let file = File::open(path).ok()?;
    let mut reader = image::ImageReader::new(std::io::BufReader::new(file))
        .with_guessed_format()
        .ok()?;
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(12_000);
    limits.max_image_height = Some(12_000);
    limits.max_alloc = Some(128 * 1024 * 1024);
    reader.limits(limits);
    let image = reader.decode().ok()?;
    let ratio = (16.0 * f64::from(image.width()) / f64::from(image.height())).round() as i32;
    let pixels = image
        .resize_exact(9, 8, image::imageops::FilterType::Triangle)
        .to_luma8();
    let mut bits = 0;
    for y in 0..8 {
        for x in 0..8 {
            bits =
                (bits << 1) | u64::from(pixels.get_pixel(x, y)[0] > pixels.get_pixel(x + 1, y)[0]);
        }
    }
    Some((bits, ratio))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn duplicate_scan_verifies_full_content_and_ignores_links() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        fs::write(root.join("a"), b"ABCD")?;
        fs::write(root.join("b"), b"ABCD")?;
        fs::write(root.join("c"), b"ABCF")?;
        std::os::unix::fs::symlink(root.join("a"), root.join("link"))?;
        let outcome = scan(Scan::Duplicate, root, root, 0, 1, &Cancellation::default())?;
        let names: BTreeSet<_> = outcome
            .items
            .iter()
            .map(|item| item.title.as_str())
            .collect();
        assert_eq!(names, BTreeSet::from(["a", "b"]));
        Ok(())
    }

    #[test]
    fn cancelled_scan_stops_before_emitting_results() -> Result<()> {
        let temp = tempfile::tempdir()?;
        fs::write(temp.path().join("data"), b"data")?;
        let cancel = Cancellation::default();
        cancel.cancel();
        assert!(scan(Scan::Large, temp.path(), temp.path(), 0, 1, &cancel).is_err());
        Ok(())
    }
}
