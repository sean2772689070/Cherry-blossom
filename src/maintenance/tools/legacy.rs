use std::{
    collections::BTreeSet,
    fs::{self, OpenOptions},
    io::Read,
    os::unix::fs::{MetadataExt, OpenOptionsExt, symlink},
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

use anyhow::{Context, Result, ensure};
use serde::Deserialize;
use walkdir::WalkDir;

use super::{Cancellation, Item, Store, find_tool, mise_global, output};
use crate::maintenance::history::{rename_exclusive, swap};

#[derive(Clone)]
pub enum Legacy {
    Bun(PathBuf),
    Node,
    Kotlin,
    Python(String, PathBuf),
}

pub fn inventory(store: &Store, cancel: &Cancellation) -> Result<Vec<Item>> {
    let mut rows = Vec::new();
    for name in ["bun", "bunx"] {
        let path = store.home.join(".bun/bin").join(name);
        if path.symlink_metadata().is_ok() {
            let mut item = Item::info(
                format!("旧 {name} 入口"),
                "仅移动此入口，保留全局包、补全和配置",
            );
            item.path = Some(path.clone());
            item.legacy = Some(Legacy::Bun(path));
            rows.push(item);
        }
    }
    let node = Path::new("/usr/local/bin/node");
    if fs::read_link(node)
        .is_ok_and(|target| target.to_string_lossy().contains("/mise/installs/node/"))
    {
        let mut item = Item::info("独立 Node 入口", "当前账户拥有入口时可改用 mise shim");
        item.path = Some(node.into());
        let owned = node
            .symlink_metadata()
            .is_ok_and(|info| info.uid() == unsafe { libc::getuid() });
        if owned {
            item.legacy = Some(Legacy::Node);
        }
        rows.push(item);
    }
    if let Ok(brew) = find_tool("brew") {
        let data = output(&brew, &["info", "--json=v2", "--installed"], cancel);
        if let Ok(data) =
            data.and_then(|text| serde_json::from_str::<Brew>(&text).map_err(Into::into))
            && data.formulae.iter().any(|formula| formula.name == "kotlin")
        {
            let dependents = data.dependents("kotlin");
            let mut item = Item::info(
                "Homebrew Kotlin",
                if dependents.is_empty() {
                    "复核已安装依赖后迁移到 mise".into()
                } else {
                    format!(
                        "已保留 · 被 {} 使用",
                        dependents.into_iter().collect::<Vec<_>>().join("、")
                    )
                },
            );
            if item.context.starts_with("复核") {
                item.legacy = Some(Legacy::Kotlin);
            }
            rows.push(item);
        }
    }
    if let Ok(mise) = find_tool("mise")
        && let Ok(text) = output(&mise, &["ls", "python", "--installed", "--json"], cancel)
        && let Ok(rows_installed) = serde_json::from_str::<Vec<super::MiseVersion>>(&text)
    {
        for row in rows_installed {
            if row.installed
                && python_version(&row.version)
                && let Some(path) = row.install_path
            {
                let mut item = Item::info(
                    format!("旧 mise Python {}", row.version),
                    "核对项目引用并将全局包迁移到 uv 兼容环境",
                );
                item.path = Some(path.clone());
                item.legacy = Some(Legacy::Python(row.version, path));
                rows.push(item);
            }
        }
    }
    cancel.check()?;
    Ok(rows)
}

impl Legacy {
    pub fn execute(self, store: &Store, cancel: &Cancellation) -> Result<String> {
        ensure!(!store.preview, "预览模式不会调整实际开发环境");
        let mise = find_tool("mise")?;
        match self {
            Self::Bun(path) => {
                mise_ready(&mise, "bun", "bun", cancel)?;
                let root = store.home.canonicalize()?.join(".bun/bin");
                ensure!(
                    path.parent() == Some(&root)
                        && root.canonicalize()? == root
                        && path
                            .file_name()
                            .is_some_and(|name| name == "bun" || name == "bunx"),
                    "旧 Bun 路径已变化"
                );
                let identity = file_stamp(&path)?;
                let name = path
                    .file_name()
                    .context("缺少旧 Bun 入口名称")?
                    .to_string_lossy();
                let stage = root.join(format!(".cherry-migrate-{}", uuid::Uuid::new_v4()));
                crate::store::create_private_dir(&stage)?;
                let held = stage.join(name.as_ref());
                cancel.check()?;
                if let Err(error) = rename_exclusive(&path, &held) {
                    let _ = fs::remove_dir(&stage);
                    return Err(error);
                }
                if !file_stamp(&held).is_ok_and(|stamp| stamp == identity) {
                    anyhow::bail!("旧入口发生变化，暂存于 {}", held.display());
                }
                let target = crate::platform::system::recycle(&held)?;
                let _ = fs::remove_dir(stage);
                Ok(format!("已移到废纸篓 · {}", target.display()))
            }
            Self::Node => {
                mise_ready(&mise, "node", "node", cancel)?;
                let link = Path::new("/usr/local/bin/node");
                let parent = link.parent().context("找不到本地命令目录")?;
                ensure!(parent.canonicalize()? == parent, "命令目录包含符号链接");
                let original = fs::read_link(link)?;
                ensure!(
                    original.to_string_lossy().contains("/mise/installs/node/"),
                    "Node 入口不属于旧 mise 安装"
                );
                let identity = file_stamp(link)?;
                output(&mise, &["reshim"], cancel)?;
                let data = mise_data(store, &mise, cancel)?;
                let shim = data.join("shims/node");
                ensure!(
                    shim.is_file() && original != shim,
                    "新版 mise shim 无法使用"
                );
                let temporary = parent.join(format!(".cherry-node-{}", uuid::Uuid::new_v4()));
                symlink(&shim, &temporary)?;
                let result = (|| {
                    ensure!(file_stamp(link)? == identity, "Node 入口在确认后已变化");
                    swap(&temporary, link)?;
                    if !file_stamp(&temporary).is_ok_and(|stamp| stamp == identity)
                        || output(link, &["--version"], cancel).is_err()
                    {
                        swap(&temporary, link)?;
                        anyhow::bail!("新版 Node 入口复核失败，已还原旧链接");
                    }
                    let target = crate::platform::system::recycle(&temporary)?;
                    Ok(format!(
                        "已切换为 mise shim · 原入口在废纸篓 {}",
                        target.display()
                    ))
                })();
                if fs::read_link(&temporary).is_ok_and(|target| target == shim) {
                    let _ = fs::remove_file(temporary);
                }
                result
            }
            Self::Kotlin => {
                mise_ready(&mise, "kotlin", "kotlin", cancel)?;
                let brew = find_tool("brew")?;
                let json = output(&brew, &["info", "--json=v2", "--installed"], cancel)?;
                let inventory: Brew = serde_json::from_str(&json)?;
                ensure!(
                    inventory
                        .formulae
                        .iter()
                        .any(|formula| formula.name == "kotlin")
                        && inventory.dependents("kotlin").is_empty()
                        && output(&brew, &["uses", "--installed", "kotlin"], cancel)?
                            .trim()
                            .is_empty(),
                    "Homebrew Kotlin 未安装或仍被其他包依赖"
                );
                output(&brew, &["uninstall", "--formula", "kotlin"], cancel)?;
                Ok("已移除 Homebrew 的独立 Kotlin，保留依赖".into())
            }
            Self::Python(version, path) => migrate_python(store, &mise, &version, &path, cancel),
        }
    }
}

fn mise_ready(mise: &Path, language: &str, binary: &str, cancel: &Cancellation) -> Result<()> {
    let rows = mise_global(mise, cancel)?;
    let Some([version]) = rows.get(language).map(Vec::as_slice) else {
        anyhow::bail!("请先为 {language} 固定一个 mise 全局版本");
    };
    ensure!(
        version.installed && version.requested_version.as_deref() == Some(&version.version),
        "{language} 的全局版本未精确固定"
    );
    let root = version
        .install_path
        .as_ref()
        .context("找不到 mise 安装目录")?
        .canonicalize()?;
    ensure!(
        login_command(binary, cancel)?
            .canonicalize()?
            .starts_with(root),
        "新登录终端仍未使用已确认的 mise 环境"
    );
    Ok(())
}

fn login_command(binary: &str, cancel: &Cancellation) -> Result<PathBuf> {
    ensure!(
        ["bun", "node", "kotlin", "python3"].contains(&binary),
        "无法检测工具入口"
    );
    let lookup = format!("printf '\\nCHERRY_RESOLVED:%s\\n' \"$(command -v {binary})\"");
    let result = output(Path::new("/bin/zsh"), &["-lic", &lookup], cancel)?;
    let path = result
        .lines()
        .rev()
        .find_map(|line| line.strip_prefix("CHERRY_RESOLVED:"))
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .context("登录终端没有解析到工具路径")?;
    Ok(path)
}

fn file_stamp(path: &Path) -> std::io::Result<(u64, u64, u32, i64, i64)> {
    let info = path.symlink_metadata()?;
    if info.uid() != unsafe { libc::getuid() } || !(info.is_file() || info.is_symlink()) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            "旧入口不属于当前账户或不是常规文件",
        ));
    }
    Ok((
        info.dev(),
        info.ino(),
        info.mode(),
        info.mtime(),
        info.mtime_nsec(),
    ))
}

