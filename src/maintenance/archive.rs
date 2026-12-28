mod codec;

use std::{
    ffi::{CStr, CString, c_char, c_int, c_void},
    fs::{self, File},
    io::Write,
    os::unix::ffi::OsStrExt,
    path::{Component, Path, PathBuf},
    ptr::{self, NonNull},
};

use anyhow::{Context, Result, bail, ensure};
use uuid::Uuid;

use crate::store::{create_private_dir, exclusive_file};

use super::{
    Cancellation, Item,
    history::{Identity, rename_exclusive, swap},
};

const MAX_FILES: usize = 100_000;
const MAX_EXPANDED: u64 = 100 * 1024 * 1024 * 1024;

#[link(name = "archive")]
unsafe extern "C" {
    fn archive_read_new() -> *mut c_void;
    fn archive_read_support_filter_all(archive: *mut c_void) -> c_int;
    fn archive_read_support_format_all(archive: *mut c_void) -> c_int;
    fn archive_read_add_passphrase(archive: *mut c_void, phrase: *const c_char) -> c_int;
    fn archive_read_open_filename(archive: *mut c_void, name: *const c_char, block: usize)
    -> c_int;
    fn archive_read_next_header(archive: *mut c_void, header: *mut *mut c_void) -> c_int;
    fn archive_read_data(archive: *mut c_void, block: *mut c_void, size: usize) -> isize;
    fn archive_read_free(archive: *mut c_void) -> c_int;
    fn archive_error_string(archive: *mut c_void) -> *const c_char;
    fn archive_entry_pathname(header: *mut c_void) -> *const c_char;
    fn archive_entry_filetype(header: *mut c_void) -> u16;
    fn archive_entry_hardlink(header: *mut c_void) -> *const c_char;
    fn archive_entry_symlink(header: *mut c_void) -> *const c_char;
    fn archive_entry_size(header: *mut c_void) -> i64;
}

struct Reader(NonNull<c_void>);

impl Reader {
    fn open(path: &Path, password: Option<&str>) -> Result<Self> {
        let file = CString::new(path.as_os_str().as_bytes())?;
        let password = password.map(CString::new).transpose()?;
        // The archive handle is owned by Reader and freed on all exit paths.
        unsafe {
            let reader = Self(NonNull::new(archive_read_new()).context("无法分配归档读取器")?);
            let raw = reader.0.as_ptr();
            reader.check(archive_read_support_filter_all(raw))?;
            reader.check(archive_read_support_format_all(raw))?;
            if let Some(password) = password {
                reader.check(archive_read_add_passphrase(raw, password.as_ptr()))?;
            }
            reader.check(archive_read_open_filename(raw, file.as_ptr(), 128 * 1024))?;
            Ok(reader)
        }
    }

    fn check(&self, code: c_int) -> Result<()> {
        if code >= 0 {
            return Ok(());
        }
        // libarchive owns this string until the next operation on the handle.
        let message = unsafe {
            archive_error_string(self.0.as_ptr())
                .as_ref()
                .map(|ptr| CStr::from_ptr(ptr).to_string_lossy().into_owned())
        };
        bail!(
            "{}",
            message.unwrap_or_else(|| format!("归档读取失败 ({code})"))
        )
    }

    fn next(&self) -> Result<Option<(PathBuf, bool, u64)>> {
        // The entry pointer is valid until the next header read. Copy its data.
        unsafe {
            let mut header = ptr::null_mut();
            let code = archive_read_next_header(self.0.as_ptr(), &mut header);
            if code == 1 {
                return Ok(None);
            }
            self.check(code)?;
            ensure!(!header.is_null(), "缺少归档条目");
            let path = archive_entry_pathname(header);
            ensure!(!path.is_null(), "归档条目缺少名称");
            let bytes = CStr::from_ptr(path).to_bytes();
            let path = Path::new(std::ffi::OsStr::from_bytes(bytes));
            let kind = archive_entry_filetype(header) as u32;
            let directory = kind == libc::S_IFDIR as u32;
            ensure!(
                (directory || kind == libc::S_IFREG as u32)
                    && archive_entry_hardlink(header).is_null()
                    && archive_entry_symlink(header).is_null(),
                "归档条目含链接或特殊文件 · {}",
                path.display()
            );
            let safe = relative_path(path)?;
            let size = u64::try_from(archive_entry_size(header)).context("归档条目尺寸未知")?;
            Ok(Some((safe, directory, size)))
        }
    }

