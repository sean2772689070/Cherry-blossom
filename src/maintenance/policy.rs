use std::{
    collections::HashSet,
    fs::{self, OpenOptions},
    io::Read,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

use anyhow::{Result, ensure};
use sysinfo::{ProcessRefreshKind, ProcessesToUpdate, System};

const BROWSERS: [(&str, &str, &str); 4] = [
    ("Google/Chrome", "Chrome", "Google Chrome"),
    ("Microsoft Edge", "Edge", "Microsoft Edge"),
    ("BraveSoftware/Brave-Browser", "Brave", "Brave Browser"),
    ("Chromium", "Chromium", "Chromium"),
];

#[derive(Clone, Copy, Eq, PartialEq)]
pub enum Category {
    Regenerable,
    Privacy,
    ChatCache,
}

#[derive(Clone, Copy)]
enum Content {
    ChromeCache,
    Npm,
    Go,
    Clang,
    Diagnostic,
    BrowserHistory,
    BrowserCookie,
    Thumbnail,
}

#[derive(Clone)]
pub struct Rule {
    pub title: &'static str,
    pub root: PathBuf,
    pub depth: usize,
    content: Content,
    days: u64,
    owners: &'static [&'static str],
}

impl Rule {
    fn new(
        root: PathBuf,
        title: &'static str,
        content: Content,
        depth: usize,
        days: u64,
        owners: &'static [&'static str],
    ) -> Self {
        Self {
            root,
            title,
            content,
            depth,
            days,
            owners,
        }
    }

    pub fn matches(&self, path: &Path, metadata: &fs::Metadata, days: u64) -> bool {
        let Ok(relative) = path.strip_prefix(&self.root) else {
            return false;
        };
        let parts: Vec<_> = relative.iter().filter_map(|part| part.to_str()).collect();
        let acceptable_depth = if matches!(self.content, Content::Thumbnail) {
            (1..=self.depth).contains(&parts.len())
        } else {
            parts.len() == self.depth
        };
        if !acceptable_depth
            || !metadata.is_file()
            || metadata.nlink() != 1
            || metadata.uid() != unsafe { libc::getuid() }
            || metadata.len() == 0
            || metadata.permissions().readonly()
        {
            return false;
        }
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        let last_use = metadata.atime().max(metadata.mtime()).max(0) as u64;
        if now.saturating_sub(last_use) < days.max(self.days).saturating_mul(86_400) {
            return false;
        }
        let hex = |value: &str, length| {
            value.len() == length
                && value
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        };
        match self.content {
            Content::ChromeCache => parts[0]
                .strip_suffix("_0")
                .or_else(|| parts[0].strip_suffix("_1"))
                .is_some_and(|name| hex(name, 16)),
            Content::Npm => hex(parts[0], 2) && hex(parts[1], 2) && hex(parts[2], 124),
            Content::Go => {
                hex(parts[0], 2)
                    && parts[1]
                        .strip_suffix("-d")
                        .is_some_and(|name| hex(name, 64))
            }
            Content::Clang => {
                parts[0]
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || b"-_".contains(&byte))
                    && parts[1].strip_suffix(".pcm").is_some_and(|name| {
                        name.bytes()
                            .all(|byte| byte.is_ascii_alphanumeric() || b"-_.+".contains(&byte))
                    })
            }
            Content::Diagnostic => parts[0].ends_with(".ips") || parts[0].ends_with(".crash"),
            Content::BrowserHistory => matches!(parts[0], "History" | "History.db"),
            Content::BrowserCookie => matches!(parts[0], "Cookies" | "Cookies.binarycookies"),
            Content::Thumbnail => path.extension().is_some_and(|ext| {
                ["jpg", "jpeg", "png", "webp", "gif"]
                    .iter()
                    .any(|kind| ext.eq_ignore_ascii_case(kind))
            }),
        }
    }

    pub fn verify_content(&self, path: &Path) -> Result<()> {
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(path)?;
        let file_size = file.metadata()?.len();
        let mut prefix = Vec::new();
        file.take(32 * 1024).read_to_end(&mut prefix)?;
        let valid = match self.content {
            Content::ChromeCache => prefix.starts_with(&0xfcfb_6d1b_a772_5c30_u64.to_le_bytes()),
            Content::Clang => prefix.starts_with(b"CPCH"),
            Content::Npm => {
                let relative = path.strip_prefix(&self.root)?;
                let expected = relative
                    .iter()
                    .map(|part| part.to_string_lossy())
                    .collect::<String>();
                file_digest::<sha2::Sha512>(path, file_size)? == expected
            }
            // Go's data object is bound to its SHA-256 name.
            Content::Go => {
                let expected = path
                    .file_name()
                    .and_then(|name| name.to_str())
                    .and_then(|name| name.strip_suffix("-d"));
                expected == Some(file_digest::<sha2::Sha256>(path, file_size)?.as_str())
            }
            Content::Diagnostic => {
                prefix.starts_with(b"Process:")
                    || (prefix.starts_with(b"{")
                        && (find(&prefix, b"\"incident_id\"") || find(&prefix, b"\"bug_type\"")))
            }
            Content::BrowserHistory => prefix.starts_with(b"SQLite format 3\0"),
            Content::BrowserCookie => {
                prefix.starts_with(b"SQLite format 3\0") || prefix.starts_with(b"cook")
            }
            Content::Thumbnail => {
                prefix.starts_with(&[0xff, 0xd8, 0xff])
                    || prefix.starts_with(b"\x89PNG\r\n\x1a\n")
                    || prefix.starts_with(b"GIF87a")
                    || prefix.starts_with(b"GIF89a")
                    || (prefix.starts_with(b"RIFF") && prefix.get(8..12) == Some(b"WEBP"))
            }
        };
        ensure!(valid, "内容与允许清理的类型不符 · {}", path.display());
        Ok(())
    }

    pub fn minimum_depth(&self) -> usize {
        if matches!(self.content, Content::Thumbnail) {
            1
        } else {
            self.depth
        }
    }

    pub fn available(&self, names: &HashSet<String>) -> bool {
        !names.iter().any(|name| {
            self.owners.iter().any(|owner| {
                if name.eq_ignore_ascii_case(owner) {
                    return true;
                }
                name.get(..owner.len())
                    .is_some_and(|prefix| prefix.eq_ignore_ascii_case(owner))
                    && name.get(owner.len()..).is_some_and(|suffix| {
                        suffix.starts_with(" Helper") || suffix.starts_with("AppEx")
                    })
            })
        })
    }
}

