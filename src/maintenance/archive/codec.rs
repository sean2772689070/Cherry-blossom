use std::{
    collections::HashSet,
    fs::{self, File},
    io::{Read, Write},
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

use anyhow::{Context, Result, bail, ensure};
use uuid::Uuid;

use super::{MAX_EXPANDED, MAX_FILES, relative_path};
use crate::maintenance::Cancellation;
use std::os::unix::fs::OpenOptionsExt;

pub(super) struct Entry {
    pub name: String,
    pub path: PathBuf,
    pub directory: bool,
    pub bytes: u64,
}

pub(super) fn binary() -> Result<PathBuf> {
    let executable = std::env::current_exe()?;
    let bundled = executable
        .parent()
        .and_then(Path::parent)
        .context("无法找到应用包")?
        .join("Library/7zz");
    if bundled.is_file() {
        return Ok(bundled);
    }
    #[cfg(test)]
    if let Some(path) = std::env::var_os("CHERRY_TEST_7ZZ") {
        return Ok(path.into());
    }
    crate::maintenance::tools::find_tool("7zz")
}

pub(super) fn needs_codec(path: &Path) -> bool {
    let extension = path
        .extension()
        .and_then(|suffix| suffix.to_str())
        .unwrap_or("");
    extension.eq_ignore_ascii_case("7z") || extension == "001"
}

pub(super) fn list(
    codec: &Path,
    archive: &Path,
    password: Option<&str>,
    cancel: &Cancellation,
) -> Result<Vec<Entry>> {
    let file = std::env::temp_dir().join(format!("cherry-archive-{}.list", Uuid::new_v4()));
    let mut output = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&file)?;
    // Unlink while still open so partial listings never survive interruption.
    fs::remove_file(file)?;
    let mut command = Command::new(codec);
    command
        .args(["l", "-slt", "-ba", "-sccUTF-8", "-bsp0", "--"])
        .arg(archive);
    run(
        &mut command,
        password,
        Some(output.try_clone()?),
        64 << 20,
        cancel,
    )?;
    use std::io::{Seek, SeekFrom};
    output.seek(SeekFrom::Start(0))?;
    let mut text = String::new();
    output.read_to_string(&mut text)?;
    parse_listing(&text)
}

fn parse_listing(text: &str) -> Result<Vec<Entry>> {
    let mut result = Vec::new();
    let mut paths = HashSet::new();
    let mut total = 0_u64;
    let text = text.trim_start_matches(['\r', '\n']);
    let text = text.strip_prefix("Enter password:\n").unwrap_or(text);
    for record in text.split("\n\n").filter(|record| !record.is_empty()) {
        let mut fields = std::collections::BTreeMap::new();
        for line in record.lines() {
            let (key, value) = line.split_once(" = ").context("归档含无法明确解析的条目")?;
            ensure!(fields.insert(key, value).is_none(), "归档列表存在重复字段");
        }
        let name = *fields.get("Path").context("归档条目缺少路径")?;
        ensure!(
            !name.contains(['\r', '\n', '\\']) && !name.starts_with('@'),
            "归档条目包含不安全的名称"
        );
        let path = relative_path(Path::new(name))?;
        let attributes = *fields.get("Attributes").context("归档条目类型未知")?;
        let mode = attributes.split_ascii_whitespace().find(|part| {
            part.len() >= 10
                && part
                    .as_bytes()
                    .get(1)
                    .is_some_and(|mode| matches!(mode, b'r' | b'-'))
        });
        let directory = fields.get("Folder") == Some(&"+")
            || attributes
                .split_ascii_whitespace()
                .next()
                .is_some_and(|part| part.starts_with('D'))
            || mode.is_some_and(|part| part.starts_with('d'));
        ensure!(
            mode.is_none_or(|part| part.starts_with(['-', 'd']))
                && [
                    "Symbolic Link",
                    "Hard Link",
                    "Alternate Stream",
                    "Reparse Point"
                ]
                .iter()
                .all(|key| fields
                    .get(key)
                    .is_none_or(|value| value.is_empty() || *value == "-")),
            "归档含链接、特殊文件或替换数据流"
        );
        let bytes: u64 = fields.get("Size").context("归档条目缺少大小")?.parse()?;
        total = total.checked_add(bytes).context("归档超过解压上限")?;
        ensure!(
            total <= MAX_EXPANDED && result.len() < MAX_FILES,
            "归档超过解压上限"
        );
        ensure!(
            !path.as_os_str().is_empty() && paths.insert(path.clone()),
            "归档含重名或空路径"
        );
        result.push(Entry {
            name: name.to_owned(),
            path,
            directory,
            bytes,
        });
    }
    Ok(result)
}