fn mise_data(store: &Store, mise: &Path, cancel: &Cancellation) -> Result<PathBuf> {
    let result = output(mise, &["doctor"], cancel).unwrap_or_default();
    let path = result
        .lines()
        .find_map(|line| line.trim().strip_prefix("data:"))
        .map(str::trim)
        .map(|path| path.replacen('~', &store.home.to_string_lossy(), 1))
        .map(PathBuf::from)
        .filter(|path| path.is_absolute() && path.is_dir());
    Ok(path
        .unwrap_or_else(|| store.home.join(".local/share/mise"))
        .canonicalize()?)
}

#[derive(Deserialize)]
struct Brew {
    formulae: Vec<Formula>,
    casks: Vec<Cask>,
}
#[derive(Deserialize)]
struct Formula {
    name: String,
    dependencies: Vec<String>,
    recommended_dependencies: Vec<String>,
    installed: Vec<Keg>,
}
#[derive(Deserialize)]
struct Keg {
    runtime_dependencies: Vec<Dependency>,
}
#[derive(Deserialize)]
struct Dependency {
    full_name: String,
}
#[derive(Deserialize)]
struct Cask {
    token: String,
    depends_on: Option<CaskDependencies>,
}
#[derive(Deserialize)]
struct CaskDependencies {
    #[serde(default)]
    formula: Vec<String>,
}

