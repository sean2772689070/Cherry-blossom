use std::{
    env, fs,
    io::{self, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::{Path, PathBuf},
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use rusqlite::{Connection, OpenFlags, backup::Backup};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use uuid::Uuid;

#[derive(Clone)]
pub struct Store {
    pub home: PathBuf,
    pub data: PathBuf,
    pub preview: bool,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, Hash, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Metric {
    Cpu,
    Memory,
    Network,
    NetworkDown,
    NetworkUp,
    Disk,
    #[serde(rename = "diskio")]
    DiskIo,
    DiskRead,
    DiskWrite,
    Gpu,
    Temperature,
    Fan,
}

impl Metric {
    const LEGACY_ORDER: [Self; 8] = [
        Self::Cpu,
        Self::Memory,
        Self::Network,
        Self::Disk,
        Self::DiskIo,
        Self::Gpu,
        Self::Temperature,
        Self::Fan,
    ];

    pub const ALL: [Self; 10] = [
        Self::Cpu,
        Self::Gpu,
        Self::Memory,
        Self::NetworkDown,
        Self::NetworkUp,
        Self::Disk,
        Self::DiskRead,
        Self::DiskWrite,
        Self::Temperature,
        Self::Fan,
    ];

    pub const RECOMMENDED: [Self; 6] = [
        Self::Cpu,
        Self::Gpu,
        Self::Memory,
        Self::NetworkDown,
        Self::NetworkUp,
        Self::Fan,
    ];

    pub fn overview_group(self) -> Self {
        match self {
            Self::NetworkDown | Self::NetworkUp => Self::Network,
            Self::DiskRead | Self::DiskWrite => Self::DiskIo,
            _ => self,
        }
    }

    pub fn directions(self) -> Option<[Self; 2]> {
        match self {
            Self::Network => Some([Self::NetworkDown, Self::NetworkUp]),
            Self::DiskIo => Some([Self::DiskRead, Self::DiskWrite]),
            _ => None,
        }
    }

    pub fn menu_group(self, compact: bool) -> Self {
        if compact { self.overview_group() } else { self }
    }

    pub fn menu_groups(metrics: impl IntoIterator<Item = Self>, compact: bool) -> Vec<Self> {
        let mut seen = std::collections::HashSet::new();
        metrics
            .into_iter()
            .map(|metric| metric.menu_group(compact))
            .filter(|metric| seen.insert(*metric))
            .collect()
    }

    fn normalize(metrics: Vec<Self>) -> Vec<Self> {
        let mut seen = std::collections::HashSet::new();
        let mut metrics: Vec<_> = metrics
            .into_iter()
            .flat_map(|metric| match metric.directions() {
                Some([first, second]) => [Some(first), Some(second)],
                None => [Some(metric), None],
            })
            .flatten()
            .filter(|metric| seen.insert(*metric))
            .collect();
        if metrics.is_empty() {
            metrics.push(Self::Cpu);
        }
        metrics
    }

    pub fn title(self) -> &'static str {
        match self {
            Self::Cpu => "处理器",
            Self::Memory => "内存",
            Self::Network => "网速",
            Self::NetworkDown => "网络下载",
            Self::NetworkUp => "网络上传",
            Self::Disk => "磁盘容量",
            Self::DiskIo => "磁盘读写",
            Self::DiskRead => "磁盘读取",
            Self::DiskWrite => "磁盘写入",
            Self::Gpu => "图形处理器",
            Self::Temperature => "温度",
            Self::Fan => "风扇转速",
        }
    }

    pub fn abbreviation(self) -> &'static str {
        match self {
            Self::Cpu => "CPU",
            Self::Memory => "MEM",
            Self::Network => "NET",
            Self::NetworkDown => "NET↓",
            Self::NetworkUp => "NET↑",
            Self::Disk => "SSD",
            Self::DiskIo => "I/O",
            Self::DiskRead => "I/O↓",
            Self::DiskWrite => "I/O↑",
            Self::Gpu => "GPU",
            Self::Temperature => "TEMP",
            Self::Fan => "RPM",
        }
    }
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Preferences {
    pub metrics: Vec<Metric>,
    pub interval: f64,
    pub disk_path: PathBuf,
    pub compact_menu_bar: bool,
    pub show_labels: bool,
    pub separators: bool,
    pub maximum_width: f64,
    pub mouse: Mouse,
}

impl Default for Preferences {
    fn default() -> Self {
        Self {
            metrics: Metric::RECOMMENDED.to_vec(),
            interval: 2.0,
            disk_path: "/System/Volumes/Data".into(),
            compact_menu_bar: false,
            show_labels: true,
            separators: true,
            maximum_width: 240.,
            mouse: Mouse::default(),
        }
    }
}

impl Preferences {
    pub fn move_menu_group(&mut self, group: Metric, delta: isize) -> bool {
        let compact = self.compact_menu_bar;
        let mut order = Metric::menu_groups(self.metrics.iter().copied(), compact);
        let Some((source, destination)) = order
            .iter()
            .position(|&item| item == group)
            .and_then(|index| {
                index
                    .checked_add_signed(delta)
                    .map(|destination| (index, destination))
            })
            .filter(|&(_, destination)| destination < order.len())
        else {
            return false;
        };
        order.swap(source, destination);
        self.metrics = order
            .into_iter()
            .flat_map(|group| {
                self.metrics
                    .iter()
                    .copied()
                    .filter(move |metric| metric.menu_group(compact) == group)
            })
            .collect();
        true
    }

    pub fn set_menu_metric(&mut self, metric: Metric, enabled: bool) {
        if enabled == self.metrics.contains(&metric) || (!enabled && self.metrics.len() == 1) {
            return;
        }
        let compact = self.compact_menu_bar;
        let group = metric.menu_group(compact);
        let belongs = |item: &Metric| item.menu_group(compact) == group;
        let index = self
            .metrics
            .iter()
            .position(belongs)
            .unwrap_or(self.metrics.len());
        let mut selected = self
            .metrics
            .iter()
            .copied()
            .filter(belongs)
            .filter(|&item| item != metric)
            .collect::<Vec<_>>();
        if enabled {
            selected.push(metric);
        }
        self.metrics.retain(|item| !belongs(item));
        self.metrics.splice(index..index, selected);
    }
}

pub use crate::platform::mouse::config::Mouse;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PreviousMonitor {
    order: Option<Vec<Metric>>,
    enabled: Option<Vec<Metric>>,
    interval: Option<f64>,
    disk_path: Option<PathBuf>,
    show_labels: Option<bool>,
    separators: Option<bool>,
    maximum_width: Option<f64>,
}

#[derive(Deserialize)]
struct PreviousCompanion {
    mouse: Mouse,
}

#[derive(Default, Deserialize, Serialize)]
pub struct Migration {
    pub saved: Vec<String>,
    pub issues: Vec<String>,
}

impl Store {
    pub fn open(preview: bool) -> Result<Self> {
        let home = env::home_dir().context("无法读取用户主目录")?;
        let data = if preview {
            let path =
                env::temp_dir().join(format!("cherry-preview-{}", unsafe { libc::getuid() }));
            create_private_dir(&path)?;
            path
        } else {
            let path = home.join("Library/Application Support/Cherry blossom");
            create_private_dir(&path)?;
            path
        };
        Ok(Self {
            home,
            data,
            preview,
        })
    }

    pub fn preferences(&self) -> Preferences {
        let mut preferences: Preferences =
            read_json(&self.data.join("preferences.json")).unwrap_or_default();
        preferences.metrics = Metric::normalize(preferences.metrics);
        preferences
    }

    pub fn save_preferences(&self, preferences: &Preferences) -> Result<()> {
        write_json(&self.data.join("preferences.json"), preferences)
    }

    fn import_finder_settings(&self) -> Result<()> {
        let destination = self.data.join("finder.json");
        let source = self.data.join("previous-v1/Tools/finder.json");
        if !destination.exists()
            && source.is_file()
            && let Ok(settings) = cherry_blossom::finder_settings::FinderSettings::read(&source)
        {
            write_json(&destination, &settings)?;
        }
        Ok(())
    }

    pub fn migrate(&self) -> Result<Migration> {
        if self.preview {
            return Ok(Migration::default());
        }
        let report_path = self.data.join("migration-v1.json");
        if report_path.exists() {
            self.import_finder_settings()?;
            return read_json(&report_path);
        }
        let lock = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(self.data.join("migration.lock"))?;
        use std::os::fd::AsRawFd;
        // The open file holds the lock for the duration of the import.
        ensure!(
            unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX) } == 0,
            "无法锁定迁移"
        );
        if report_path.exists() {
            self.import_finder_settings()?;
            return read_json(&report_path);
        }

        let previous = self.home.join("Library/Application Support/MiniCare");
        if !previous.exists() {
            return Ok(Migration::default());
        }
        ensure!(
            previous.symlink_metadata()?.file_type().is_dir(),
            "旧数据目录必须是普通目录"
        );
        let backup = self.data.join("previous-v1");
        create_private_dir(&backup)?;

        let mut report = Migration::default();
        for entry in [
            "monitor.json",
            "fan.json",
            "local-paths.json",
            "Tools",
            "JunkPending",
            "RemovalHistory",
            "Development",
            "DeveloperEnvironments",
            "DevelopmentJobs",
            "DevelopmentMigration",
            "development-updates.json",
            "TargetedCleanup",
        ] {
            preserve(
                &previous.join(entry),
                &backup.join(entry),
                entry,
                &mut report,
            )?;
        }

        let preferences_path = self.data.join("preferences.json");
        if !preferences_path.exists() {
            let mut settings = Preferences::default();
            if let Some(old) = import::<PreviousMonitor>(&backup, "monitor.json", &mut report) {
                if let Some(enabled) = old.enabled {
                    let ordered = old
                        .order
                        .unwrap_or(Metric::LEGACY_ORDER.into())
                        .into_iter()
                        .chain(Metric::LEGACY_ORDER)
                        .chain(Metric::ALL)
                        .filter(|metric| enabled.contains(metric))
                        .collect();
                    settings.metrics = Metric::normalize(ordered);
                }
                settings.interval = old.interval.unwrap_or(2.).clamp(1., 10.);
                settings.disk_path = old.disk_path.unwrap_or(settings.disk_path);
                settings.show_labels = old.show_labels.unwrap_or(settings.show_labels);
                settings.separators = old.separators.unwrap_or(settings.separators);
                settings.maximum_width = old
                    .maximum_width
                    .unwrap_or(settings.maximum_width)
                    .clamp(120., 800.);
            }
            if let Some(old) =
                import::<PreviousCompanion>(&backup, "Tools/companion.json", &mut report)
            {
                settings.mouse = old.mouse;
                settings.mouse.speed = settings.mouse.speed.clamp(0.1, 5.0);
            }
            self.save_preferences(&settings)?;
        }
        let finder_path = self.data.join("finder.json");
        if !finder_path.exists() && backup.join("Tools/finder.json").is_file() {
            match cherry_blossom::finder_settings::FinderSettings::read(
                &backup.join("Tools/finder.json"),
            ) {
                Ok(settings) => write_json(&finder_path, &settings)?,
                Err(error) => report.issues.push(format!("Tools/finder.json · {error:#}")),
            }
        }
        write_json(&report_path, &report)?;
        Ok(report)
    }
}