    fn copy(&self, output: &mut File, budget: &mut u64, cancel: &Cancellation) -> Result<()> {
        let mut buffer = vec![0_u8; 128 * 1024];
        loop {
            cancel.check()?;
            // buffer remains writable for the complete synchronous read.
            let bytes = unsafe {
                archive_read_data(self.0.as_ptr(), buffer.as_mut_ptr().cast(), buffer.len())
            };
            if bytes == 0 {
                return Ok(());
            }
            if bytes < 0 {
                self.check(bytes as c_int)?;
            }
            *budget = budget
                .checked_sub(bytes as u64)
                .context("解压超过 100 GiB 上限")?;
            output.write_all(&buffer[..bytes as usize])?;
        }
    }
}

impl Drop for Reader {
    fn drop(&mut self) {
        // This handle was allocated by archive_read_new.
        unsafe {
            archive_read_free(self.0.as_ptr());
        }
    }
}

fn relative_path(path: &Path) -> Result<PathBuf> {
    let mut safe = PathBuf::new();
    for part in path.components() {
        match part {
            Component::Normal(name) => safe.push(name),
            Component::CurDir => (),
            _ => bail!("归档路径超出解压目录 · {}", path.display()),
        }
    }
    Ok(safe)
}

pub fn inspect(path: &Path, password: Option<&str>, cancel: &Cancellation) -> Result<Vec<Item>> {
    if codec::needs_codec(path) {
        return Ok(codec::list(&codec::binary()?, path, password, cancel)?
            .into_iter()
            .map(|entry| archive_item(&entry.path, entry.directory, entry.bytes))
            .collect());
    }
    let reader = Reader::open(path, password)?;
    let mut result = Vec::new();
    let mut total = 0_u64;
    while let Some((path, directory, bytes)) = reader.next()? {
        cancel.check()?;
        if path.as_os_str().is_empty() && directory {
            continue;
        }
        total = total.checked_add(bytes).context("归档尺寸过大")?;
        ensure!(
            result.len() < MAX_FILES && total <= MAX_EXPANDED,
            "归档超出安全处理上限"
        );
        result.push(archive_item(&path, directory, bytes));
    }
    Ok(result)
}

fn archive_item(path: &Path, directory: bool, bytes: u64) -> Item {
    let mut item = Item::info(
        path.display().to_string(),
        if directory { "目录" } else { "文件" },
    );
    item.bytes = Some(bytes);
    item
}

pub struct Destination {
    path: PathBuf,
    existing: Option<Identity>,
}