impl Brew {
    fn dependents(&self, target: &str) -> BTreeSet<String> {
        let matches = |name: &str| name.rsplit('/').next() == Some(target);
        let mut output = BTreeSet::new();
        for formula in &self.formulae {
            if formula.name != target
                && (formula
                    .dependencies
                    .iter()
                    .chain(&formula.recommended_dependencies)
                    .any(|name| matches(name))
                    || formula
                        .installed
                        .iter()
                        .flat_map(|keg| &keg.runtime_dependencies)
                        .any(|dep| matches(&dep.full_name)))
            {
                output.insert(formula.name.clone());
            }
        }
        for cask in &self.casks {
            if cask
                .depends_on
                .as_ref()
                .is_some_and(|deps| deps.formula.iter().any(|name| matches(name)))
            {
                output.insert(format!("cask:{}", cask.token));
            }
        }
        output
    }
}

fn python_version(version: &str) -> bool {
    version.split('.').count() == 3
        && version
            .split('.')
            .all(|part| !part.is_empty() && part.bytes().all(|byte| byte.is_ascii_digit()))
}

fn migrate_python(
    store: &Store,
    mise: &Path,
    version: &str,
    path: &Path,
    cancel: &Cancellation,
) -> Result<String> {
    let uv = find_tool("uv")?;
    let pin = output(&uv, &["python", "pin", "--global"], cancel)?;
    let pin = pin.trim();
    ensure!(
        python_version(pin)
            && python_version(version)
            && pin.rsplit_once('.').map(|part| part.0)
                == version.rsplit_once('.').map(|part| part.0),
        "请先固定同一 Python 小版本的 uv 环境"
    );
    let defaults = mise_global(mise, cancel)?;
    ensure!(
        !defaults.contains_key("python"),
        "请先撤销 mise 的全局 Python 声明"
    );
    let uv_python = output(
        &uv,
        &[
            "python",
            "find",
            "--no-project",
            "--managed-python",
            "--no-python-downloads",
            pin,
        ],
        cancel,
    )?;
    let uv_python = Path::new(uv_python.trim()).canonicalize()?;
    ensure!(
        login_command("python3", cancel)?.canonicalize()? == uv_python,
        "新登录终端尚未切换到 uv Python"
    );
    let path = path.canonicalize()?;
    let mise_root = mise_data(store, mise, cancel)?.join("installs/python");
    ensure!(
        path == mise_root.join(version),
        "旧 Python 不属于预期的 mise 安装目录"
    );
    let interpreter = path.join("bin/python3").canonicalize()?;
    ensure!(interpreter.starts_with(&path), "旧 Python 指向其他解释器");
    check_references(store, &path, version, cancel)?;

    let old = package_pins(&output(
        &interpreter,
        &[
            "-I",
            "-m",
            "pip",
            "--disable-pip-version-check",
            "list",
            "--format=json",
        ],
        cancel,
    )?)?;
    let backup = store.data.join("python-migration");
    crate::store::create_private_dir(&backup)?;
    crate::store::write_json(
        &backup.join(format!("{version}-{}.json", uuid::Uuid::new_v4())),
        &old,
    )?;
    if !old.is_empty() {
        let environment = backup.join(format!("legacy-python-{version}"));
        let uv_python = uv_python.to_str().context("uv Python 路径格式无效")?;
        let target = environment.to_str().context("兼容环境路径格式无效")?;
        if !environment.exists() {
            output(
                &uv,
                &[
                    "venv",
                    "--python",
                    uv_python,
                    "--no-python-downloads",
                    target,
                ],
                cancel,
            )?;
        }
        ensure!(
            environment.canonicalize()? == environment,
            "兼容环境路径包含符号链接"
        );
        let python = environment.join("bin/python");
        let python = python.to_str().context("兼容解释器路径格式无效")?;
        let mut args = vec!["pip", "install", "--python", python];
        args.extend(old.iter().map(String::as_str));
        output(&uv, &args, cancel)?;
        output(&uv, &["pip", "check", "--python", python], cancel)?;
        let actual = package_pins(&output(
            &uv,
            &["pip", "list", "--python", python, "--format=json"],
            cancel,
        )?)?;
        ensure!(old.is_subset(&actual), "兼容环境缺少部分旧包或版本不符");
        for name in ["idna", "python-zig"] {
            if !path.join("bin").join(name).is_file() {
                continue;
            }
            let source = environment.join("bin").join(name);
            let exposed = store.home.join(".local/bin").join(name);
            ensure!(source.is_file(), "旧命令 {name} 在兼容环境中缺失");
            if exposed.symlink_metadata().is_ok() {
                ensure!(
                    exposed.canonicalize()? == source.canonicalize()?,
                    "命令 {name} 的现有入口有冲突"
                );
            } else {
                symlink(&source, &exposed)?;
            }
        }
    }
    check_references(store, &path, version, cancel)?;
    output(mise, &["uninstall", &format!("python@{version}")], cancel)?;
    Ok(format!("已备份 Python {version} 全局包清单并完成迁移"))
}

