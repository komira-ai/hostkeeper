//! Each host's capacity baseline (`docs/design/host-health-alerts.md`, section 4.3): what the
//! coordinator keeps of a host to tell, from the capacity its daemon reports, that part of the
//! machine is gone: its high-water marks (the most memory, the memory slots, CPUs, disks and
//! interfaces with a carrier it has reported since an operator last rebaselined it), the last
//! report, the boot of that report, and the `capacity_short` assertions not yet ended. It also
//! holds the installed memory the host's inventory record names, which makes a host's reports
//! judged from its first.
//!
//! A heartbeat's health is judged by [`Coordinator::judge_health`]: the baseline is read, the pure
//! judge ([`judge`]) answers the baseline it becomes and the records the report owes the host's
//! log (`capacity_short`, `unexpected_reboot`), the records are written, and the baseline is put
//! when it changed. Records go first: a baseline put after them whose write failed is judged again
//! by the next heartbeat, and a record written again by its id is left as it is.
//!
//! The baselines are kept in the database's table `host_baselines`, in the file
//! `<state-file>.baselines` (`crate::baseline_files`), or, for a coordinator with neither, in
//! memory ([`MemoryBaselines`]), behind [`BaselineStore`]. Every field of a baseline reads as its
//! default when a stored document lacks it, so a field a later release adds is additive.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, PoisonError};

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_wire::{HostId, Platform};
use serde::{Deserialize, Serialize};

use crate::service::Coordinator;

#[path = "baseline_judge.rs"]
mod judge;

use judge::{Judged, ended_record};

/// The name of the SMBIOS source in a host's health.
const SMBIOS: &str = "smbios";

/// One populated memory slot.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Slot {
    /// The slot, as the SMBIOS table names it (`DIMM D1`).
    #[serde(default)]
    pub(crate) locator: String,
    /// The module's size.
    #[serde(default)]
    pub(crate) size_bytes: u64,
}

/// One physical disk.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Disk {
    /// Its block device name.
    #[serde(default)]
    pub(crate) name: String,
    /// Its size.
    #[serde(default)]
    pub(crate) size_bytes: u64,
    /// The first 8 bytes of the SHA-256 of its serial; 0 when it reports none.
    #[serde(default)]
    pub(crate) serial_digest: u64,
}

/// One network interface that has a carrier.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Nic {
    /// Its name.
    #[serde(default)]
    pub(crate) name: String,
    /// Its link speed, megabits per second.
    #[serde(default)]
    pub(crate) speed_mbps: u32,
}

/// A host's capacity as one report gave it, or as the baseline holds it (its high-water marks).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Capacity {
    /// The kernel's `MemTotal`, KiB; 0: not read.
    #[serde(default)]
    pub(crate) mem_total_kib: u64,
    /// The memory slots with a module.
    #[serde(default)]
    pub(crate) memory_devices: Vec<Slot>,
    /// The CPUs present.
    #[serde(default)]
    pub(crate) cpus_present: u32,
    /// The physical disks.
    #[serde(default)]
    pub(crate) disks: Vec<Disk>,
    /// The interfaces that have a carrier.
    #[serde(default)]
    pub(crate) nics: Vec<Nic>,
}

impl Capacity {
    /// The capacity `said` reports: its populated memory slots, its disks, and its interfaces that
    /// have a carrier.
    pub(crate) fn of(said: &agent::Baseline) -> Self {
        Self {
            mem_total_kib: said.mem_total_kib,
            memory_devices: said
                .memory_devices
                .iter()
                .filter(|device| device.size_bytes > 0)
                .map(|device| Slot {
                    locator: device.locator.clone(),
                    size_bytes: device.size_bytes,
                })
                .collect(),
            cpus_present: said.cpus_present,
            disks: said
                .disks
                .iter()
                .map(|disk| Disk {
                    name: disk.name.clone(),
                    size_bytes: disk.size_bytes,
                    serial_digest: disk.serial_digest,
                })
                .collect(),
            nics: said
                .nics
                .iter()
                .filter(|nic| nic.speed_mbps > 0)
                .map(|nic| Nic {
                    name: nic.name.clone(),
                    speed_mbps: nic.speed_mbps,
                })
                .collect(),
        }
    }
}

