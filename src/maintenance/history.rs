use std::{
    ffi::CString,
    fs::{self, File},
    io,
    os::{
        fd::AsRawFd,
        unix::{
            ffi::OsStrExt,
            fs::{MetadataExt, OpenOptionsExt},
        },
    },
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, bail, ensure};
use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::{
    platform::system,
    store::{Store, create_private_dir, read_json, write_json},
};

use super::{Cancellation, Item};

#[derive(Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
pub enum Purpose {
    UserFile,
    Cache,
    Application,
    Privacy,
    AppPreference,
    ChatCache,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct Identity {
    device: u64,
    inode: u64,
    mode: u32,
    size: u64,
    mtime: i64,
    mtime_ns: i64,
}

impl Identity {
    pub(super) fn new(path: &Path) -> Result<Self> {
        let metadata = path.symlink_metadata()?;
        ensure!(!metadata.is_symlink(), "路径指向符号链接");
        Ok(Self::from_metadata(&metadata))
    }

    fn from_metadata(metadata: &fs::Metadata) -> Self {
        Self {
            device: metadata.dev(),
            inode: metadata.ino(),
            mode: metadata.mode(),
            size: metadata.size(),
            mtime: metadata.mtime(),
            mtime_ns: metadata.mtime_nsec(),
        }
    }

    pub(super) fn matches_file(&self, file: &File) -> bool {
        file.metadata()
            .is_ok_and(|metadata| *self == Self::from_metadata(&metadata))
    }

    pub(super) fn matches(&self, path: &Path) -> bool {
        Self::new(path).is_ok_and(|other| *self == other)
    }
}

#[derive(Clone, Deserialize, Serialize)]
pub struct Candidate {
    pub path: PathBuf,
    identity: Identity,
    purpose: Purpose,
    owner: Option<(PathBuf, String)>,
}

impl Candidate {
    pub fn capture(path: &Path, purpose: Purpose) -> Result<Self> {
        let identity = Identity::new(path)?;
        let mode = identity.mode & libc::S_IFMT as u32;
        ensure!(
            mode == libc::S_IFREG as u32
                || (purpose == Purpose::Application && mode == libc::S_IFDIR as u32),
            "无法安全移动此类型"
        );
        Ok(Self {
            path: path.to_owned(),
            identity,
            purpose,
            owner: None,
        })
    }

    pub fn app_preference(path: &Path, application: &Path, bundle: String) -> Result<Self> {
        let mut candidate = Self::capture(path, Purpose::AppPreference)?;
        candidate.owner = Some((application.to_owned(), bundle));
        Ok(candidate)
    }