impl Destination {
    pub fn preview(archive: &Path, output: &Path) -> Result<Self> {
        let root = output.canonicalize()?;
        let name = if archive.extension().is_some_and(|suffix| suffix == "001") {
            archive
                .file_stem()
                .and_then(|stem| Path::new(stem).file_stem())
        } else {
            archive.file_stem()
        };
        let path = root.join(name.context("归档缺少文件名")?);
        let existing = match path.symlink_metadata() {
            Ok(metadata) => {
                ensure!(
                    metadata.file_type().is_dir(),
                    "目标存在且不是普通目录 · {}",
                    path.display()
                );
                Some(Identity::new(&path)?)
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
            Err(error) => return Err(error.into()),
        };
        Ok(Self { path, existing })
    }

    pub fn confirmation(&self) -> String {
        if self.existing.is_some() {
            format!(
                "替换目录 {}。原目录会保留在同级备份中。",
                self.path.display()
            )
        } else {
            format!("归档将解压到独立目录 {}。", self.path.display())
        }
    }
}

pub struct Extraction {
    pub path: PathBuf,
    pub previous: Option<PathBuf>,
}

pub fn extract(
    path: &Path,
    destination: Destination,
    password: Option<&str>,
    cancel: &Cancellation,
) -> Result<Extraction> {
    let root = destination.path.parent().context("解压位置无效")?;
    let replaced = std::cell::Cell::new(false);
    let stage = root.join(format!(".cherry-extract-{}", Uuid::new_v4()));
    create_private_dir(&stage)?;
    let result = (|| {
        if codec::needs_codec(path) {
            let codec = codec::binary()?;
            for entry in codec::list(&codec, path, password, cancel)? {
                cancel.check()?;
                let output = stage.join(&entry.path);
                if entry.directory {
                    create_private_dir(&output)?;
                } else {
                    create_private_dir(output.parent().context("归档条目缺少父目录")?)?;
                    let file = exclusive_file(&output)?;
                    codec::extract_file(&codec, path, &entry, &file, password, cancel)?;
                    file.sync_all()?;
                }
            }
        } else {
            let reader = Reader::open(path, password)?;
            let mut remaining = MAX_EXPANDED;
            let mut count = 0;
            while let Some((path, directory, size)) = reader.next()? {
                cancel.check()?;
                if path.as_os_str().is_empty() && directory {
                    continue;
                }
                count += 1;
                ensure!(
                    count <= MAX_FILES && size <= remaining,
                    "归档超出安全处理上限"
                );
                let entry = stage.join(path);
                if directory {
                    create_private_dir(&entry)?;
                } else {
                    create_private_dir(entry.parent().context("归档条目缺少父目录")?)?;
                    let mut file = exclusive_file(&entry)?;
                    reader.copy(&mut file, &mut remaining, cancel)?;
                    file.sync_all()?;
                }
            }
        }
        cancel.check()?;
        let previous = if let Some(existing) = destination.existing {
            ensure!(
                existing.matches(&destination.path),
                "预览之后原目录发生了变化"
            );
            swap(&stage, &destination.path)?;
            replaced.set(true);
            if !existing.matches(&stage) {
                if swap(&stage, &destination.path).is_ok() {
                    replaced.set(false);
                }
                bail!("替换期间原目录身份变化，暂存目录保留于 {}", stage.display());
            }
            let name = destination
                .path
                .file_name()
                .context("目标缺少名称")?
                .to_string_lossy();
            let backup = root.join(format!("{name} 备份-{}", Uuid::new_v4()));
            rename_exclusive(&stage, &backup)
                .with_context(|| format!("已成功解压，原目录保留于 {}", stage.display()))?;
            Some(backup)
        } else {
            rename_exclusive(&stage, &destination.path)?;
            None
        };
        Ok(Extraction {
            path: destination.path.clone(),
            previous,
        })
    })();
    if result.is_err() && !replaced.get() {
        let _ = fs::remove_dir_all(stage);
    }
    result
}

#[derive(Clone, Copy)]
pub enum Format {
    Zip,
    SevenZip,
}

impl Format {
    pub const fn extension(self) -> &'static str {
        match self {
            Self::Zip => "zip",
            Self::SevenZip => "7z",
        }
    }
}

pub struct Compression {
    pub format: Format,
    pub password: Option<String>,
    pub level: u8,
    pub volume_mib: Option<u32>,
    pub exclude_metadata: bool,
    pub zip_aes: bool,
}

