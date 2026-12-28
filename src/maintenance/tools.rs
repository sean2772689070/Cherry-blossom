pub mod legacy;

use std::{
    fs,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

use anyhow::{Context, Result, bail, ensure};

use super::{Cancellation, Item};
use crate::store::Store;

const MANAGERS: [&str; 4] = ["mise", "uv", "rustup", "brew"];
const LANGUAGES: [&str; 10] = [
    "python", "node", "rust", "go", "ruby", "java", "deno", "bun", "dotnet", "kotlin",
];

pub fn startup(store: &Store, cancel: &Cancellation) -> Result<Vec<Item>> {
    let mut items = Vec::new();
    for directory in [
        store.home.join("Library/LaunchAgents"),
        "/Library/LaunchAgents".into(),
        "/Library/LaunchDaemons".into(),
        "/System/Library/LaunchAgents".into(),
        "/System/Library/LaunchDaemons".into(),
    ] {
        let Ok(entries) = fs::read_dir(&directory) else {
            continue;
        };
        for entry in entries.flatten() {
            cancel.check()?;
            let path = entry.path();
            if path
                .extension()
                .is_none_or(|extension| extension != "plist")
            {
                continue;
            }
            let Ok(value) = plist::Value::from_file(&path) else {
                continue;
            };
            let Some(info) = value.as_dictionary() else {
                continue;
            };
            let name = info
                .get("Label")
                .and_then(plist::Value::as_string)
                .unwrap_or_else(|| {
                    path.file_stem()
                        .and_then(|value| value.to_str())
                        .unwrap_or_default()
                });
            let command = info
                .get("Program")
                .and_then(plist::Value::as_string)
                .or_else(|| {
                    info.get("ProgramArguments")?
                        .as_array()?
                        .first()?
                        .as_string()
                });
            let domain = if directory.starts_with("/Library/LaunchDaemons")
                || directory.starts_with("/System/Library/LaunchDaemons")
            {
                "系统守护进程"
            } else {
                "登录代理"
            };
            let mut item = Item::info(name, format!("{domain} · {}", command.unwrap_or_default()));
            item.path = Some(path);
            items.push(item);
        }
    }
    items.sort_by_cached_key(|item| item.title.to_lowercase());
    Ok(items)
}

pub fn set_startup(
    path: &Path,
    enable: bool,
    store: &Store,
    cancel: &Cancellation,
) -> Result<String> {
    ensure!(!store.preview, "预览模式下不会修改启动项目");
    let root = store.home.canonicalize()?.join("Library/LaunchAgents");
    let actual = path.canonicalize()?;
    ensure!(
        actual == path
            && path.parent() == Some(&root)
            && path.extension().is_some_and(|ext| ext == "plist"),
        "只管理当前用户自己的 LaunchAgent"
    );
    use std::os::unix::fs::MetadataExt;
    let metadata = path.symlink_metadata()?;
    ensure!(
        metadata.is_file() && metadata.uid() == unsafe { libc::getuid() },
        "无法核实 LaunchAgent 的归属"
    );
    let value = plist::Value::from_file(path)?;
    let label = value
        .as_dictionary()
        .and_then(|info| info.get("Label"))
        .and_then(plist::Value::as_string)
        .context("LaunchAgent 缺少标识")?;
    ensure!(
        !label.starts_with("com.apple.")
            && label.len() <= 255
            && label
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || b"._-".contains(&byte)),
        "启动项目受系统保护"
    );
    let launchctl = Path::new("/bin/launchctl");
    let domain = format!("gui/{}", unsafe { libc::getuid() });
    let key = format!("{domain}/{label}");
    let location = path.to_str().context("LaunchAgent 路径无效")?;
    if enable {
        output(launchctl, &["enable", &key], cancel)?;
        if output(launchctl, &["print", &key], cancel).is_err() {
            output(launchctl, &["bootstrap", &domain, location], cancel)?;
        }
    } else {
        output(launchctl, &["disable", &key], cancel)?;
        if output(launchctl, &["print", &key], cancel).is_ok() {
            output(launchctl, &["bootout", &domain, location], cancel)?;
        }
    }
    Ok(format!(
        "{} · {}",
        label,
        if enable { "已启用" } else { "已停用" }
    ))
}