pub fn active_processes() -> Result<HashSet<String>> {
    let mut system = System::new()?;
    let sampled = system.refresh_processes_specifics(
        ProcessesToUpdate::All,
        true,
        ProcessRefreshKind::nothing(),
    );
    ensure!(sampled > 0, "无法核对正在运行的进程");
    Ok(system
        .processes()
        .values()
        .map(|process| process.name().to_string_lossy().into_owned())
        .collect())
}

pub fn rules(home: &Path, category: Category) -> Vec<Rule> {
    let mut output = Vec::new();
    if category == Category::ChatCache {
        let apps: [(&str, &str, &[&str]); 2] = [
            ("微信", "com.tencent.xinWeChat", &["WeChat", "Weixin"]),
            ("QQ", "com.tencent.qq", &["QQ", "QQNT"]),
        ];
        for (name, id, owners) in apps {
            let container = home
                .join("Library/Containers")
                .join(id)
                .join("Data/Library");
            for path in [
                home.join("Library/Caches").join(id),
                container.join("Caches"),
            ] {
                output.push(Rule::new(
                    path,
                    if name == "微信" {
                        "微信 · 图片缓存"
                    } else {
                        "QQ · 图片缓存"
                    },
                    Content::Thumbnail,
                    6,
                    14,
                    owners,
                ));
            }
            output.push(Rule::new(
                container.join("Logs"),
                if name == "微信" {
                    "微信 · 诊断日志"
                } else {
                    "QQ · 诊断日志"
                },
                Content::Diagnostic,
                1,
                30,
                owners,
            ));
        }
        return output;
    }
    for (folder, title, binary) in BROWSERS {
        let base = home
            .join(if category == Category::Regenerable {
                "Library/Caches"
            } else {
                "Library/Application Support"
            })
            .join(folder);
        if let Ok(profiles) = fs::read_dir(&base) {
            for entry in profiles.flatten().take(256) {
                let name = entry.file_name();
                let Some(name) = name.to_str() else { continue };
                if !profile_name(name) || entry.file_type().is_err() {
                    continue;
                }
                let path = entry.path();
                let owners: &'static [&'static str] = match binary {
                    "Google Chrome" => &["Google Chrome"],
                    "Microsoft Edge" => &["Microsoft Edge"],
                    "Brave Browser" => &["Brave Browser"],
                    _ => &["Chromium"],
                };
                if category == Category::Regenerable {
                    let cache = path.join("Cache/Cache_Data");
                    let cache = if cache.is_dir() {
                        cache
                    } else {
                        path.join("Cache")
                    };
                    output.push(Rule::new(cache, title, Content::ChromeCache, 1, 7, owners));
                } else {
                    output.push(Rule::new(
                        path.clone(),
                        "浏览历史",
                        Content::BrowserHistory,
                        1,
                        0,
                        owners,
                    ));
                    for cookies in [path.clone(), path.join("Network")] {
                        output.push(Rule::new(
                            cookies,
                            "Cookie",
                            Content::BrowserCookie,
                            1,
                            0,
                            owners,
                        ));
                    }
                }
            }
        }
    }
    if category == Category::Regenerable {
        output.extend([
            Rule::new(
                home.join(".npm/_cacache/content-v2/sha512"),
                "npm 下载缓存",
                Content::Npm,
                3,
                30,
                &["npm", "node", "pnpm", "yarn", "bun"],
            ),
            Rule::new(
                home.join("Library/Caches/go-build"),
                "Go 编译缓存",
                Content::Go,
                2,
                14,
                &["go", "compile", "link", "gopls"],
            ),
            Rule::new(
                home.join("Library/Developer/Xcode/DerivedData/ModuleCache.noindex"),
                "Clang 模块缓存",
                Content::Clang,
                2,
                14,
                &["Xcode", "xcodebuild", "clang", "swift", "swift-frontend"],
            ),
            Rule::new(
                home.join("Library/Logs/DiagnosticReports"),
                "过期崩溃报告",
                Content::Diagnostic,
                1,
                30,
                &["ReportCrash", "diagnosticd"],
            ),
        ]);
    } else {
        output.extend([
            Rule::new(
                home.join("Library/Safari"),
                "Safari 浏览历史",
                Content::BrowserHistory,
                1,
                0,
                &["Safari"],
            ),
            Rule::new(
                home.join("Library/Cookies"),
                "Safari Cookie",
                Content::BrowserCookie,
                1,
                0,
                &["Safari"],
            ),
            Rule::new(
                home.join("Library/Containers/com.apple.Safari/Data/Library/Cookies"),
                "Safari Cookie",
                Content::BrowserCookie,
                1,
                0,
                &["Safari"],
            ),
        ]);
    }
    output
}