/// A `capacity_short` assertion not yet ended.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Open {
    /// What is short: the record's subject (`DIMM D1`, `CPUs`, `nvme1n1`).
    #[serde(default)]
    pub(crate) finding: String,
    /// The record's component.
    #[serde(default)]
    pub(crate) component: String,
    /// The `event_id` of the assertion.
    #[serde(default)]
    pub(crate) event_id: String,
}

/// What the coordinator keeps of one host (every field reads as its default when a document lacks
/// it: the document is additive).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct HostBaseline {
    /// The installed memory the host's inventory record names, bytes; 0: none.
    #[serde(default)]
    pub(crate) installed_memory_bytes: u64,
    /// The populated memory slots the inventory names; 0: none.
    #[serde(default)]
    pub(crate) memory_modules: u32,
    /// Whether an operator rebaselined the host.
    #[serde(default)]
    pub(crate) confirmed: bool,
    /// The high-water marks since the last rebaseline.
    #[serde(default)]
    pub(crate) high: Capacity,
    /// The last report judged (or kept, while the baseline is not judged).
    #[serde(default)]
    pub(crate) last: Capacity,
    /// The boot of the last report.
    #[serde(default)]
    pub(crate) boot_id: String,
    /// When the coordinator first had a report of that boot, by its own clock.
    #[serde(default)]
    pub(crate) boot_first_unix: u64,
    /// The `capacity_short` assertions not yet ended.
    #[serde(default)]
    pub(crate) open: Vec<Open>,
}

/// Where a coordinator keeps the hosts' baselines.
pub(crate) trait BaselineStore: Send + Sync {
    /// The baseline of `host`; none when the store holds none.
    ///
    /// # Errors
    /// Why the store could not be read.
    fn get(&self, host: &str) -> Result<Option<HostBaseline>, String>;

    /// Every host's baseline, by host id.
    ///
    /// # Errors
    /// Why the store could not be read.
    fn all(&self) -> Result<BTreeMap<String, HostBaseline>, String>;

    /// Keeps `baseline` as the baseline of `host`, in place of the one held.
    ///
    /// # Errors
    /// Why the store could not be written: the one held is then as it was.
    fn put(&self, host: &str, baseline: &HostBaseline) -> Result<(), String>;
}

/// The baselines in memory: a coordinator with no state file and no database, and every test.
#[derive(Debug, Default)]
pub(crate) struct MemoryBaselines(Mutex<BTreeMap<String, HostBaseline>>);

impl BaselineStore for MemoryBaselines {
    fn get(&self, host: &str) -> Result<Option<HostBaseline>, String> {
        let held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        Ok(held.get(host).cloned())
    }

    fn all(&self) -> Result<BTreeMap<String, HostBaseline>, String> {
        Ok(self
            .0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone())
    }

    fn put(&self, host: &str, baseline: &HostBaseline) -> Result<(), String> {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(host.to_owned(), baseline.clone());
        Ok(())
    }
}

/// Why a rebaseline was refused.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum RebaselineError {
    /// The coordinator holds no baseline of the host, or its last report is empty: there is
    /// nothing to baseline it to.
    NoBaseline,
    /// The store or the log could not be read or written.
    Store(String),
}

impl Coordinator {
    /// The same coordinator keeping the hosts' baselines in `store` instead of in its memory.
    #[must_use]
    pub(crate) fn with_baselines(mut self, store: Arc<dyn BaselineStore>) -> Self {
        self.health.baselines = store;
        self
    }

    /// Sets the installed memory of `host_id` to `bytes` in `modules` (both 0 clears it), and
    /// keeps the rest of the host's baseline. A host the coordinator holds no baseline of and
    /// whose memory is cleared is left with none.
    ///
    /// # Errors
    /// Why the baseline could not be read or written.
    pub(crate) fn set_installed_memory(
        &self,
        host_id: &str,
        bytes: u64,
        modules: u32,
    ) -> Result<(), String> {
        let _changing = self
            .health
            .changing
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let held = self.health.baselines.get(host_id)?;
        if held.is_none() && bytes == 0 && modules == 0 {
            return Ok(());
        }
        let baseline = HostBaseline {
            installed_memory_bytes: bytes,
            memory_modules: modules,
            ..held.unwrap_or_default()
        };
        self.health.baselines.put(host_id, &baseline)
    }

