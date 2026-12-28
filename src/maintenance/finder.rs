use std::{
    fs::{File, OpenOptions},
    os::{fd::AsRawFd, unix::fs::OpenOptionsExt},
    path::{Path, PathBuf},
    process::Command,
};

use anyhow::{Context, Result, ensure};

use super::{Cancellation, history::Identity};
use crate::store::Store;

pub struct Visibility {
    entries: Vec<(PathBuf, Identity)>,
    hidden: bool,
}

impl Visibility {
    pub fn preview(paths: &[PathBuf], hidden: bool, store: &Store) -> Result<Self> {
        ensure!(!paths.is_empty(), "没有选中的文件");
        ensure!(!store.preview, "预览模式下不会修改访达项目");
        let entries = paths
            .iter()
            .map(|path| {
                let target = path.canonicalize()?;
                let home = store.home.canonicalize()?;
                ensure!(
                    path == &target
                        && ((target.starts_with(&home)
                            && target != home
                            && !target.starts_with(home.join("Library")))
                            || (target.starts_with("/Volumes") && target.components().count() > 3))
                        && !target.components().any(|part| {
                            matches!(
                                part.as_os_str().to_str(),
                                Some(".Trash" | ".Trashes" | ".git" | "Backups.backupdb")
                            )
                        }),
                    "此位置受保护 · {}",
                    path.display()
                );
                let metadata = target.symlink_metadata()?;
                ensure!(
                    metadata.is_file() || metadata.is_dir(),
                    "所选项目不是文件或目录"
                );
                Ok((target.clone(), Identity::new(&target)?))
            })
            .collect::<Result<_>>()?;
        Ok(Self { entries, hidden })
    }

    pub fn apply(self, cancel: &Cancellation) -> Result<String> {
        let files = self
            .entries
            .iter()
            .map(|(path, identity)| {
                ensure!(
                    path.canonicalize()? == *path,
                    "路径已变化 · {}",
                    path.display()
                );
                let file = OpenOptions::new()
                    .read(true)
                    .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                    .open(path)?;
                ensure!(
                    identity.matches_file(&file),
                    "文件已变化 · {}",
                    path.display()
                );
                Ok(file)
            })
            .collect::<Result<Vec<_>>>()?;
        let mut succeeded = 0;
        let mut failed = Vec::new();
        for (file, (path, _)) in files.iter().zip(self.entries.iter()) {
            cancel.check()?;
            match set_hidden(file, self.hidden) {
                Ok(()) => succeeded += 1,
                Err(error) => failed.push(format!("{} · {error:#}", path.display())),
            }
        }
        if failed.is_empty() {
            Ok(format!("{} 项显示状态已更新", succeeded))
        } else {
            anyhow::bail!(
                "{} 项显示状态已更新，{} 项失败\n{}",
                succeeded,
                failed.len(),
                failed.join("\n")
            );
        }
    }
}

fn set_hidden(file: &File, hidden: bool) -> Result<()> {
    let raw = file.as_raw_fd();
    // The descriptor refers to the exact file whose identity was verified above.
    let mut stat: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(raw, &mut stat) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    let flags = if hidden {
        stat.st_flags | libc::UF_HIDDEN
    } else {
        stat.st_flags & !libc::UF_HIDDEN
    };
    if flags != stat.st_flags && unsafe { libc::fchflags(raw, flags) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok(())
}

pub fn terminal_folder(path: &Path) -> Result<PathBuf> {
    let path = path.canonicalize()?;
    if path.is_dir() {
        return Ok(path);
    }
    Ok(path.parent().context("无法确定所在目录")?.to_owned())
}

pub fn open_terminal(folder: &Path) -> Result<String> {
    ensure!(
        folder.is_dir() && folder.canonicalize()? == folder,
        "目录已变化"
    );
    let status = Command::new("/usr/bin/open")
        .args(["-a", "Terminal", "--"])
        .arg(folder)
        .status()?;
    ensure!(status.success(), "终端无法打开此目录");
    Ok(format!("已在终端打开 {}", folder.display()))
}

pub fn open_with(application: &Path, paths: &[PathBuf]) -> Result<String> {
    let application = application.canonicalize()?;
    ensure!(
        application
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("app"))
            && application.join("Contents/Info.plist").is_file(),
        "请选择 .app 应用"
    );
    ensure!(
        !paths.is_empty() && paths.iter().all(|path| path.is_absolute() && path.exists()),
        "所选项目已变化"
    );
    let status = Command::new("/usr/bin/open")
        .arg("-a")
        .arg(application)
        .arg("--")
        .args(paths)
        .status()?;
    ensure!(status.success(), "所选应用无法打开这些项目");
    Ok(format!("已打开 {} 项", paths.len()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, os::unix::fs::symlink};

    #[test]
    fn visibility_rejects_replaced_files_and_symlinks() -> Result<()> {
        let home = tempfile::tempdir()?;
        let root = home.path().canonicalize()?;
        let store = Store {
            home: root.clone(),
            data: root.join("data"),
            preview: false,
        };
        let report = root.join("report.txt");
        fs::write(&report, "original")?;
        let plan = Visibility::preview(std::slice::from_ref(&report), true, &store)?;
        fs::rename(&report, root.join("previous.txt"))?;
        fs::write(&report, "replacement")?;
        assert!(plan.apply(&Cancellation::default()).is_err());

        let alias = root.join("alias");
        symlink(&report, &alias)?;
        assert!(Visibility::preview(&[alias], true, &store).is_err());
        let plan = Visibility::preview(&[report], true, &store)?;
        assert_eq!(plan.apply(&Cancellation::default())?, "1 项显示状态已更新");
        Ok(())
    }
}