pub fn revalidate(path: &Path, home: &Path, category: Category) -> Result<()> {
    let metadata = path.symlink_metadata()?;
    let current = active_processes()?;
    let rule = rules(home, category).into_iter().find(|rule| {
        rule.root
            .canonicalize()
            .is_ok_and(|actual| actual == rule.root)
            && rule.matches(path, &metadata, 0)
            && rule.available(&current)
    });
    let Some(rule) = rule else {
        anyhow::bail!("规则不再匹配或关联程序正在运行");
    };
    rule.verify_content(path)
}

fn profile_name(name: &str) -> bool {
    name == "Default"
        || name.strip_prefix("Profile ").is_some_and(|number| {
            (1..=4).contains(&number.len()) && number.bytes().all(|digit| digit.is_ascii_digit())
        })
}

fn find(bytes: &[u8], pattern: &[u8]) -> bool {
    bytes
        .windows(pattern.len())
        .any(|partial| partial == pattern)
}

fn file_digest<D: sha2::Digest>(path: &Path, size: u64) -> Result<String> {
    let source = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?;
    let mut source = source.take(size.saturating_add(1));
    let mut digest = D::new();
    let mut buffer = [0_u8; 64 * 1024];
    loop {
        let length = source.read(&mut buffer)?;
        if length == 0 {
            break;
        }
        digest.update(&buffer[..length]);
    }
    Ok(digest
        .finalize()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect())
}