pub(super) fn extract_file(
    codec: &Path,
    archive: &Path,
    entry: &Entry,
    output: &File,
    password: Option<&str>,
    cancel: &Cancellation,
) -> Result<()> {
    let mut command = Command::new(codec);
    command
        .args(["x", "-so", "-bso0", "-bsp0", "-spd", "-mmt=2", "--"])
        .arg(archive)
        .arg(&entry.name);
    run(
        &mut command,
        password,
        Some(output.try_clone()?),
        entry.bytes.max(1),
        cancel,
    )?;
    ensure!(
        output.metadata()?.len() == entry.bytes,
        "归档输出大小与清单不匹配"
    );
    Ok(())
}

pub(super) fn run(
    command: &mut Command,
    password: Option<&str>,
    output: Option<File>,
    limit: u64,
    cancel: &Cancellation,
) -> Result<()> {
    if let Some(password) = password {
        ensure!(
            password.len() <= 1024 && !password.contains(['\r', '\n', '\0']),
            "密码最长 1024 字节，不能包含换行或空字符"
        );
    }
    let password_input = if password.is_some() {
        Stdio::piped()
    } else {
        Stdio::null()
    };
    command
        .stdin(password_input)
        .stdout(output.map_or_else(Stdio::null, Stdio::from))
        .stderr(Stdio::null());
    // setrlimit runs before exec in a child and uses no allocations or locks.
    unsafe {
        command.pre_exec(move || {
            let limit = libc::rlimit {
                rlim_cur: limit,
                rlim_max: limit,
            };
            if libc::setrlimit(libc::RLIMIT_FSIZE, &limit) == -1 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = command.spawn()?;
    let result = (|| {
        if let Some(password) = password {
            let mut input = child.stdin.take().context("无法传递归档密码")?;
            if let Err(error) = writeln!(input, "{password}\n{password}")
                && error.kind() != std::io::ErrorKind::BrokenPipe
            {
                return Err(error.into());
            }
        }
        let start = Instant::now();
        loop {
            cancel.check()?;
            if let Some(status) = child.try_wait()? {
                ensure!(
                    status.success(),
                    "7-Zip 无法处理归档。请检查密码、分卷和文件读写权限（{status}）。"
                );
                return Ok(());
            }
            if start.elapsed() >= Duration::from_secs(600) {
                bail!("归档处理超时");
            }
            thread::sleep(Duration::from_millis(30));
        }
    })();
    if result.is_err() {
        let _ = child.kill();
        let _ = child.wait();
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_links_escaped_paths_and_duplicate_entries() {
        let row =
            |path: &str, mode: &str| format!("Path = {path}\nSize = 12\nAttributes = A {mode}\n\n");
        assert_eq!(
            parse_listing(&row("目录/有效.txt", "-rw-r--r--")).unwrap()[0].bytes,
            12
        );
        assert!(parse_listing(&row("../outside", "-rw-r--r--")).is_err());
        assert!(parse_listing(&row("link", "lrwxr-xr-x")).is_err());
        assert!(parse_listing(&row("x", "-rw-r--r--").repeat(2)).is_err());
    }
}