pub fn environments(cancel: &Cancellation) -> Result<Vec<Item>> {
    let mut items = Vec::new();
    for tool in MANAGERS {
        cancel.check()?;
        let result = find_tool(tool)
            .and_then(|path| output(&path, &["--version"], cancel).map(|version| (path, version)));
        let item = match result {
            Ok((path, version)) => {
                let mut item = Item::info(tool, version.lines().next().unwrap_or_default().trim());
                item.path = Some(path);
                item
            }
            Err(error) => Item::info(tool, error.to_string()),
        };
        items.push(item);
    }
    let lookup = "for n in python3 node rustc go ruby java deno bun dotnet kotlin swift clang perl adb; do printf '%s\\t%s\\n' \"$n\" \"$(command -v \"$n\" 2>/dev/null)\"; done";
    if let Ok(mise) = find_tool("mise") {
        for (tool, rows) in mise_global(&mise, cancel).unwrap_or_default() {
            if LANGUAGES.contains(&tool.as_str()) {
                for row in rows {
                    let version = row.requested_version.as_deref().unwrap_or(&row.version);
                    let state = if row.installed {
                        "已安装"
                    } else {
                        "待安装"
                    };
                    let mut item = Item::info(&tool, format!("mise 全局 · {version} · {state}"));
                    item.path = row.install_path;
                    items.push(item);
                }
            }
        }
    }
    if let Ok(uv) = find_tool("uv")
        && let Ok(pin) = output(&uv, &["python", "pin", "--global"], cancel)
    {
        items.push(Item::info("python", format!("uv 全局 · {}", pin.trim())));
    }
    if let Ok(names) = output(Path::new("/bin/zsh"), &["-lic", lookup], cancel) {
        for (name, result) in names.lines().filter_map(|line| line.split_once('\t')) {
            if !result.is_empty() {
                let mut item = Item::info(name, format!("登录 shell · {result}"));
                if result.starts_with('/') {
                    item.path = Some(result.into());
                }
                items.push(item);
            }
        }
    }
    Ok(items)
}

#[derive(serde::Deserialize)]
struct MiseVersion {
    version: String,
    requested_version: Option<String>,
    installed: bool,
    install_path: Option<PathBuf>,
}

fn mise_global(
    mise: &Path,
    cancel: &Cancellation,
) -> Result<std::collections::BTreeMap<String, Vec<MiseVersion>>> {
    let text = output(mise, &["ls", "--global", "--json"], cancel)?;
    serde_json::from_str(&text).context("无法读取 mise 全局工具清单")
}

pub struct Version {
    name: String,
    pub current: String,
    pub latest: String,
}

pub fn updates(cancel: &Cancellation) -> Result<Vec<Item>> {
    Ok(check_versions(cancel)?
        .into_iter()
        .map(|version| {
            Item::info(
                version.name,
                format!(
                    "当前 {} · 最新稳定版 {}",
                    version.current,
                    if version.latest.is_empty() {
                        "未能确认".to_owned()
                    } else {
                        version.latest
                    }
                ),
            )
        })
        .collect())
}

pub fn check_versions(cancel: &Cancellation) -> Result<Vec<Version>> {
    let mut items = Vec::new();
    if let Ok(mise) = find_tool("mise") {
        for (language, rows) in mise_global(&mise, cancel).unwrap_or_default() {
            cancel.check()?;
            if language == "python" || !LANGUAGES.contains(&language.as_str()) {
                continue;
            }
            let [current] = rows.as_slice() else { continue };
            let query = if language == "java" {
                let Some((vendor, _)) = current.version.split_once('-') else {
                    continue;
                };
                format!("java@{vendor}-")
            } else {
                language.clone()
            };
            let latest = output(&mise, &["latest", &query], cancel).unwrap_or_default();
            let latest = latest.trim();
            items.push(Version {
                name: language,
                current: current.version.clone(),
                latest: if exact_version(latest) {
                    latest.into()
                } else {
                    String::new()
                },
            });
        }
    }
    if let Ok(uv) = find_tool("uv")
        && let Ok(info) = output(
            &uv,
            &[
                "python",
                "list",
                "--managed-python",
                "--all-versions",
                "--output-format",
                "json",
            ],
            cancel,
        )
        && let Ok(rows) = serde_json::from_str::<Vec<serde_json::Value>>(&info)
    {
        let versions = rows
            .iter()
            .filter(|row| row["implementation"].as_str() == Some("cpython"))
            .filter_map(|row| {
                let value = row["version"].as_str()?;
                if !value
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || byte == b'.')
                {
                    return None;
                }
                let version: Vec<_> = value
                    .split('.')
                    .filter_map(|part| part.parse::<u64>().ok())
                    .collect();
                (version.len() == 3).then_some((version, value, row["path"].is_string()))
            })
            .collect::<Vec<_>>();
        if let Ok(current) = output(&uv, &["python", "pin", "--global"], cancel)
            && let Some((_, latest, _)) = versions.iter().max_by_key(|version| &version.0)
        {
            items.push(Version {
                name: "python".into(),
                current: current.trim().into(),
                latest: (*latest).into(),
            });
        }
    }
    Ok(items)
}

