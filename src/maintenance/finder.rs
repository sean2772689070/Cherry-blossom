use std::{
    fs::{File, OpenOptions},
    os::{fd::AsRawFd, unix::fs::OpenOptionsExt},
    path::{Path, PathBuf},
    process::Command,
};

use anyhow::{Context, Result, ensure};
use cherry_blossom::finder_settings::{FileType, FinderSettings, OpenApp};

use super::{Cancellation, history::Identity};
use crate::store::Store;

pub struct Visibility {
    entries: Vec<(PathBuf, Identity)>,
    hidden: bool,
}

impl Visibility {
    pub fn preview(paths: &[PathBuf], hidden: bool, store: &Store) -> Result<Self> {
        let entries = capture(paths, store)?;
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

fn capture(paths: &[PathBuf], store: &Store) -> Result<Vec<(PathBuf, Identity)>> {
    ensure!(!paths.is_empty(), "没有选中的文件");
    ensure!(!store.preview, "预览模式下不会修改访达项目");
    let home = store.home.canonicalize()?;
    let mut seen = std::collections::HashSet::new();
    let entries = paths
        .iter()
        .map(|path| {
            let target = path.canonicalize()?;
            ensure!(seen.insert(target.clone()), "选择中包含重复项目");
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
    Ok(entries)
}

pub fn load(store: &Store) -> Result<FinderSettings> {
    let path = store.data.join("finder.json");
    match FinderSettings::read(&path) {
        Ok(settings) => Ok(settings),
        Err(error)
            if error
                .downcast_ref::<std::io::Error>()
                .is_some_and(|error| error.kind() == std::io::ErrorKind::NotFound) =>
        {
            Ok(FinderSettings::default())
        }
        Err(error) => Err(error),
    }
}

pub fn save(store: &Store, settings: &FinderSettings) -> Result<()> {
    FinderSettings::decode(&serde_json::to_string(settings)?)?;
    crate::store::write_json(&store.data.join("finder.json"), settings)
}

pub struct PermanentDeletion(Vec<(PathBuf, Identity)>);

impl PermanentDeletion {
    pub fn preview(paths: &[PathBuf], store: &Store) -> Result<Self> {
        ensure!(
            load(store)?.enabled_action("delete-direct"),
            "请先在访达工具设置中启用永久删除"
        );
        let entries = capture(paths, store)?;
        ensure!(
            !entries.iter().any(|(path, _)| entries
                .iter()
                .any(|(other, _)| path != other && path.starts_with(other))),
            "请分别处理父目录与其子项目"
        );
        Ok(Self(entries))
    }

    pub fn apply(self, store: &Store, cancel: &Cancellation) -> Result<String> {
        ensure!(
            !store.preview && load(store)?.enabled_action("delete-direct"),
            "访达永久删除已停用"
        );
        let mut successes = 0;
        let mut failures = Vec::new();
        for (path, identity) in self.0 {
            cancel.check()?;
            match delete_selection(&path, &identity) {
                Ok(()) => successes += 1,
                Err(error) => failures.push(format!("{} · {error:#}", path.display())),
            }
        }
        ensure!(
            failures.is_empty(),
            "已删除 {successes} 项，{} 项未完成\n{}",
            failures.len(),
            failures.join("\n")
        );
        Ok(format!("已永久删除 {successes} 项"))
    }
}

fn delete_selection(path: &Path, identity: &Identity) -> Result<()> {
    use super::history::rename_exclusive;
    let parent = path.parent().context("无法删除卷根目录")?;
    ensure!(
        parent.canonicalize()? == parent && identity.matches(path),
        "项目在确认后发生变化"
    );
    let stage = parent.join(format!(".cherry-delete-{}", uuid::Uuid::new_v4()));
    crate::store::create_private_dir(&stage)?;
    let held = stage.join(path.file_name().context("项目没有文件名")?);
    if let Err(error) = rename_exclusive(path, &held) {
        let _ = std::fs::remove_dir(&stage);
        return Err(error);
    }
    let result = (|| {
        ensure!(identity.matches(&held), "移动期间文件身份发生变化");
        if held.symlink_metadata()?.is_dir() {
            std::fs::remove_dir_all(&held)?;
        } else {
            std::fs::remove_file(&held)?;
        }
        Ok(())
    })();
    if let Err(error) = result {
        rename_exclusive(&held, path)
            .with_context(|| format!("未完成删除，剩余项目保留于 {}", held.display()))?;
        let _ = std::fs::remove_dir(&stage);
        return Err(error);
    }
    let _ = std::fs::remove_dir(stage);
    Ok(())
}

pub fn create_custom(folder: &Path, spec: &FileType) -> Result<PathBuf> {
    use std::io::{Read, Write};
    let folder = folder.canonicalize()?;
    ensure!(folder.is_dir(), "请选择创建目录");
    let ext = spec
        .file_extension
        .trim_start_matches('.')
        .to_ascii_lowercase();
    ensure!(
        (1..=12).contains(&ext.len()) && ext.bytes().all(|byte| byte.is_ascii_alphanumeric()),
        "文件扩展名无效"
    );
    let content = if let Some(path) = spec
        .template_path
        .as_ref()
        .filter(|path| !path.as_os_str().is_empty())
    {
        let template = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path)?;
        ensure!(template.metadata()?.is_file(), "模板不是普通文件");
        let mut data = Vec::new();
        template.take(32_000_001).read_to_end(&mut data)?;
        ensure!(
            !data.is_empty() && data.len() <= 32_000_000,
            "模板为空或超过 32 MB"
        );
        data
    } else {
        match ext.as_str() {
            "docx" => include_bytes!("../../Assets/Templates/Blank.docx").to_vec(),
            "xlsx" => include_bytes!("../../Assets/Templates/Blank.xlsx").to_vec(),
            "pptx" => include_bytes!("../../Assets/Templates/Blank.pptx").to_vec(),
            "json" => b"{}\n".to_vec(),
            "txt" | "md" => Vec::new(),
            _ => anyhow::bail!("此文件类型需要自定义模板"),
        }
    };
    let staging = folder.join(format!(".cherry-create-{}", uuid::Uuid::new_v4()));
    let mut file = crate::store::exclusive_file(&staging)?;
    let result = (|| {
        file.write_all(&content)?;
        file.sync_all()?;
        for number in 1..=1_000 {
            let name = if number == 1 {
                format!("未命名.{ext}")
            } else {
                format!("未命名 {number}.{ext}")
            };
            let path = folder.join(name);
            match std::fs::hard_link(&staging, &path) {
                Ok(()) => return Ok(path),
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => (),
                Err(error) => return Err(error.into()),
            }
        }
        anyhow::bail!("目录已有过多同名文件")
    })();
    let _ = std::fs::remove_file(staging);
    result
}

pub fn launch_configured(app: &OpenApp, paths: &[PathBuf]) -> Result<String> {
    use objc2_app_kit::{NSWorkspace, NSWorkspaceOpenConfiguration};
    use objc2_foundation::{NSArray, NSDictionary, NSString, NSURL};
    let application = app.path.canonicalize()?;
    ensure!(
        application
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("app"))
            && application.join("Contents/Info.plist").is_file(),
        "应用快捷项已失效"
    );
    let application = NSURL::fileURLWithPath(&NSString::from_str(
        application.to_str().context("应用路径格式无效")?,
    ));
    let (send, receive) = std::sync::mpsc::sync_channel(1);
    let config = NSWorkspaceOpenConfiguration::configuration();
    config.setCreatesNewApplicationInstance(app.new_instance);
    let args = app
        .arguments
        .iter()
        .map(|value| NSString::from_str(value))
        .collect::<Vec<_>>();
    config.setArguments(&NSArray::from_retained_slice(&args));
    let (keys, values): (Vec<_>, Vec<_>) = app
        .environment
        .iter()
        .map(|(k, v)| (NSString::from_str(k), NSString::from_str(v)))
        .unzip();
    config.setEnvironment(&NSDictionary::from_retained_objects(
        &keys.iter().map(|key| &**key).collect::<Vec<_>>(),
        &values,
    ));
    let urls = paths
        .iter()
        .map(|path| -> Result<_> {
            ensure!(path.is_absolute() && path.exists(), "所选路径已变化");
            Ok(NSURL::fileURLWithPath(&NSString::from_str(
                path.to_str().context("文件路径格式无效")?,
            )))
        })
        .collect::<Result<Vec<_>>>()?;
    let on_result = block2::RcBlock::new(
        move |_: *mut objc2_app_kit::NSRunningApplication,
              error: *mut objc2_foundation::NSError| {
            let result =
                unsafe { error.as_ref() }.map(|error| error.localizedDescription().to_string());
            let _ = send.try_send(result);
        },
    );
    NSWorkspace::sharedWorkspace().openURLs_withApplicationAtURL_configuration_completionHandler(
        &NSArray::from_retained_slice(&urls),
        &application,
        &config,
        Some(&on_result),
    );
    if let Some(error) = receive
        .recv_timeout(std::time::Duration::from_secs(10))
        .context("等待应用启动超时")?
    {
        anyhow::bail!("{error}");
    }
    Ok(format!("已用 {} 打开 {} 项", app.name, paths.len()))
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
    fn permanent_delete_requires_opt_in_and_a_fresh_identity() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let home = temp.path().canonicalize()?;
        let data = home.join("state");
        crate::store::create_private_dir(&data)?;
        let store = Store {
            home: home.clone(),
            data,
            preview: false,
        };
        let path = home.join("fixture");
        fs::create_dir(&path)?;
        assert!(PermanentDeletion::preview(std::slice::from_ref(&path), &store).is_err());
        let mut config = FinderSettings {
            enabled: true,
            ..FinderSettings::default()
        };
        config.actions.push("delete-direct".into());
        save(&store, &config)?;
        assert!(PermanentDeletion::preview(std::slice::from_ref(&home), &store).is_err());
        let plan = PermanentDeletion::preview(std::slice::from_ref(&path), &store)?;
        fs::rename(&path, home.join("previous"))?;
        fs::create_dir(&path)?;
        assert!(plan.apply(&store, &Cancellation::default()).is_err());
        assert!(path.is_dir());
        fs::write(path.join("details"), b"fixture")?;
        let plan = PermanentDeletion::preview(std::slice::from_ref(&path), &store)?;
        assert_eq!(
            plan.apply(&store, &Cancellation::default())?,
            "已永久删除 1 项"
        );
        assert!(!path.exists());
        assert!(home.join("previous").is_dir());
        Ok(())
    }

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