    fn validate(&self, store: &Store, cancel: &Cancellation) -> Result<()> {
        let path = self.path.canonicalize()?;
        ensure!(
            self.path == path && self.identity.matches(&path),
            "对象已变化 · {}",
            self.path.display()
        );
        let home = store.home.canonicalize()?;
        let allowed = match self.purpose {
            Purpose::Cache | Purpose::Privacy | Purpose::ChatCache => {
                use super::policy::Category;
                let category = match self.purpose {
                    Purpose::Cache => Category::Regenerable,
                    Purpose::Privacy => Category::Privacy,
                    Purpose::ChatCache => Category::ChatCache,
                    _ => unreachable!(),
                };
                super::policy::revalidate(&path, &home, category)?;
                true
            }
            Purpose::UserFile => {
                (path.starts_with(&home) || path.starts_with("/Volumes"))
                    && !path.starts_with(home.join("Library"))
                    && !path.starts_with(home.join(".Trash"))
            }
            Purpose::AppPreference => {
                let (application, bundle) = self.owner.as_ref().context("缺少关联应用身份")?;
                let key = format!("{bundle}.plist");
                let known = super::apps::bundle_identifier(application).as_deref() == Some(bundle);
                known
                    && !super::apps::running(application)?
                    && path == home.join("Library/Preferences").join(key)
                    && super::apps::app_preferences_exclusive(application, bundle, &home, cancel)?
            }
            Purpose::Application => {
                path.extension().is_some_and(|extension| extension == "app")
                    && (path.starts_with("/Applications")
                        || path.starts_with(home.join("Applications"))
                        || path.starts_with("/Volumes"))
                    && !crate::maintenance::apps::running(&path)?
            }
        };
        ensure!(
            allowed
                && !path.starts_with(&store.data)
                && !path.components().any(|part| {
                    matches!(
                        part.as_os_str().to_str(),
                        Some(".Trash" | ".Trashes" | ".git" | "Backups.backupdb")
                    )
                }),
            "此位置受保护 · {}",
            path.display()
        );
        Ok(())
    }
}

#[derive(Clone, Deserialize, Serialize)]
pub struct Receipt {
    pub id: Uuid,
    pub original: PathBuf,
    pub held: PathBuf,
    pub identity: Identity,
    pub phase: Phase,
    pub created: u64,
    pub legacy: bool,
}

#[derive(Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
pub enum Phase {
    Prepared,
    Staged,
    Recycled,
    Restored,
}

pub fn recycle(items: &[Candidate], store: &Store, cancel: &Cancellation) -> Result<String> {
    ensure!(!store.preview, "预览模式下仅可读取文件");
    ensure!(!items.is_empty(), "没有选中的项目");
    let root = store.data.join("receipts");
    create_private_dir(&root)?;
    let mut succeeded = 0;
    let mut failed = Vec::new();
    let ordered = items
        .iter()
        .filter(|item| item.purpose != Purpose::Application)
        .chain(
            items
                .iter()
                .filter(|item| item.purpose == Purpose::Application),
        );
    for candidate in ordered {
        cancel.check()?;
        match recycle_one(candidate, store, &root, cancel) {
            Ok(()) => succeeded += 1,
            Err(error) => failed.push(format!("{} · {error:#}", candidate.path.display())),
        }
    }
    if failed.is_empty() {
        Ok(format!("已将 {succeeded} 项移到废纸篓"))
    } else {
        Ok(format!(
            "已移入废纸篓 {succeeded} 项，{} 项未完成。\n{}",
            failed.len(),
            failed.join("\n")
        ))
    }
}

fn recycle_one(
    candidate: &Candidate,
    store: &Store,
    root: &Path,
    cancel: &Cancellation,
) -> Result<()> {
    candidate.validate(store, cancel)?;
    let id = Uuid::new_v4();
    let parent = candidate.path.parent().context("无法移动卷根目录")?;
    let stage = parent.join(format!(".cherry-stage-{id}"));
    let held = stage.join(candidate.path.file_name().context("缺少文件名称")?);
    let journal = root.join(format!("{id}.json"));
    let mut item = Receipt {
        id,
        original: candidate.path.clone(),
        identity: candidate.identity,
        held,
        phase: Phase::Prepared,
        created: now(),
        legacy: false,
    };
    write_json(&journal, &item)?;
    create_private_dir(&stage)?;
    candidate.validate(store, cancel)?;
    rename_exclusive(&item.original, &item.held)?;
    ensure!(
        item.identity.matches(&item.held),
        "暂存对象发生变化，已保留以供人工核对"
    );
    item.phase = Phase::Staged;
    write_json(&journal, &item)?;
    let target = system::recycle(&item.held)?;
    item.identity = Identity::new(&target)?;
    item.held = target;
    item.phase = Phase::Recycled;
    write_json(&journal, &item)?;
    let _ = fs::remove_dir(stage);
    Ok(())
}

pub fn restore(item: &Receipt, store: &Store) -> Result<()> {
    ensure!(!store.preview, "预览模式下仅可读取文件");
    ensure!(item.phase != Phase::Restored, "此项目已经恢复");
    let parent = item.held.parent().context("找不到恢复来源")?;
    ensure!(parent.canonicalize()? == parent, "恢复来源包含链接");
    let secured = trash_path(&item.held, &store.home)
        || (parent.file_name().is_some_and(|name| {
            let name = name.to_string_lossy();
            name.starts_with(".cherry-stage-") || (item.legacy && name.starts_with(".CherryJunk-"))
        }) && parent.parent() == item.original.parent());
    ensure!(
        secured && item.identity.matches(&item.held),
        "恢复来源的身份无法确认"
    );
    let destination = item.original.parent().context("找不到还原目录")?;
    ensure!(
        destination.canonicalize()? == destination && !exists(&item.original)?,
        "原位置有冲突或包含链接"
    );
    let receipt = store
        .data
        .join("receipts")
        .join(format!("{}.json", item.id));
    create_private_dir(receipt.parent().context("记录路径无效")?)?;
    if !receipt.exists() {
        write_json(&receipt, item)?;
    }
    rename_exclusive(&item.held, &item.original)?;
    let mut updated = item.clone();
    updated.phase = Phase::Restored;
    write_json(&receipt, &updated)?;
    if !trash_path(&item.held, &store.home) {
        let _ = fs::remove_dir(parent);
    }
    Ok(())
}

pub fn list(store: &Store) -> Result<Vec<Item>> {
    let mut receipts = Vec::new();
    let root = store.data.join("receipts");
    if root.exists() {
        for file in fs::read_dir(root)? {
            let file = file?;
            if file
                .path()
                .extension()
                .is_some_and(|extension| extension == "json")
            {
                receipts.push(read_json::<Receipt>(&file.path())?);
            }
        }
    }
    let restored: std::collections::HashSet<_> = receipts.iter().map(|entry| entry.id).collect();
    let backup = store.data.join("previous-v1");
    let sqlite = backup.join("RemovalHistory/receipts.sqlite");
    let mut issues = Vec::new();
    if sqlite.exists() {
        match read_previous_database(&sqlite) {
            Ok(rows) => receipts.extend(
                rows.into_iter()
                    .filter(|entry| !restored.contains(&entry.id)),
            ),
            Err(error) => issues.push(Item::info("旧操作记录仍在备份", format!("{error:#}"))),
        }
    }
    let pending = backup.join("JunkPending");
    if pending.is_dir() {
        for file in fs::read_dir(pending)? {
            let file = file?;
            match read_json::<LegacyPending>(&file.path()).and_then(LegacyPending::receipt) {
                Ok(entry) if !restored.contains(&entry.id) => receipts.push(entry),
                Ok(_) => (),
                Err(error) => issues.push(Item::info(
                    "待恢复记录需要人工核对",
                    format!("{} · {error:#}", file.path().display()),
                )),
            }
        }
    }
    receipts.sort_by_key(|receipt| std::cmp::Reverse(receipt.created));
    let mut items = receipts
        .into_iter()
        .map(|receipt| {
            let automatic =
                receipt.phase != Phase::Restored && receipt.identity.matches(&receipt.held);
            let info = match (receipt.phase, automatic) {
                (Phase::Restored, _) => "已恢复",
                (Phase::Recycled, true) => "废纸篓 · 可恢复",
                (Phase::Prepared | Phase::Staged, true) => "暂存 · 可恢复",
                (Phase::Prepared | Phase::Staged, false)
                    if receipt.identity.matches(&receipt.original) =>
                {
                    "原位置已确认"
                }
                _ => "记录已保留 · 来源需人工核对",
            };
            let mut item = Item::info(
                receipt
                    .original
                    .file_name()
                    .unwrap_or_default()
                    .to_string_lossy(),
                format!("{info} · {}", receipt.original.display()),
            );
            item.bytes = Some(receipt.identity.size);
            item.restore = automatic.then_some(receipt);
            item
        })
        .collect::<Vec<_>>();
    items.append(&mut issues);
    Ok(items)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LegacyRow {
    original_path: PathBuf,
    trash_path: Option<PathBuf>,
    identity: LegacyIdentity,
}

#[derive(Deserialize)]
struct LegacyIdentity {
    device: i32,
    inode: u64,
    mode: u32,
    bytes: u64,
    #[serde(alias = "modified")]
    seconds: i64,
    #[serde(alias = "modifiedNanos")]
    nanos: i64,
}

impl LegacyIdentity {
    fn new_identity(self) -> Identity {
        Identity {
            device: u64::from(self.device as u32),
            inode: self.inode,
            mode: self.mode,
            size: self.bytes,
            mtime: self.seconds,
            mtime_ns: self.nanos,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LegacyPending {
    id: Uuid,
    original_path: PathBuf,
    stage_directory: PathBuf,
    created: Option<f64>,
    identity: LegacyIdentity,
    phase: Option<String>,
    trash_path: Option<PathBuf>,
}

impl LegacyPending {
    fn receipt(self) -> Result<Receipt> {
        let held = self.trash_path.unwrap_or_else(|| {
            self.stage_directory
                .join(self.original_path.file_name().unwrap_or_default())
        });
        let phase = match self.phase.as_deref() {
            Some("trashed") => Phase::Recycled,
            Some("staged") => Phase::Staged,
            Some("prepared") | None => Phase::Prepared,
            _ => bail!("未知恢复阶段"),
        };
        Ok(Receipt {
            id: self.id,
            original: self.original_path,
            held,
            identity: self.identity.new_identity(),
            phase,
            created: self
                .created
                .map_or(0, |date| (date + 978_307_200.0).max(0.) as u64),
            legacy: true,
        })
    }
}

fn read_previous_database(path: &Path) -> Result<Vec<Receipt>> {
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let mut statement = db.prepare("SELECT entries.receipt, ordinal, data, entries.restored, receipts.date FROM entries JOIN receipts ON receipts.id=entries.receipt ORDER BY receipts.date DESC")?;
    let mut rows = statement.query([])?;
    let mut result = Vec::new();
    while let Some(row) = rows.next()? {
        let receipt: String = row.get(0)?;
        let ordinal: i64 = row.get(1)?;
        let raw: Vec<u8> = row.get(2)?;
        let restored: bool = row.get(3)?;
        let created: f64 = row.get(4)?;
        let key = blake3::hash(format!("{receipt}/{ordinal}").as_bytes());
        let id = Uuid::from_slice(&key.as_bytes()[..16])?;
        let Ok(decoded) = serde_json::from_slice::<LegacyRow>(&raw) else {
            continue;
        };
        result.push(Receipt {
            id,
            held: decoded.trash_path.unwrap_or_default(),
            original: decoded.original_path,
            identity: decoded.identity.new_identity(),
            legacy: true,
            phase: if restored {
                Phase::Restored
            } else {
                Phase::Recycled
            },
            created: created.max(0.0) as u64,
        });
    }
    Ok(result)
}

fn trash_path(path: &Path, home: &Path) -> bool {
    if path.starts_with(home.join(".Trash")) {
        return true;
    }
    let names: Vec<_> = path
        .components()
        .map(|part| part.as_os_str().to_string_lossy())
        .collect();
    names.len() >= 6
        && names[1] == "Volumes"
        && names[3] == ".Trashes"
        && names[4] == unsafe { libc::getuid() }.to_string()
}

pub fn rename_exclusive(source: &Path, destination: &Path) -> Result<()> {
    rename(source, destination, libc::RENAME_EXCL)
}

pub fn swap(source: &Path, destination: &Path) -> Result<()> {
    rename(source, destination, libc::RENAME_SWAP)
}

fn rename(source: &Path, destination: &Path, flags: u32) -> Result<()> {
    let parent = |path: &Path| -> Result<File> {
        let parent = path.parent().context("路径缺少父目录")?;
        ensure!(parent.canonicalize()? == parent, "路径包含链接");
        Ok(fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(parent)?)
    };
    let name = |path: &Path| -> Result<CString> {
        Ok(CString::new(
            path.file_name().context("路径缺少名称")?.as_bytes(),
        )?)
    };
    let (from_dir, to_dir) = (parent(source)?, parent(destination)?);
    let (from, to) = (name(source)?, name(destination)?);
    // The directory handles pin both parents for the requested atomic rename.
    let status = unsafe {
        libc::renameatx_np(
            from_dir.as_raw_fd(),
            from.as_ptr(),
            to_dir.as_raw_fd(),
            to.as_ptr(),
            flags,
        )
    };
    if status != 0 {
        return Err(io::Error::last_os_error().into());
    }
    Ok(())
}

fn exists(path: &Path) -> Result<bool> {
    match path.symlink_metadata() {
        Ok(_) => Ok(true),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error.into()),
    }
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn restore_requires_same_object_and_will_not_overwrite() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let home = temp.path().canonicalize()?;
        let stage = home.join(".cherry-stage-test");
        create_private_dir(&stage)?;
        let store = Store {
            home: home.clone(),
            data: home.join("data"),
            preview: false,
        };
        create_private_dir(&store.data)?;
        let held = stage.join("note");
        let original = home.join("note");
        fs::write(&held, b"fixture")?;
        let record = Receipt {
            id: Uuid::new_v4(),
            original: original.clone(),
            held: held.clone(),
            identity: Identity::new(&held)?,
            phase: Phase::Staged,
            created: now(),
            legacy: false,
        };
        fs::write(&original, b"collision")?;
        assert!(restore(&record, &store).is_err());
        assert_eq!(fs::read(&original)?, b"collision");
        assert_eq!(fs::read(&held)?, b"fixture");
        fs::remove_file(&original)?;
        restore(&record, &store)?;
        assert_eq!(fs::read(&original)?, b"fixture");
        assert!(list(&store)?[0].restore.is_none());
        Ok(())
    }

    #[test]
    fn cleanup_does_not_confuse_a_document_with_regenerable_cache() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let home = temp.path().canonicalize()?;
        let store = Store {
            home: home.clone(),
            data: home.join("data"),
            preview: false,
        };
        let location = home.join("Library/Caches");
        fs::create_dir_all(&location)?;
        let path = location.join("important.txt");
        fs::write(&path, b"personal data")?;
        assert!(
            Candidate::capture(&path, Purpose::Cache)?
                .validate(&store, &Cancellation::default())
                .is_err()
        );
        Ok(())
    }
}