fn import<T: DeserializeOwned>(backup: &Path, name: &str, report: &mut Migration) -> Option<T> {
    let path = backup.join(name);
    if !path.exists() {
        return None;
    }
    match read_json(&path) {
        Ok(value) => Some(value),
        Err(error) => {
            report.issues.push(format!("{name} · {error:#}"));
            None
        }
    }
}

fn preserve(old: &Path, new: &Path, name: &str, report: &mut Migration) -> Result<()> {
    let metadata = match old.symlink_metadata() {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error.into()),
    };
    if metadata.file_type().is_dir() {
        create_private_dir(new)?;
        for child in fs::read_dir(old)? {
            let child = child?;
            let filename = child.file_name();
            if ["-wal", "-shm"]
                .iter()
                .any(|suffix| filename.to_string_lossy().ends_with(suffix))
            {
                continue;
            }
            preserve(
                &child.path(),
                &new.join(&filename),
                &format!("{name}/{}", filename.to_string_lossy()),
                report,
            )?;
        }
    } else if metadata.is_file() {
        if old
            .extension()
            .is_some_and(|extension| extension == "sqlite")
        {
            if !new.exists() {
                let temporary = new.with_extension(format!("{}.sqlite", Uuid::new_v4()));
                let source = Connection::open_with_flags(old, OpenFlags::SQLITE_OPEN_READ_ONLY)
                    .with_context(|| format!("无法读取旧数据库 {}", old.display()))?;
                source.busy_timeout(Duration::from_secs(2))?;
                let mut target = Connection::open(&temporary)
                    .with_context(|| format!("无法创建迁移数据库 {}", temporary.display()))?;
                Backup::new(&source, &mut target)?.run_to_completion(
                    64,
                    Duration::from_millis(10),
                    None,
                )?;
                target
                    .pragma_update(None, "journal_mode", "DELETE")
                    .context("无法结束迁移数据库的 WAL 模式")?;
                drop(target);
                use std::os::unix::fs::PermissionsExt;
                fs::set_permissions(&temporary, fs::Permissions::from_mode(0o600))?;
                fs::File::open(&temporary)?.sync_all()?;
                fs::rename(temporary, new)?;
            }
        } else if !new.exists() {
            let mut source = fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW)
                .open(old)?;
            let temporary = new.with_extension(format!("{}.tmp", Uuid::new_v4()));
            let mut target = exclusive_file(&temporary)?;
            io::copy(&mut source, &mut target)?;
            target.sync_all()?;
            fs::rename(temporary, new)?;
        }
        report.saved.push(name.to_owned());
    } else {
        report.issues.push(format!("{name} · 已跳过链接或特殊文件"));
    }
    Ok(())
}