fn package_pins(text: &str) -> Result<BTreeSet<String>> {
    #[derive(Deserialize)]
    struct Package {
        name: String,
        version: String,
        editable_project_location: Option<String>,
    }
    serde_json::from_str::<Vec<Package>>(text)?
        .into_iter()
        .filter_map(|package| {
            let name = package.name.to_ascii_lowercase().replace(['_', '.'], "-");
            if ["pip", "setuptools", "wheel"].contains(&name.as_str()) {
                return None;
            }
            Some((|| {
                ensure!(
                    package.editable_project_location.is_none()
                        && !name.is_empty()
                        && name.as_bytes()[0].is_ascii_alphanumeric()
                        && name
                            .bytes()
                            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
                        && !package.version.is_empty()
                        && package
                            .version
                            .bytes()
                            .all(|byte| byte.is_ascii_alphanumeric() || b".!+_-".contains(&byte)),
                    "存在无法安全自动迁移的 Python 包"
                );
                Ok(format!("{name}=={}", package.version))
            })())
        })
        .collect()
}

fn check_references(store: &Store, old: &Path, version: &str, cancel: &Cancellation) -> Result<()> {
    let mut roots: Vec<_> = ["code", "Code", "Projects", "Developer"]
        .iter()
        .map(|name| store.home.join(name))
        .collect();
    if let Ok(paths) = crate::store::read_json::<serde_json::Value>(
        &store
            .home
            .join("Library/Application Support/MiniCare/local-paths.json"),
    ) && let Some(code) = paths["externalCodePath"].as_str()
        && !code.is_empty()
    {
        let external = PathBuf::from(code);
        ensure!(
            external.is_absolute() && external.is_dir(),
            "项目磁盘离线，请连接后再迁移 Python"
        );
        roots.push(external);
    }
    let old = old.to_str().context("旧 Python 路径无法检查")?;
    let minor = version
        .rsplit_once('.')
        .context("旧 Python 版本格式错误")?
        .0;
    let started = Instant::now();
    let mut visited = 0;
    for root in roots.into_iter().filter(|root| root.exists()) {
        let root = root.canonicalize()?;
        for entry in WalkDir::new(root)
            .follow_links(false)
            .same_file_system(true)
            .into_iter()
            .filter_entry(|entry| {
                !entry.file_type().is_dir()
                    || !matches!(
                        entry.file_name().to_str(),
                        Some(
                            "node_modules"
                                | ".git"
                                | "target"
                                | ".build"
                                | "vendor"
                                | "__pycache__"
                                | "DerivedData"
                        )
                    )
            })
        {
            cancel.check()?;
            let entry = entry?;
            visited += 1;
            ensure!(
                visited <= 3_000_000 && started.elapsed() < Duration::from_secs(65),
                "项目引用检查未能完整结束"
            );
            let Some(
                name @ ("pyvenv.cfg" | ".python-version" | "mise.toml" | ".mise.toml"
                | ".tool-versions"),
            ) = entry.file_name().to_str()
            else {
                continue;
            };
            let mut text = String::new();
            OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                .open(entry.path())?
                .take(1_048_577)
                .read_to_string(&mut text)?;
            ensure!(
                text.len() <= 1_048_576,
                "项目配置过大 · {}",
                entry.path().display()
            );
            let contains = text.contains(old)
                || (text.contains("/mise/installs/python/")
                    && (text.contains("/latest") || text.contains(&format!("/{minor}/"))));
            let pinned = name != "pyvenv.cfg"
                && text.lines().any(|line| {
                    let line = line.trim();
                    line == version || (line.starts_with("python") && line.contains(version))
                });
            ensure!(
                !contains && !pinned,
                "还有项目引用旧 Python · {}",
                entry.path().display()
            );
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn installed_runtime_and_casks_keep_a_homebrew_formula() -> Result<()> {
        let inventory: Brew = serde_json::from_str(
            r#"{
            "formulae": [
              { "name": "tool", "dependencies": [], "recommended_dependencies": [],
                "installed": [{"runtime_dependencies": [{"full_name": "vendor/tap/kotlin"}]}] }
            ],
            "casks": [{"token": "editor", "depends_on": {"formula": ["kotlin"]}}]
        }"#,
        )?;
        assert_eq!(
            inventory.dependents("kotlin"),
            BTreeSet::from(["tool".into(), "cask:editor".into()])
        );
        Ok(())
    }

    #[test]
    fn python_migration_rejects_editable_and_non_registry_installations() {
        assert!(
            package_pins(r#"[{"name":"a","version":"1","editable_project_location":"/data"}]"#)
                .is_err()
        );
        assert!(package_pins(r#"[{"name":"a","version":"1 / invalid"}]"#).is_err());
        assert!(
            package_pins(r#"[{"name":"Some_Library","version":"1.2.3"}]"#)
                .unwrap()
                .contains("some-library==1.2.3")
        );
    }
}