fn exact_version(value: &str) -> bool {
    let numeric = value.split_once('-').map_or(value, |(vendor, number)| {
        if !vendor.is_empty() && vendor.bytes().all(|byte| byte.is_ascii_alphabetic()) {
            number
        } else {
            ""
        }
    });
    let components = numeric.split('.').collect::<Vec<_>>();
    (3..=5).contains(&components.len())
        && components
            .iter()
            .all(|part| !part.is_empty() && part.bytes().all(|byte| byte.is_ascii_digit()))
        && value.len() < 50
}

pub fn update_target(spec: &str) -> Result<(&str, Option<&str>)> {
    let (tool, version) = spec
        .split_once('@')
        .map_or((spec, None), |(tool, version)| (tool, Some(version)));
    let valid = match version {
        None => ["mise", "uv"].contains(&tool),
        Some(version) => LANGUAGES.contains(&tool) && exact_version(version),
    };
    ensure!(
        valid,
        "请输入完整版本，例如 node@26.13.0，或指定管理器 mise / uv"
    );
    Ok((tool, version))
}

pub fn apply_update(spec: &str, store: &Store, cancel: &Cancellation) -> Result<String> {
    ensure!(!store.preview, "预览模式下不修改开发环境");
    let (language, version) = update_target(spec)?;
    let Some(version) = version else {
        let executable = find_tool(language)?.canonicalize()?;
        if executable.starts_with("/opt/homebrew/Cellar")
            || executable.starts_with("/usr/local/Cellar")
        {
            return output(
                &find_tool("brew")?,
                &["upgrade", "--formula", language],
                cancel,
            );
        }
        return output(&executable, &["self-update"], cancel);
    };
    if language == "python" {
        let uv = find_tool("uv")?;
        output(&uv, &["python", "install", "--default", version], cancel)?;
        output(
            &uv,
            &["python", "pin", "--global", "--managed-python", version],
            cancel,
        )?;
        let verified = output(&uv, &["python", "pin", "--global"], cancel)?;
        ensure!(verified.trim() == version, "未能确认 uv 的全局 Python 版本");
        return Ok(format!("uv 全局 Python {version}"));
    }
    let mise = find_tool("mise")?;
    if language == "java"
        && let Some(current) = mise_global(&mise, cancel)?
            .get("java")
            .and_then(|rows| rows.first())
    {
        ensure!(
            current.version.split_once('-').map(|(vendor, _)| vendor)
                == version.split_once('-').map(|(vendor, _)| vendor),
            "请使用当前 Java 发行商的版本"
        );
    }
    output(&mise, &["use", "--global", "--pin", spec], cancel)?;
    if language == "rust" {
        let rustup = find_tool("rustup")?;
        output(&rustup, &["default", version], cancel)?;
    }
    let versions = mise_global(&mise, cancel)?;
    ensure!(
        versions.get(language).is_some_and(|rows| {
            matches!(rows.as_slice(), [row] if row.installed && row.requested_version.as_deref() == Some(version))
        }),
        "未能确认 mise 的全局 {language} 版本"
    );
    Ok(format!("mise 全局 {spec}"))
}

pub fn find_tool(name: &str) -> Result<PathBuf> {
    let home = std::env::home_dir().context("无法读取用户目录")?;
    for folder in [
        home.join(".local/bin"),
        home.join(".cargo/bin"),
        "/opt/homebrew/bin".into(),
        "/usr/local/bin".into(),
        "/usr/bin".into(),
    ] {
        let tool = folder.join(name);
        if tool.is_file() {
            return Ok(tool);
        }
    }
    bail!("未找到 {name}");
}

fn output(tool: &Path, arguments: &[&str], cancel: &Cancellation) -> Result<String> {
    let token = uuid::Uuid::new_v4();
    let log = std::env::temp_dir().join(format!("cherry-command-{token}.log"));
    let file = crate::store::exclusive_file(&log)?;
    let result = (|| {
        let mut child = Command::new(tool)
            .args(arguments)
            .env("HOMEBREW_NO_AUTOREMOVE", "1")
            .env("HOMEBREW_NO_INSTALL_CLEANUP", "1")
            .stdin(Stdio::null())
            .stdout(Stdio::from(file.try_clone()?))
            .stderr(Stdio::from(file))
            .spawn()?;
        let start = Instant::now();
        loop {
            if let Some(result) = child.try_wait()? {
                use std::io::Read;
                let mut bytes = Vec::new();
                fs::File::open(&log)?
                    .take(512 * 1024)
                    .read_to_end(&mut bytes)?;
                let text = String::from_utf8_lossy(&bytes).into_owned();
                ensure!(result.success(), "{}", text.trim());
                return Ok(text);
            }
            if cancel.check().is_err() || start.elapsed() > Duration::from_secs(3600) {
                let _ = child.kill();
                let _ = child.wait();
                cancel.check()?;
                bail!("命令超时");
            }
            thread::sleep(Duration::from_millis(120));
        }
    })();
    let _ = fs::remove_file(log);
    result
}

