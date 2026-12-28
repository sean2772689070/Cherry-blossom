use std::{
    collections::{BTreeMap, VecDeque},
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

use sysinfo::{CpuRefreshKind, Disks, Networks, ProcessRefreshKind, ProcessesToUpdate, System};

use crate::platform::hardware::{Hardware, SensorReader};

pub const HISTORY_SIZE: usize = 90;
const METER_PERIOD: Duration = Duration::from_secs(1);
const RANKING_PERIOD: Duration = Duration::from_secs(4);
const DEVICE_PERIOD: Duration = Duration::from_secs(5);

#[derive(Clone, Copy, Default)]
pub struct Reading {
    pub cpu: Option<f64>,
    pub memory: Option<f64>,
    pub receive: Option<f64>,
    pub transmit: Option<f64>,
    pub gpu: Option<f64>,
}

#[derive(Clone, Default)]
pub struct Snapshot {
    pub history: VecDeque<Reading>,
    pub memory_used: u64,
    pub memory_total: u64,
    pub cores: Vec<f32>,
    pub volumes: Vec<Volume>,
    pub processes: Vec<ProcessGroup>,
    pub hardware: Hardware,
}

#[derive(Clone)]
pub struct Volume {
    pub name: String,
    pub mount: PathBuf,
    pub available: u64,
    pub capacity: u64,
}

#[derive(Clone, Default)]
pub struct ProcessGroup {
    pub name: String,
    pub count: usize,
    pub cpu: f32,
    pub memory: u64,
}

pub struct Collector {
    system: System,
    networks: Networks,
    disks: Disks,
    sensors: SensorReader,
    last_poll: Option<Instant>,
    last_ranking: Option<Instant>,
    last_devices: Option<Instant>,
    snapshot: Snapshot,
}

impl Collector {
    pub fn new() -> anyhow::Result<Self> {
        Ok(Self {
            system: System::new()?,
            networks: Networks::new()?,
            disks: Disks::new()?,
            sensors: SensorReader::default(),
            last_poll: None,
            last_ranking: None,
            last_devices: None,
            snapshot: Snapshot::default(),
        })
    }

    pub fn poll(&mut self, include_processes: bool, include_hardware: bool) -> &Snapshot {
        let now = Instant::now();
        let elapsed = self.last_poll.map(|last| now - last);
        if elapsed.is_some_and(|elapsed| elapsed < METER_PERIOD) {
            return &self.snapshot;
        }
        self.last_poll = Some(now);

        self.system
            .refresh_cpu_specifics(CpuRefreshKind::nothing().with_usage());
        self.system.refresh_memory();
        self.networks.refresh(true);
        let rates = elapsed
            .filter(|period| *period < Duration::from_secs(30))
            .map(|period| {
                let totals = self
                    .networks
                    .iter()
                    .filter(|(name, _)| *name != "lo0")
                    .fold((0_u64, 0_u64), |(received, sent), (_, interface)| {
                        (
                            received.saturating_add(interface.received()),
                            sent.saturating_add(interface.transmitted()),
                        )
                    });
                let seconds = period.as_secs_f64();
                (totals.0 as f64 / seconds, totals.1 as f64 / seconds)
            });

        self.snapshot.memory_used = self.system.used_memory();
        self.snapshot.memory_total = self.system.total_memory();
        self.snapshot.cores = self.system.cpus().iter().map(sysinfo::Cpu::usage).collect();

        if include_processes
            && self
                .last_ranking
                .is_none_or(|last| now - last >= RANKING_PERIOD)
        {
            self.last_ranking = Some(now);
            self.system.refresh_processes_specifics(
                ProcessesToUpdate::All,
                true,
                ProcessRefreshKind::nothing()
                    .with_cpu()
                    .with_memory()
                    .with_exe(sysinfo::UpdateKind::OnlyIfNotSet),
            );
            self.snapshot.processes = application_ranking(&self.system);
        }
        if self
            .last_devices
            .is_none_or(|last| now - last >= DEVICE_PERIOD)
        {
            self.last_devices = Some(now);
            self.disks.refresh(true);
            self.snapshot.volumes = self
                .disks
                .iter()
                .map(|disk| Volume {
                    name: disk.name().to_string_lossy().into_owned(),
                    mount: disk.mount_point().to_owned(),
                    available: disk.available_space(),
                    capacity: disk.total_space(),
                })
                .collect();
            if include_hardware {
                self.snapshot.hardware = self.sensors.read();
            }
        }
        if self.snapshot.history.len() >= HISTORY_SIZE {
            self.snapshot.history.pop_front();
        }
        self.snapshot.history.push_back(Reading {
            cpu: elapsed.map(|_| self.system.global_cpu_usage().into()),
            memory: ratio(self.snapshot.memory_used, self.snapshot.memory_total),
            receive: rates.map(|rate| rate.0),
            transmit: rates.map(|rate| rate.1),
            gpu: self.snapshot.hardware.gpu,
        });
        &self.snapshot
    }

    pub fn reset(&mut self) {
        self.last_poll = None;
        self.last_ranking = None;
        self.last_devices = None;
        self.snapshot.history.clear();
    }
}

fn application_ranking(system: &System) -> Vec<ProcessGroup> {
    let mut groups = BTreeMap::<&Path, ProcessGroup>::new();
    for process in system.processes().values() {
        let app = process.exe().and_then(|path| {
            path.ancestors()
                .filter(|ancestor| {
                    ancestor
                        .extension()
                        .is_some_and(|extension| extension == "app")
                })
                .last()
        });
        let Some(app) = app else { continue };
        let group = groups.entry(app).or_insert_with(|| ProcessGroup {
            name: app
                .file_stem()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned(),
            ..ProcessGroup::default()
        });
        group.cpu += process.cpu_usage();
        group.count += 1;
        group.memory = group
            .memory
            .saturating_add(footprint(process.pid()).unwrap_or_else(|| process.memory()));
    }
    let mut ranking: Vec<_> = groups.into_values().collect();
    ranking.sort_by(|left, right| {
        right
            .memory
            .cmp(&left.memory)
            .then_with(|| left.name.cmp(&right.name))
    });
    ranking
}

fn footprint(pid: sysinfo::Pid) -> Option<u64> {
    let mut value = std::mem::MaybeUninit::<libc::rusage_info_v2>::uninit();
    // proc_pid_rusage initializes a V2 buffer on success.
    let status = unsafe {
        libc::proc_pid_rusage(
            pid.as_u32() as i32,
            libc::RUSAGE_INFO_V2,
            value.as_mut_ptr().cast(),
        )
    };
    (status == 0).then(|| unsafe { value.assume_init() }.ri_phys_footprint)
}

pub fn ratio(used: u64, total: u64) -> Option<f64> {
    (total != 0).then(|| (100.0 * used as f64 / total as f64).clamp(0., 100.))
}

pub fn capacity(bytes: u64) -> String {
    units(bytes as f64, 1024., ["B", "KiB", "MiB", "GiB", "TiB"])
}

pub fn transfer(value: Option<f64>) -> String {
    value.map_or_else(
        || "—".into(),
        |value| format!("{}/s", units(value, 1000., ["B", "KB", "MB", "GB", "TB"])),
    )
}

pub fn percentage(value: Option<f64>) -> String {
    value.map_or_else(|| "—".into(), |value| format!("{value:.1}%"))
}

fn units(mut amount: f64, base: f64, units: [&str; 5]) -> String {
    for (index, unit) in units.into_iter().enumerate() {
        if amount < base || index == units.len() - 1 {
            return if index == 0 {
                format!("{amount:.0} {unit}")
            } else {
                format!("{amount:.1} {unit}")
            };
        }
        amount /= base;
    }
    unreachable!()
}
