use std::{
    collections::{BTreeMap, VecDeque},
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

use sysinfo::{CpuRefreshKind, Disks, Networks, ProcessRefreshKind, ProcessesToUpdate, System};

use crate::platform::hardware::{Hardware, SensorReader};

const HISTORY_SIZE: usize = 301;
const METER_PERIOD: Duration = Duration::from_secs(1);
const RANKING_PERIOD: Duration = Duration::from_secs(4);
const DEVICE_PERIOD: Duration = Duration::from_secs(5);

#[derive(Clone, Copy, Default, serde::Deserialize, serde::Serialize)]
#[serde(default)]
pub struct Reading {
    pub timestamp: u64,
    pub disk_read: Option<f64>,
    pub disk_write: Option<f64>,
    pub fan_rpm: Option<f64>,
    pub cpu: Option<f64>,
    pub memory: Option<f64>,
    pub receive: Option<f64>,
    pub transmit: Option<f64>,
    pub gpu: Option<f64>,
    pub temperature: Option<f64>,
}

impl Reading {
    pub fn signals(self) -> [Option<f64>; 9] {
        [
            self.cpu,
            self.memory,
            self.receive,
            self.transmit,
            self.gpu,
            self.temperature,
            self.disk_read,
            self.disk_write,
            self.fan_rpm,
        ]
    }

    pub fn from_signals(timestamp: u64, signals: [Option<f64>; 9]) -> Self {
        let [
            cpu,
            memory,
            receive,
            transmit,
            gpu,
            temperature,
            disk_read,
            disk_write,
            fan_rpm,
        ] = signals;
        Self {
            timestamp,
            cpu,
            memory,
            receive,
            transmit,
            gpu,
            temperature,
            disk_read,
            disk_write,
            fan_rpm,
        }
    }
}

#[derive(Clone, serde::Deserialize, serde::Serialize)]
pub struct NetworkInterface {
    pub name: String,
    pub addresses: Vec<String>,
    pub mtu: u64,
    pub receive: Option<f64>,
    pub transmit: Option<f64>,
}

#[derive(Clone, Default, serde::Deserialize, serde::Serialize)]
#[serde(default)]
pub struct Snapshot {
    pub history: VecDeque<Reading>,
    pub minute_history: Vec<Reading>,
    pub interfaces: Vec<NetworkInterface>,
    pub memory_used: u64,
    pub memory_total: u64,
    pub memory_details: Option<MemoryDetails>,
    pub swap_used: u64,
    pub swap_total: u64,
    pub cores: Vec<f32>,
    pub volumes: Vec<Volume>,
    pub processes: Vec<ProcessGroup>,
    pub hardware: Hardware,
}

#[derive(Clone, serde::Deserialize, serde::Serialize)]
pub struct Volume {
    pub name: String,
    pub mount: PathBuf,
    pub available: u64,
    pub capacity: u64,
    #[serde(default)]
    pub filesystem: String,
}

impl Snapshot {
    pub fn system_volume(&self) -> Option<&Volume> {
        self.volumes
            .iter()
            .find(|volume| volume.mount == Path::new("/System/Volumes/Data"))
            .or_else(|| {
                self.volumes
                    .iter()
                    .find(|volume| volume.mount == Path::new("/"))
            })
    }

    pub fn network_peak(&self) -> f64 {
        self.history.iter().fold(1024_f64, |peak, point| {
            peak.max(point.receive.unwrap_or_default())
                .max(point.transmit.unwrap_or_default())
        })
    }
}

impl Volume {
    pub fn used_ratio(&self) -> Option<f64> {
        ratio(self.capacity.saturating_sub(self.available), self.capacity)
    }
}

#[derive(Clone, Default, serde::Deserialize, serde::Serialize)]
pub struct ProcessGroup {
    pub name: String,
    pub path: PathBuf,
    pub count: usize,
    pub cpu: f32,
    pub memory: u64,
}

#[derive(Clone, Copy, serde::Deserialize, serde::Serialize)]
pub struct MemoryDetails {
    pub app: u64,
    pub wired: u64,
    pub compressed: u64,
    pub cached: u64,
    pub pressure: Option<i32>,
}

impl MemoryDetails {
    pub fn pressure_text(self) -> &'static str {
        match self.pressure {
            Some(pressure) if pressure >= 4 => "较高",
            Some(pressure) if pressure >= 2 => "升高",
            Some(_) => "正常",
            None => "不可用",
        }
    }
}

