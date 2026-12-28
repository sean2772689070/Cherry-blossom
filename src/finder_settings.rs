use std::{
    collections::{BTreeMap, HashSet},
    fs::OpenOptions,
    io::Read,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
};

use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};

#[derive(Clone, Deserialize, Serialize)]
#[serde(default, rename_all = "camelCase")]
pub struct FinderSettings {
    pub schema: u8,
    pub enabled: bool,
    pub actions: Vec<String>,
    pub file_types: Vec<FileType>,
    pub applications: Vec<OpenApp>,
    pub directories: Vec<Directory>,
    pub menu: Vec<MenuNode>,
    pub monitored_paths: Vec<PathBuf>,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FileType {
    pub id: String,
    pub name: String,
    pub file_extension: String,
    pub template_path: Option<PathBuf>,
    pub open_app_path: Option<PathBuf>,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OpenApp {
    pub id: String,
    pub name: String,
    pub path: PathBuf,
    #[serde(default)]
    pub arguments: Vec<String>,
    #[serde(default)]
    pub environment: BTreeMap<String, String>,
    #[serde(default)]
    pub new_instance: bool,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct Directory {
    pub id: String,
    pub name: String,
    pub path: PathBuf,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MenuNode {
    pub id: Option<String>,
    pub item_type: Option<String>,
    pub r#type: String,
    pub title: Option<String>,
    #[serde(default)]
    pub children: Option<Vec<MenuNode>>,
}

impl Default for FinderSettings {
    fn default() -> Self {
        Self {
            schema: 1,
            enabled: false,
            file_types: Vec::new(),
            applications: Vec::new(),
            directories: Vec::new(),
            menu: Vec::new(),
            monitored_paths: Vec::new(),
            actions: [
                "copy-path",
                "hide",
                "unhide",
                "archive-compress",
                "archive-extract",
            ]
            .into_iter()
            .map(str::to_owned)
            .collect(),
        }
    }
}

impl FinderSettings {
    pub fn enabled_action(&self, action: &str) -> bool {
        self.enabled && self.actions.iter().any(|id| id == action)
    }

    pub fn decode(source: &str) -> Result<Self> {
        ensure!(source.len() <= 512 * 1024, "访达配置文件超过 512 KiB");
        let config: Self = serde_json::from_str(source)?;
        ensure!(
            config.schema == 1
                && config.actions.len() <= 64
                && valid_entries(
                    config
                        .file_types
                        .iter()
                        .map(|entry| (&entry.id, &entry.name))
                )
                && valid_entries(
                    config
                        .directories
                        .iter()
                        .map(|entry| (&entry.id, &entry.name))
                )
                && valid_entries(
                    config
                        .applications
                        .iter()
                        .map(|entry| (&entry.id, &entry.name))
                )
                && config.monitored_paths.len() <= 128
                && valid_menu(&config.menu, 0, &mut 0),
            "访达配置版本、标识或菜单层级无效"
        );
        ensure!(
            config
                .applications
                .iter()
                .all(|entry| entry.path.is_absolute()
                    && entry.arguments.len() <= 64
                    && entry.environment.len() <= 64
                    && entry
                        .arguments
                        .iter()
                        .all(|value| value.len() <= 4096 && !value.contains('\0'))
                    && entry.environment.iter().all(|(key, value)| {
                        !key.is_empty()
                            && key
                                .bytes()
                                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
                            && value.len() <= 4096
                            && !value.contains('\0')
                    })),
            "访达应用快捷项包含无效路径、参数或环境变量"
        );
        ensure!(
            config
                .directories
                .iter()
                .all(|entry| entry.path.is_absolute())
                && config.monitored_paths.iter().all(|path| path.is_absolute())
                && config.file_types.iter().all(|entry| {
                    let ext = entry.file_extension.trim_start_matches('.');
                    (1..=12).contains(&ext.len())
                        && ext.bytes().all(|byte| byte.is_ascii_alphanumeric())
                        && entry
                            .template_path
                            .as_ref()
                            .is_none_or(|path| path.as_os_str().is_empty() || path.is_absolute())
                        && entry
                            .open_app_path
                            .as_ref()
                            .is_none_or(|path| path.as_os_str().is_empty() || path.is_absolute())
                }),
            "访达目录、模板路径或文件扩展名无效"
        );
        Ok(config)
    }

    pub fn read(path: &Path) -> Result<Self> {
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path)?;
        ensure!(file.metadata()?.is_file(), "访达配置不是普通文件");
        let mut text = String::new();
        file.take(512 * 1024 + 1).read_to_string(&mut text)?;
        Self::decode(&text)
    }

    pub fn user_directory(home: &Path) -> PathBuf {
        home.join("Library/Application Support/Cherry blossom/finder.json")
    }
}

fn valid_entries<'a>(entries: impl ExactSizeIterator<Item = (&'a String, &'a String)>) -> bool {
    if entries.len() > 128 {
        return false;
    }
    let mut ids = HashSet::new();
    entries.into_iter().all(|(id, name)| {
        (1..=128).contains(&id.len())
            && id
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || b"_.-".contains(&byte))
            && (1..=256).contains(&name.len())
            && !name.contains(['\0', '\n', '\r'])
            && ids.insert(id)
    })
}

fn valid_menu(nodes: &[MenuNode], depth: usize, count: &mut usize) -> bool {
    if depth > 8 {
        return nodes.is_empty();
    }
    nodes.iter().all(|node| {
        *count += 1;
        *count <= 512
            && node
                .children
                .as_ref()
                .is_none_or(|children| valid_menu(children, depth + 1, count))
    })
}
