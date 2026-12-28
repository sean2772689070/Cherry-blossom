pub mod apps;
pub mod archive;
pub mod files;
pub mod finder;
pub mod history;
pub mod jobs;
mod policy;
pub mod tools;

use std::{
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

use anyhow::{Result, bail};

#[derive(Clone, Default)]
pub struct Cancellation(Arc<AtomicBool>);

impl Cancellation {
    pub fn cancel(&self) {
        self.0.store(true, Ordering::Relaxed);
    }
    pub fn check(&self) -> Result<()> {
        if self.0.load(Ordering::Relaxed) {
            bail!("已取消");
        }
        Ok(())
    }
}

#[derive(Clone)]
pub struct Item {
    pub title: String,
    pub context: String,
    pub bytes: Option<u64>,
    pub path: Option<PathBuf>,
    pub candidate: Option<history::Candidate>,
    pub restore: Option<history::Receipt>,
    pub legacy: Option<tools::legacy::Legacy>,
}

impl Item {
    pub fn info(title: impl Into<String>, context: impl Into<String>) -> Self {
        Self {
            title: title.into(),
            context: context.into(),
            bytes: None,
            path: None,
            candidate: None,
            restore: None,
            legacy: None,
        }
    }
}
