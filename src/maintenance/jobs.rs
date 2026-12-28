use std::{
    fs::{File, OpenOptions},
    os::{fd::AsRawFd, unix::fs::OpenOptionsExt},
    path::Path,
    process::{Command, Stdio},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use super::{Cancellation, Item, tools};
use crate::store::{Store, create_private_dir, read_json, write_json};

#[derive(Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
enum Phase {
    Waiting,
    Running,
    Finished,
    Failed,
    Cancelled,
}

#[derive(Clone, Deserialize, Serialize)]
struct Job {
    id: Uuid,
    tool: String,
    phase: Phase,
    message: String,
    time: u64,
}

#[derive(Default, Deserialize, Serialize)]
struct Queue {
    jobs: Vec<Job>,
}

pub fn enqueue(tools: Vec<String>, store: &Store) -> Result<String> {
    ensure!(!store.preview, "预览模式下不会更新工具链");
    ensure!(
        !tools.is_empty()
            && tools.len() <= 12
            && tools
                .iter()
                .all(|spec| super::tools::update_target(spec).is_ok()),
        "请输入工具和明确的目标版本，例如 node@26.13.0"
    );
    let mut added = 0;
    update(store, |queue| {
        for tool in tools {
            if queue.jobs.iter().any(|job| {
                same_tool(&job.tool, &tool) && matches!(job.phase, Phase::Waiting | Phase::Running)
            }) {
                continue;
            }
            queue.jobs.push(Job {
                id: Uuid::new_v4(),
                tool,
                phase: Phase::Waiting,
                message: String::new(),
                time: now(),
            });
            added += 1;
        }
    })?;
    start_worker()?;
    Ok(format!("已加入 {added} 个后台任务"))
}

pub fn list(store: &Store) -> Result<Vec<Item>> {
    let queue = load(store)?;
    let mut items = queue
        .jobs
        .into_iter()
        .rev()
        .map(|job| {
            let phase = match job.phase {
                Phase::Waiting => "等待",
                Phase::Running => "运行中",
                Phase::Finished => "完成",
                Phase::Failed => "失败",
                Phase::Cancelled => "已取消",
            };
            let mut context = phase.to_owned();
            if !job.message.is_empty() {
                context.push_str(&format!(" · {}", job.message));
            }
            Item::info(job.tool, context)
        })
        .collect::<Vec<_>>();
    let previous = store.data.join("previous-v1/DevelopmentJobs/queue.json");
    if previous.is_file() {
        #[derive(Deserialize)]
        struct OldJob {
            status: String,
            request: OldRequest,
            message: String,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct OldRequest {
            kind: String,
            tool: Option<String>,
            manager: Option<String>,
            legacy_id: Option<String>,
            version: Option<String>,
        }
        #[derive(Deserialize)]
        struct OldQueue {
            jobs: Vec<OldJob>,
        }
        match read_json::<OldQueue>(&previous) {
            Ok(old) => items.extend(old.jobs.into_iter().rev().take(100).map(|job| {
                let request = job.request;
                let title = request
                    .tool
                    .or(request.manager)
                    .or(request.legacy_id)
                    .unwrap_or(request.kind);
                let title = request
                    .version
                    .map_or(title.clone(), |version| format!("{title}@{version}"));
                let state = match job.status.as_str() {
                    "succeeded" => "完成",
                    "failed" => "失败",
                    "cancelled" => "已取消",
                    _ => "已中断",
                };
                Item::info(title, format!("旧版记录 · {state} · {}", job.message))
            })),
            Err(error) => items.push(Item::info("旧版任务记录已备份", format!("{error:#}"))),
        }
    }
    Ok(items)
}

pub fn retry(store: &Store) -> Result<String> {
    ensure!(!store.preview, "预览模式下不会重试工具链任务");
    let mut count = 0;
    update(store, |queue| {
        let mut active: std::collections::HashSet<_> = queue
            .jobs
            .iter()
            .filter(|job| matches!(job.phase, Phase::Waiting | Phase::Running))
            .map(|job| name(&job.tool).to_owned())
            .collect();
        for job in queue.jobs.iter_mut().rev() {
            if job.phase == Phase::Failed && active.insert(name(&job.tool).to_owned()) {
                job.phase = Phase::Waiting;
                job.message.clear();
                count += 1;
            }
        }
    })?;
    start_worker()?;
    Ok(format!("已重试 {count} 项"))
}

pub fn cancel_waiting(store: &Store) -> Result<String> {
    ensure!(!store.preview, "预览模式下不会编辑后台队列");
    let mut count = 0;
    update(store, |queue| {
        for job in queue
            .jobs
            .iter_mut()
            .filter(|job| job.phase == Phase::Waiting)
        {
            job.phase = Phase::Cancelled;
            count += 1;
        }
    })?;
    Ok(format!("已取消 {count} 个等待任务"))
}

pub fn worker(store: &Store) -> Result<()> {
    ensure!(!store.preview, "预览模式下不运行更新任务");
    let Ok(worker_lock) = lock(
        &store.data.join("development-worker.lock"),
        libc::LOCK_EX | libc::LOCK_NB,
    ) else {
        return Ok(());
    };
    update(store, |queue| {
        for job in queue
            .jobs
            .iter_mut()
            .filter(|job| job.phase == Phase::Running)
        {
            job.phase = Phase::Failed;
            job.message = "上次运行中断，可在核对版本后重试".into();
        }
    })?;
    loop {
        let mut next = None;
        update(store, |queue| {
            if let Some(job) = queue
                .jobs
                .iter_mut()
                .find(|job| job.phase == Phase::Waiting)
            {
                job.phase = Phase::Running;
                next = Some(job.clone());
            }
        })?;
        let Some(job) = next else {
            drop(worker_lock);
            if load(store)?
                .jobs
                .iter()
                .any(|job| job.phase == Phase::Waiting)
            {
                start_worker()?;
            }
            return Ok(());
        };
        let result = tools::apply_update(&job.tool, store, &Cancellation::default());
        update(store, |queue| {
            if let Some(target) = queue.jobs.iter_mut().find(|target| target.id == job.id) {
                let (phase, message) = match result {
                    Ok(text) => (Phase::Finished, text),
                    Err(error) => (Phase::Failed, format!("{error:#}")),
                };
                target.phase = phase;
                target.message = message.chars().take(2048).collect();
            }
        })?;
    }
}

pub fn daily_check(store: &Store) {
    if store.preview {
        return;
    }
    let Ok(_lock) = lock(
        &store.data.join("development-check.lock"),
        libc::LOCK_EX | libc::LOCK_NB,
    ) else {
        return;
    };
    let path = store.data.join("development-check.json");
    let previous = read_json::<Daily>(&path).unwrap_or_default();
    if now().saturating_sub(previous.time) < 86_400 {
        return;
    }
    let checks = tools::check_versions(&Cancellation::default()).unwrap_or_default();
    let available = checks
        .iter()
        .filter(|version| version.current != version.latest && !version.latest.is_empty())
        .count();
    let _ = write_json(
        &path,
        &Daily {
            time: now(),
            available,
        },
    );
}

pub fn available(store: &Store) -> usize {
    read_json::<Daily>(&store.data.join("development-check.json"))
        .map_or(0, |state| state.available)
}

#[derive(Default, Deserialize, Serialize)]
struct Daily {
    time: u64,
    available: usize,
}

fn update(store: &Store, modify: impl FnOnce(&mut Queue)) -> Result<()> {
    create_private_dir(&store.data)?;
    let _lock = lock(&store.data.join("development.lock"), libc::LOCK_EX)?;
    let mut current = load(store)?;
    modify(&mut current);
    if current.jobs.len() > 1000 {
        let remove = current.jobs.len() - 1000;
        let mut removed = 0;
        current.jobs.retain(|job| {
            let prune = removed < remove && !matches!(job.phase, Phase::Waiting | Phase::Running);
            if prune {
                removed += 1;
            }
            !prune
        });
    }
    write_json(&store.data.join("development.json"), &current)
}

fn load(store: &Store) -> Result<Queue> {
    let path = store.data.join("development.json");
    if !path.exists() {
        return Ok(Queue::default());
    }
    read_json(&path)
}

fn lock(path: &Path, mode: libc::c_int) -> Result<File> {
    let file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(path)?;
    // The file descriptor owns the lock for the caller's scope.
    ensure!(
        unsafe { libc::flock(file.as_raw_fd(), mode) } == 0,
        "后台任务正在运行"
    );
    Ok(file)
}

fn start_worker() -> Result<()> {
    let executable = std::env::current_exe().context("找不到后台任务可执行文件")?;
    Command::new(executable)
        .arg("--development-worker")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    Ok(())
}

fn name(spec: &str) -> &str {
    spec.split_once('@').map_or(spec, |(name, _)| name)
}

fn same_tool(first: &str, second: &str) -> bool {
    name(first) == name(second)
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or(Duration::ZERO)
        .as_secs()
}