pub fn compress(
    paths: &[PathBuf],
    output: &Path,
    options: Compression,
    cancel: &Cancellation,
) -> Result<PathBuf> {
    use std::process::Command;
    ensure!(options.level <= 9, "压缩级别须在 0 至 9 之间");
    ensure!(
        options
            .volume_mib
            .is_none_or(|size| (1..=100_000).contains(&size)),
        "分卷大小须在 1 至 100,000 MiB 之间"
    );
    let selected = paths.first().context("未选择归档内容")?;
    let folder = selected.parent().context("选择位置无效")?.canonicalize()?;
    let output = output.canonicalize()?;
    let mut count = 0;
    for path in paths {
        ensure!(
            path.canonicalize()? == *path
                && path.parent() == Some(&folder)
                && !output.starts_with(path),
            "所选项目必须在同一目录中，且不能包含归档输出位置"
        );
        for entry in walkdir::WalkDir::new(path)
            .follow_links(false)
            .same_file_system(true)
        {
            cancel.check()?;
            let entry = entry?;
            ensure!(
                (entry.file_type().is_dir() || entry.file_type().is_file()) && count < MAX_FILES,
                "归档含链接、特殊文件或超出项目上限 · {}",
                entry.path().display()
            );
            count += 1;
        }
    }
    let stage = output.join(format!(".cherry-compress-{}", Uuid::new_v4()));
    create_private_dir(&stage)?;
    let result = (|| {
        let name = paths[0].file_name().context("缺少名称")?;
        let extension = options.format.extension();
        let mut name = name.to_os_string();
        name.push(format!(".{extension}"));
        let target = output.join(&name);
        ensure!(!target.exists(), "目标已存在 · {}", target.display());
        let staged = stage.join(&name);
        let codec = codec::binary()?;
        let password = options.password.as_deref();
        let mut command = Command::new(&codec);
        command
            .current_dir(&folder)
            .args(["a", "-sse", "-snl", "-mmt=2"])
            .arg(format!("-t{extension}"))
            .arg(format!("-mx={}", options.level));
        if matches!(options.format, Format::SevenZip) && options.level != 0 {
            command.arg("-md=32m");
        }
        if options.exclude_metadata {
            command.args(["-xr!.DS_Store", "-xr!__MACOSX", "-xr!._*"]);
        }
        if let Some(volume) = options.volume_mib {
            command.arg(format!("-v{volume}m"));
        }
        if password.is_some() {
            command.arg("-p");
            if matches!(options.format, Format::SevenZip) {
                command.arg("-mhe=on");
            } else {
                command.arg(if options.zip_aes {
                    "-mem=AES256"
                } else {
                    "-mem=ZipCrypto"
                });
            }
        }
        command.arg("-spd").arg("--").arg(&staged).args(
            paths
                .iter()
                .filter_map(|path| path.file_name())
                .map(|name| Path::new(".").join(name)),
        );
        codec::run(&mut command, password, None, MAX_EXPANDED, cancel)?;
        let first = if options.volume_mib.is_some() {
            let mut first = staged.as_os_str().to_owned();
            first.push(".001");
            PathBuf::from(first)
        } else {
            staged
        };
        codec::run(
            Command::new(&codec)
                .args(["t", "-mmt=2", "-bso0", "-bsp0", "--"])
                .arg(&first),
            password,
            None,
            MAX_EXPANDED,
            cancel,
        )?;
        inspect(&first, password, cancel)?;
        commit_volumes(&stage, &output, &first, cancel)
    })();
    let _ = fs::remove_dir_all(&stage);
    result
}