pub fn create_private_dir(path: &Path) -> Result<()> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path)?;
    let metadata = path.symlink_metadata()?;
    use std::os::unix::fs::MetadataExt;
    ensure!(
        metadata.file_type().is_dir()
            && metadata.uid() == unsafe { libc::getuid() }
            && metadata.mode() & 0o077 == 0,
        "数据目录需归当前用户独占: {}",
        path.display()
    );
    Ok(())
}

pub fn exclusive_file(path: &Path) -> io::Result<fs::File> {
    fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(path)
}

pub fn read_json<T: DeserializeOwned>(path: &Path) -> Result<T> {
    let source = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?;
    ensure!(
        source.metadata()?.is_file(),
        "不是普通文件: {}",
        path.display()
    );
    Ok(serde_json::from_reader(io::BufReader::new(source))?)
}

pub fn write_json(path: &Path, value: &impl Serialize) -> Result<()> {
    let temporary = path.with_extension(format!("{}.tmp", Uuid::new_v4()));
    let result = (|| {
        let mut file = exclusive_file(&temporary)?;
        serde_json::to_writer_pretty(&mut file, value)?;
        file.write_all(b"\n")?;
        file.sync_all()?;
        fs::rename(&temporary, path)?;
        fs::File::open(path.parent().context("目标缺少父目录")?)?.sync_all()?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(temporary);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compact_directions_keep_their_group_position_when_toggled_and_reordered() {
        use Metric::*;
        let mut prefs = Preferences {
            compact_menu_bar: true,
            metrics: vec![NetworkUp, Cpu, DiskRead, NetworkDown, DiskWrite, Fan],
            ..Preferences::default()
        };
        prefs.set_menu_metric(NetworkUp, false);
        assert_eq!(prefs.metrics, [NetworkDown, Cpu, DiskRead, DiskWrite, Fan]);
        prefs.set_menu_metric(NetworkUp, true);
        assert_eq!(
            prefs.metrics,
            [NetworkDown, NetworkUp, Cpu, DiskRead, DiskWrite, Fan]
        );
        assert!(prefs.move_menu_group(DiskIo, -1));
        assert_eq!(
            prefs.metrics,
            [NetworkDown, NetworkUp, DiskRead, DiskWrite, Cpu, Fan]
        );
        prefs.compact_menu_bar = false;
        assert!(prefs.move_menu_group(DiskWrite, -1));
        assert_eq!(
            prefs.metrics,
            [NetworkDown, NetworkUp, DiskWrite, DiskRead, Cpu, Fan]
        );
    }

    #[test]
    fn splits_legacy_metrics_in_place_and_keeps_independent_directions() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let store = Store {
            home: temp.path().into(),
            data: temp.path().into(),
            preview: false,
        };
        fs::write(
            store.data.join("preferences.json"),
            r#"{"metrics":["diskwrite","cpu","network","diskio","networkup","fan"]}"#,
        )?;
        let mut preferences = store.preferences();
        assert_eq!(
            preferences.metrics,
            [
                Metric::DiskWrite,
                Metric::Cpu,
                Metric::NetworkDown,
                Metric::NetworkUp,
                Metric::DiskRead,
                Metric::Fan
            ]
        );
        preferences.metrics.remove(2);
        store.save_preferences(&preferences)?;
        assert_eq!(store.preferences().metrics, preferences.metrics);
        Ok(())
    }

    #[test]
    fn migration_snapshots_wal_data_and_imports_preferences_only_once() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let home = temp.path().join("home");
        let old = home.join("Library/Application Support/MiniCare");
        create_private_dir(&old.join("RemovalHistory"))?;
        fs::write(
            old.join("monitor.json"),
            r#"{"enabled":["network","cpu"],"order":["network","cpu"],"interval":50}"#,
        )?;
        fs::write(old.join("RemovalHistory/untouched.json"), b"fixture")?;
        std::os::unix::fs::symlink("/dev/null", old.join("RemovalHistory/ignored-link"))?;
        let database = old.join("RemovalHistory/receipts.sqlite");
        let writer = Connection::open(&database)?;
        writer.execute_batch(
            "PRAGMA journal_mode=WAL; CREATE TABLE receipt(id); INSERT INTO receipt VALUES(7);",
        )?;
        let store = Store {
            home,
            data: temp.path().join("new"),
            preview: false,
        };
        create_private_dir(&store.data)?;
        let report = store.migrate()?;
        assert_eq!(
            store.preferences().metrics,
            [Metric::NetworkDown, Metric::NetworkUp, Metric::Cpu]
        );
        assert_eq!(store.preferences().interval, 10.);
        assert!(
            report
                .issues
                .iter()
                .any(|issue| issue.contains("ignored-link"))
        );
        let old_copy = Connection::open_with_flags(
            store
                .data
                .join("previous-v1/RemovalHistory/receipts.sqlite"),
            OpenFlags::SQLITE_OPEN_READ_ONLY,
        )?;
        let id: i64 = old_copy.query_row("SELECT id FROM receipt", [], |row| row.get(0))?;
        assert_eq!(id, 7);
        assert_eq!(
            fs::read(old.join("RemovalHistory/untouched.json"))?,
            b"fixture"
        );
        fs::write(old.join("monitor.json"), r#"{"enabled":["memory"]}"#)?;
        assert_eq!(store.migrate()?.saved, report.saved);
        assert_eq!(
            store.preferences().metrics,
            [Metric::NetworkDown, Metric::NetworkUp, Metric::Cpu]
        );
        Ok(())
    }
}