    /// Rebaselines `host`: its baseline becomes its last report (the high-water marks are the last
    /// report's), confirmed, and each `capacity_short` assertion open is ended by a `deasserted`
    /// record about it (info, source `baseline`). Returns the event ids of the assertions it
    /// ended, oldest first.
    ///
    /// # Errors
    /// [`RebaselineError::NoBaseline`]: the coordinator holds no baseline of the host, or its last
    /// report is empty. [`RebaselineError::Store`]: the baseline could not be read or written, or
    /// the records could not be written.
    pub(crate) fn rebaseline_capacity(
        &self,
        host: &HostId,
    ) -> Result<Vec<String>, RebaselineError> {
        let _changing = self
            .health
            .changing
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let held = self
            .health
            .baselines
            .get(host.as_str())
            .map_err(RebaselineError::Store)?;
        let mut baseline = match held {
            Some(held) if held.last != Capacity::default() => held,
            _ => return Err(RebaselineError::NoBaseline),
        };
        let now = self.ops.unix_now();
        let opens = std::mem::take(&mut baseline.open);
        let ended: Vec<_> = opens
            .iter()
            .map(|open| ended_record(open, &baseline.boot_id, now))
            .collect();
        self.write_own_records(host, ended)
            .map_err(RebaselineError::Store)?;
        baseline.high = baseline.last.clone();
        baseline.confirmed = true;
        self.health
            .baselines
            .put(host.as_str(), &baseline)
            .map_err(RebaselineError::Store)?;
        Ok(opens.into_iter().map(|open| open.event_id).collect())
    }

    /// Judges the capacity and the boot of `health`, which `host` reported: the records it owes
    /// the host's log are written, and then the baseline is put when it changed.
    ///
    /// # Errors
    /// Why the baseline could not be read or written, or the records could not be written.
    pub(crate) fn judge_health(
        &self,
        host: &HostId,
        health: &agent::HostHealth,
    ) -> Result<(), String> {
        let _changing = self
            .health
            .changing
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let prev = self
            .health
            .baselines
            .get(host.as_str())?
            .unwrap_or_default();
        let capacity = health.baseline.as_ref();
        let input = Judged {
            boot_id: health.boot_id.clone(),
            boot_unix: health.boot_unix,
            clean_previous_shutdown: health.clean_previous_shutdown,
            capacity: capacity.map(Capacity::of),
            empty_slots: capacity
                .into_iter()
                .flat_map(|said| &said.memory_devices)
                .filter(|device| device.size_bytes == 0)
                .map(|device| device.locator.clone())
                .collect(),
            smbios_ok: health.sources.iter().any(|source| {
                source.source == SMBIOS && source.status == agent::SourceStatus::Ok as i32
            }),
            mac: self.is_mac(host),
            maintenance: self.in_maintenance_turn(host),
        };
        let (next, records) = judge::judge(&prev, &input, self.ops.unix_now());
        self.write_own_records(host, records)?;
        if next != prev {
            self.health.baselines.put(host.as_str(), &next)?;
        }
        Ok(())
    }

    /// Whether the last heartbeat of `host` named a Mac's platform.
    fn is_mac(&self, host: &HostId) -> bool {
        let fleet = self.fleet.lock().unwrap_or_else(PoisonError::into_inner);
        fleet
            .node(host)
            .is_some_and(|node| node.platform == Platform::DarwinArm64)
    }

    /// Whether `host` is in a turn of a maintenance run, started and not ended.
    fn in_maintenance_turn(&self, host: &HostId) -> bool {
        self.ops.read(|state| {
            state
                .maintenance_runs
                .iter()
                .flat_map(|run| &run.hosts)
                .any(|turn| turn.host_id == host.as_str() && turn.step.in_turn())
        })
    }
}

#[cfg(test)]
#[path = "baseline_tests.rs"]
mod tests;