pub fn memory_pressure() -> Option<i32> {
    let mut pressure: i32 = 0;
    let mut size = size_of::<i32>();
    let status = unsafe {
        libc::sysctlbyname(
            c"kern.memorystatus_vm_pressure_level".as_ptr(),
            std::ptr::from_mut(&mut pressure).cast(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    };
    (status == 0 && size == size_of::<i32>()).then_some(pressure)
}

fn memory_details() -> Option<MemoryDetails> {
    let mut vm = std::mem::MaybeUninit::<libc::vm_statistics64_data_t>::zeroed();
    let mut slots = libc::HOST_VM_INFO64_COUNT;
    // The Mach port and the caller-owned statistics buffer both live through this call.
    #[allow(deprecated)]
    let status = unsafe {
        let host = libc::mach_host_self();
        let status = libc::host_statistics64(
            host,
            libc::HOST_VM_INFO64,
            vm.as_mut_ptr().cast(),
            &mut slots,
        );
        crate::platform::system::mach_port_deallocate(libc::mach_task_self(), host);
        status
    };
    if status != libc::KERN_SUCCESS || slots < libc::HOST_VM_INFO64_COUNT {
        return None;
    }
    let vm = unsafe { vm.assume_init() };
    let page = u64::try_from(unsafe { libc::sysconf(libc::_SC_PAGESIZE) }).ok()?;
    let bytes = |pages| u64::from(pages) * page;
    Some(MemoryDetails {
        app: bytes(vm.internal_page_count.saturating_sub(vm.purgeable_count)),
        wired: bytes(vm.wire_count),
        compressed: bytes(vm.compressor_page_count),
        cached: bytes(vm.external_page_count.saturating_add(vm.purgeable_count)),
        pressure: memory_pressure(),
    })
}

pub struct Collector {
    system: System,
    networks: Networks,
    disks: Disks,
    sensors: SensorReader,
    last_poll: Option<Instant>,
    last_ranking: Option<Instant>,
    last_devices: Option<Instant>,
    disk_counters: BTreeMap<u64, [u64; 2]>,
    network_counters: BTreeMap<std::ffi::OsString, [u64; 2]>,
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
            disk_counters: BTreeMap::new(),
            network_counters: BTreeMap::new(),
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
        let period = elapsed.filter(|period| *period < Duration::from_secs(30));
        let counters = crate::platform::disk_io::counters().unwrap_or_default();
        let disk_rates =
            period.and_then(|period| total_rates(&self.disk_counters, &counters, period));
        self.disk_counters = counters;

        let network_counters: BTreeMap<_, _> = self
            .networks
            .iter()
            .filter(|(name, _)| *name != "lo0")
            .map(|(name, data)| {
                (
                    name.clone(),
                    [data.total_received(), data.total_transmitted()],
                )
            })
            .collect();
        let rates = period
            .and_then(|period| total_rates(&self.network_counters, &network_counters, period));
        self.snapshot.interfaces = network_counters
            .iter()
            .map(|(name, current)| {
                let data = &self.networks[name];
                let rates = period.and_then(|period| {
                    counter_rates(*self.network_counters.get(name)?, *current, period)
                });
                NetworkInterface {
                    name: name.to_string_lossy().into_owned(),
                    addresses: data.ip_networks().iter().map(ToString::to_string).collect(),
                    mtu: data.mtu(),
                    receive: rates.map(|rate| rate[0]),
                    transmit: rates.map(|rate| rate[1]),
                }
            })
            .collect();
        self.network_counters = network_counters;

        self.snapshot.memory_used = self.system.used_memory();
        self.snapshot.memory_total = self.system.total_memory();
        self.snapshot.memory_details = memory_details();
        self.snapshot.swap_used = self.system.used_swap();
        self.snapshot.swap_total = self.system.total_swap();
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
                    filesystem: disk.file_system().to_string_lossy().into_owned(),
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
            timestamp: crate::metrics_history::timestamp(),
            cpu: period.map(|_| self.system.global_cpu_usage().into()),
            memory: ratio(self.snapshot.memory_used, self.snapshot.memory_total),
            receive: rates.map(|rate| rate[0]),
            transmit: rates.map(|rate| rate[1]),
            gpu: self.snapshot.hardware.gpu,
            temperature: self.snapshot.hardware.temperature,
            disk_read: disk_rates.map(|rate| rate[0]),
            disk_write: disk_rates.map(|rate| rate[1]),
            fan_rpm: self.snapshot.hardware.fans.first().copied(),
        });
        &self.snapshot
    }

    pub fn reset(&mut self) {
        self.last_poll = None;
        self.last_ranking = None;
        self.last_devices = None;
        self.disk_counters.clear();
        self.network_counters.clear();
    }
}

fn counter_rates(previous: [u64; 2], current: [u64; 2], elapsed: Duration) -> Option<[f64; 2]> {
    let seconds = elapsed.as_secs_f64();
    if seconds == 0. {
        return None;
    }
    Some([
        current[0].checked_sub(previous[0])? as f64 / seconds,
        current[1].checked_sub(previous[1])? as f64 / seconds,
    ])
}

fn total_rates<K: Ord>(
    previous: &BTreeMap<K, [u64; 2]>,
    current: &BTreeMap<K, [u64; 2]>,
    elapsed: Duration,
) -> Option<[f64; 2]> {
    let mut samples = current
        .iter()
        .filter_map(|(key, values)| counter_rates(*previous.get(key)?, *values, elapsed));
    let baseline = samples.next()?;
    Some(samples.fold(baseline, |total, rate| {
        [total[0] + rate[0], total[1] + rate[1]]
    }))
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
            path: app.to_owned(),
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

#[cfg(test)]
mod rate_tests {
    use super::*;

    #[test]
    fn ignores_unpaired_and_reset_counters_without_spikes() {
        let old = BTreeMap::from([(0, [200, 300]), (1, [100, 100]), (2, [80, 90])]);
        let new = BTreeMap::from([(0, [400, 600]), (1, [5, 150]), (3, [1_000_000, 4_000_000])]);
        assert_eq!(
            total_rates(&old, &new, Duration::from_secs(2)),
            Some([100., 150.])
        );
        assert_eq!(
            total_rates(&BTreeMap::new(), &new, Duration::from_secs(2)),
            None
        );
    }
}