fn commit_volumes(
    stage: &Path,
    output: &Path,
    first: &Path,
    cancel: &Cancellation,
) -> Result<PathBuf> {
    let mut pieces = fs::read_dir(stage)?.collect::<std::io::Result<Vec<_>>>()?;
    pieces.sort_unstable_by_key(|file| file.file_name());
    ensure!(!pieces.is_empty(), "压缩未生成输出");
    let mut moved = Vec::new();
    let result = (|| {
        for file in pieces {
            cancel.check()?;
            ensure!(file.file_type()?.is_file(), "压缩输出含未知文件类型");
            let identity = Identity::new(&file.path())?;
            let destination = output.join(file.file_name());
            fs::hard_link(file.path(), &destination)
                .with_context(|| format!("未覆盖同名归档 · {}", destination.display()))?;
            moved.push((destination, identity));
        }
        Ok(output.join(first.file_name().context("归档缺少文件名")?))
    })();
    if result.is_err() {
        for (piece, identity) in moved {
            if identity.matches(&piece) {
                let _ = fs::remove_file(piece);
            }
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    #[test]
    fn encrypted_zip_and_split_7z_round_trip_with_bundled_codec() -> Result<()> {
        if std::env::var_os("CHERRY_TEST_7ZZ").is_none() {
            return Ok(());
        }
        let cancel = Cancellation::default();
        let fixture = tempfile::tempdir()?;
        let root = fixture.path().canonicalize()?;
        let source = root.join("项目");
        let output = root.join("staged");
        fs::create_dir(&source)?;
        fs::create_dir(&output)?;
        let expected: Vec<_> = (0..1_300_000)
            .scan(9_u32, |state, _| {
                *state = state.wrapping_mul(1664525).wrapping_add(1013904223);
                Some((*state >> 24) as u8)
            })
            .collect();
        let filename = "资料 [最终].bin";
        fs::write(source.join(filename), &expected)?;
        fs::write(source.join(".DS_Store"), b"skip")?;
        for (format, volume) in [
            (Format::Zip, None),
            (Format::Zip, Some(1)),
            (Format::SevenZip, Some(1)),
        ] {
            let target = tempfile::tempdir_in(&output)?;
            let target = target.path().canonicalize()?;
            let input = compress(
                std::slice::from_ref(&source),
                &target,
                Compression {
                    format,
                    password: Some("fixture passphrase".into()),
                    level: 0,
                    volume_mib: volume,
                    exclude_metadata: true,
                    zip_aes: true,
                },
                &cancel,
            )?;
            if volume.is_some() {
                assert!(input.extension().is_some_and(|part| part == "001"));
                assert_eq!(fs::read_dir(&target)?.count(), 2);
            }
            let result = extract(
                &input,
                Destination::preview(&input, &target)?,
                Some("fixture passphrase"),
                &cancel,
            )?;
            assert_eq!(fs::read(result.path.join("项目").join(filename))?, expected);
            assert!(!result.path.join("项目/.DS_Store").exists());
            let incorrect = extract(
                &input,
                Destination::preview(&input, &target)?,
                Some("incorrect"),
                &cancel,
            );
            assert!(incorrect.is_err());
            assert!(result.path.join("项目").join(filename).is_file());
        }
        Ok(())
    }

    #[test]
    fn rejects_outside_paths() {
        assert!(relative_path(Path::new("../outside")).is_err());
        assert!(relative_path(Path::new("/absolute")).is_err());
        assert!(relative_path(Path::new("inside/../../outside")).is_err());
        assert_eq!(
            relative_path(Path::new("./inside/report")).unwrap(),
            PathBuf::from("inside/report")
        );
    }

    #[test]
    fn verified_extraction_does_not_overwrite_existing_destination() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path().canonicalize()?;
        fs::write(root.join("document.txt"), b"sample")?;
        let input = root.join("archive.tar");
        let status = Command::new("/usr/bin/tar")
            .current_dir(&root)
            .arg("-cf")
            .arg(&input)
            .arg("document.txt")
            .status()?;
        assert!(status.success());
        let cancel = Cancellation::default();
        let info = inspect(&input, None, &cancel)?;
        assert_eq!(info[0].title, "document.txt");
        let before = Destination::preview(&input, &root)?;
        let same_preview = Destination::preview(&input, &root)?;
        let output = extract(&input, before, None, &cancel)?;
        assert_eq!(fs::read(output.path.join("document.txt"))?, b"sample");
        assert!(extract(&input, same_preview, None, &cancel).is_err());
        fs::write(output.path.join("previous.txt"), b"retain this")?;
        let replacement = Destination::preview(&input, &root)?;
        let output = extract(&input, replacement, None, &cancel)?;
        let backup = output.previous.context("missing previous directory")?;
        assert_eq!(fs::read(backup.join("previous.txt"))?, b"retain this");
        assert!(output.path.join("document.txt").is_file());
        Ok(())
    }
}