pub fn repair_terminal(store: &Store, cancel: &Cancellation) -> Result<String> {
    ensure!(!store.preview, "预览模式下不会修改 zsh 配置");
    let config = store.home.join(".zshrc");
    let existing = match config.symlink_metadata() {
        Ok(metadata) => {
            ensure!(
                metadata.file_type().is_file() && metadata.len() <= 1024 * 1024,
                "仅能修复 1 MiB 以内的普通 .zshrc 文件"
            );
            fs::read_to_string(&config)?
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(error) => return Err(error.into()),
    };
    let replacement = terminal_configuration(&existing)?;
    if replacement == existing {
        return Ok("zsh 配置已包含 Cherry blossom 的工具路径".into());
    }

    let folder = store.data.join("terminal-backups");
    crate::store::create_private_dir(&folder)?;
    let key = uuid::Uuid::new_v4();
    let backup = folder.join(format!("{key}.zshrc"));
    use std::io::Write;
    let mut original = crate::store::exclusive_file(&backup)?;
    original.write_all(existing.as_bytes())?;
    original.sync_all()?;

    let temporary = store.home.join(format!(".zshrc.cherry-{key}"));
    let preserve_temporary = std::cell::Cell::new(false);
    let result = (|| {
        let mut staged = crate::store::exclusive_file(&temporary)?;
        staged.write_all(replacement.as_bytes())?;
        staged.sync_all()?;
        let filename = temporary.to_str().context("无法向 zsh 传递临时配置路径")?;
        output(Path::new("/bin/zsh"), &["-n", filename], cancel)?;
        cancel.check()?;
        if config.exists() {
            ensure!(
                config.symlink_metadata()?.is_file() && fs::read_to_string(&config)? == existing,
                "正在编辑的 zsh 配置已改变，稍后重试"
            );
            super::history::swap(&temporary, &config)?;
            preserve_temporary.set(true);
            if fs::read_to_string(&temporary)? != existing {
                super::history::swap(&temporary, &config).with_context(|| {
                    format!(
                        "写入期间 zsh 配置发生变化，替换前的原件保留在 {}",
                        temporary.display()
                    )
                })?;
                preserve_temporary.set(false);
                bail!("写入期间 zsh 配置发生变化，已恢复原件");
            }
            preserve_temporary.set(false);
        } else {
            super::history::rename_exclusive(&temporary, &config)?;
        }
        Ok(())
    })();
    if !preserve_temporary.get() {
        let _ = fs::remove_file(temporary);
    }
    result?;
    Ok(format!(
        "已刷新登录终端的工具路径。原配置备份 · {}",
        backup.display()
    ))
}

fn terminal_configuration(existing: &str) -> Result<String> {
    const START: &str = "# >>> Cherry blossom developer paths >>>";
    const END: &str = "# <<< Cherry blossom developer paths <<<";
    const BODY: &str = r#"export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"
if command -v mise >/dev/null 2>&1; then
    eval "$(mise activate zsh)"
fi"#;
    let block = format!("{START}\n{BODY}\n{END}");
    let start = existing.match_indices(START).collect::<Vec<_>>();
    let end = existing.match_indices(END).collect::<Vec<_>>();
    let output = match (start.as_slice(), end.as_slice()) {
        ([], []) if existing.is_empty() => format!("{block}\n"),
        ([], []) => format!("{}\n\n{block}\n", existing.trim_end_matches('\n')),
        ([(start, _)], [(end, _)]) if start < end => {
            format!(
                "{}{block}{}",
                &existing[..*start],
                &existing[end + END.len()..]
            )
        }
        _ => bail!("zsh 配置内的 Cherry blossom 标记不完整或重复"),
    };
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn terminal_repair_only_replaces_its_marked_section() -> Result<()> {
        let input = "alias editor=vim\n";
        let repaired = terminal_configuration(input)?;
        assert!(repaired.starts_with(input));
        assert_eq!(terminal_configuration(&repaired)?, repaired);
        assert!(terminal_configuration("# >>> Cherry blossom developer paths >>>\n").is_err());
        Ok(())
    }
}
