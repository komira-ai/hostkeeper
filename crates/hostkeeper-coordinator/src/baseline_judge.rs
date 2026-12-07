//! The judging of one report of a host's capacity and boot (`docs/design/host-health-alerts.md`,
//! sections 4.3 and 5.1): a pure function of the host's baseline as it was kept, the report, and
//! the time, that answers the baseline as it is to be kept and the records the report owes the
//! host's hardware event log. Nothing is read or written here; [`crate::baseline`] reads the
//! baseline, calls [`judge`], writes the records, and then puts the baseline.
//!
//! A report moves the baseline's high-water marks whenever it carries a capacity, and is judged
//! only when all of these hold: the host's baseline is judged (an operator confirmed it, or the
//! inventory gave the host's installed memory; otherwise the report is shown and not judged), the
//! host is in no maintenance turn, and the report is at least [`DEBOUNCE_SECS`] after the first
//! report of its boot (early-boot values settle). What a judged report is short of is a finding:
//! each finding with no open `capacity_short` assertion is asserted, and each open assertion
//! whose finding is no longer short is ended by a deassertion about it.
//!
//! A boot the host was not seen in before, whose predecessor did not end with a clean shutdown,
//! is an `unexpected_reboot` record of the boot (one per boot, since its id is of the boot): not
//! for a Mac, whose daemon writes its own, not for a host in a maintenance turn, and not for the
//! first boot the coordinator sees.

use hostkeeper_proto::health::{MAX_MESSAGE, MAX_RAW, MAX_SUBJECT};

use super::{Capacity, Disk, HostBaseline, Nic, Open, Slot};
use crate::hardware_log::Record;
use crate::log_records::{
    CODE_CAPACITY_SHORT, CODE_UNEXPECTED_REBOOT, SOURCE_BASELINE, SOURCE_SHUTDOWN, cut, digest_id,
};

/// How long after the first report of a boot a capacity is judged: two reports at least this far
/// apart.
pub(crate) const DEBOUNCE_SECS: u64 = 120;

/// A GiB in KiB.
const GIB_KIB: u64 = 1_048_576;

/// What one heartbeat's health says, as the judge reads it.
#[derive(Clone, Debug, Default)]
pub(crate) struct Judged {
    /// The boot the host is in; empty when it says none.
    pub(crate) boot_id: String,
    /// When that boot began by the host's clock; 0 when it says none.
    pub(crate) boot_unix: u64,
    /// Whether the host's daemon found its clean-shutdown marker of the boot before.
    pub(crate) clean_previous_shutdown: bool,
    /// The capacity it reported; none when the report carries none.
    pub(crate) capacity: Option<Capacity>,
    /// The locators of the memory slots the report lists with no module.
    pub(crate) empty_slots: Vec<String>,
    /// Whether the host's `smbios` source was read.
    pub(crate) smbios_ok: bool,
    /// Whether the host is a Mac.
    pub(crate) mac: bool,
    /// Whether the host is in a turn of a maintenance run.
    pub(crate) maintenance: bool,
}

/// One part of a host's capacity that is short.
struct Finding {
    /// The record's component.
    component: &'static str,
    /// The record's subject, and the finding's name while it is open.
    subject: String,
    message: String,
    raw: String,
}

/// A memory slot a report holds against the baseline.
struct Culprit {
    locator: String,
    /// How the slot is: `empty`, `missing` or `smaller`.
    state: &'static str,
    /// What the raw line says of it.
    raw: &'static str,
}

/// The baseline `prev` becomes with `input`, heard at `now_unix`, and the records it owes the
/// host's log, in the order to write them.
pub(crate) fn judge(
    prev: &HostBaseline,
    input: &Judged,
    now_unix: u64,
) -> (HostBaseline, Vec<Record>) {
    let mut next = prev.clone();
    let mut records = Vec::new();
    if !input.boot_id.is_empty() && input.boot_id != prev.boot_id {
        if !prev.boot_id.is_empty()
            && !input.clean_previous_shutdown
            && !input.mac
            && !input.maintenance
        {
            records.push(reboot_record(input, now_unix));
        }
        next.boot_id.clone_from(&input.boot_id);
        next.boot_first_unix = now_unix;
    }
    let Some(report) = &input.capacity else {
        return (next, records);
    };
    next.high = high_water(&prev.high, report);
    next.last = report.clone();
    let judged = next.confirmed || next.installed_memory_bytes > 0;
    let settled = now_unix >= next.boot_first_unix.saturating_add(DEBOUNCE_SECS);
    if !judged || !settled || input.maintenance {
        return (next, records);
    }
    let short = findings(&next, input, report);
    for open in std::mem::take(&mut next.open) {
        if short.iter().any(|found| found.subject == open.finding) {
            next.open.push(open);
        } else {
            records.push(ended_record(&open, &next.boot_id, now_unix));
        }
    }
    for found in &short {
        if next.open.iter().all(|open| open.finding != found.subject) {
            let record = asserted_record(found, &next.boot_id, now_unix);
            next.open.push(Open {
                finding: found.subject.clone(),
                component: found.component.to_owned(),
                event_id: record.event_id.clone(),
            });
            records.push(record);
        }
    }
    (next, records)
}

/// The `unexpected_reboot` record of the boot `input` names.
fn reboot_record(input: &Judged, now_unix: u64) -> Record {
    let boot: String = input.boot_id.chars().take(8).collect();
    Record {
        event_id: digest_id(SOURCE_SHUTDOWN, &[&input.boot_id]),
        time_unix: if input.boot_unix == 0 {
            now_unix
        } else {
            input.boot_unix
        },
        boot_id: input.boot_id.clone(),
        component: "host".to_owned(),
        subject: "host".to_owned(),
        severity: "warning".to_owned(),
        state: "event".to_owned(),
        source: SOURCE_SHUTDOWN.to_owned(),
        code: CODE_UNEXPECTED_REBOOT.to_owned(),
        message: cut(
            &format!("Rebooted with no clean shutdown (boot {boot})"),
            MAX_MESSAGE,
        ),
        ..Record::default()
    }
}

/// The `capacity_short` assertion of `found`, in the boot `boot_id`.
fn asserted_record(found: &Finding, boot_id: &str, now_unix: u64) -> Record {
    Record {
        event_id: digest_id(SOURCE_BASELINE, &[boot_id, &found.subject]),
        time_unix: now_unix,
        boot_id: boot_id.to_owned(),
        component: found.component.to_owned(),
        subject: cut(&found.subject, MAX_SUBJECT),
        severity: "warning".to_owned(),
        state: "asserted".to_owned(),
        source: SOURCE_BASELINE.to_owned(),
        code: CODE_CAPACITY_SHORT.to_owned(),
        message: cut(&found.message, MAX_MESSAGE),
        raw: cut(&found.raw, MAX_RAW),
        ..Record::default()
    }
}

/// The deassertion that ends the `capacity_short` assertion `open`, written in the boot `boot_id`.
pub(crate) fn ended_record(open: &Open, boot_id: &str, now_unix: u64) -> Record {
    Record {
        event_id: digest_id("baseline-end", &[&open.event_id]),
        time_unix: now_unix,
        boot_id: boot_id.to_owned(),
        component: open.component.clone(),
        subject: cut(&open.finding, MAX_SUBJECT),
        severity: "info".to_owned(),
        state: "deasserted".to_owned(),
        source: SOURCE_BASELINE.to_owned(),
        code: CODE_CAPACITY_SHORT.to_owned(),
        message: cut(&format!("Capacity restored: {}", open.finding), MAX_MESSAGE),
        about: open.event_id.clone(),
        ..Record::default()
    }
}

/// Everything `report` is short of against the baseline `base`, whose high-water marks already
/// hold the report.
fn findings(base: &HostBaseline, input: &Judged, report: &Capacity) -> Vec<Finding> {
    let mut found = Vec::new();
    found.extend(memory(base, input, report));
    found.extend(cpus(&base.high, report));
    found.extend(disks(&base.high, report));
    found.extend(nics(&base.high, report));
    found
}

/// The memory finding: `MemTotal` more than 1% or 1 GiB (the larger) under the high-water mark,
/// under 95% of the installed memory, or the populated SMBIOS slots that are not the inventory's
/// count of modules or do not sum to its installed memory. A `MemTotal` of 0 was not read and is
/// judged by neither of the first two.
fn memory(base: &HostBaseline, input: &Judged, report: &Capacity) -> Option<Finding> {
    let high = base.high.mem_total_kib;
    let mem = report.mem_total_kib;
    let installed = base.installed_memory_bytes;
    let fell = mem > 0 && mem < high.saturating_sub((high / 100).max(GIB_KIB));
    let under =
        mem > 0 && installed > 0 && u128::from(mem) * 1024 < u128::from(installed) * 95 / 100;
    let populated: Vec<&Slot> = report
        .memory_devices
        .iter()
        .filter(|slot| slot.size_bytes > 0)
        .collect();
    let sum = populated
        .iter()
        .fold(0_u64, |sum, slot| sum.saturating_add(slot.size_bytes));
    let unlike = input.smbios_ok
        && !populated.is_empty()
        && installed > 0
        && (u32::try_from(populated.len()).ok() != Some(base.memory_modules) || sum != installed);
    if !fell && !under && !unlike {
        return None;
    }
    let listed = input.smbios_ok && (!populated.is_empty() || !input.empty_slots.is_empty());
    let slot_at = if listed {
        culprit(&base.high.memory_devices, report, &input.empty_slots)
    } else {
        None
    };
    let was = if high > mem { high } else { installed / 1024 };
    let short = was.saturating_sub(mem);
    let head = if short > 0 {
        format!("Memory {} GiB short", gib(short))
    } else {
        "Memory short".to_owned()
    };
    let before = if high > mem {
        format!(", was {high} kB")
    } else {
        String::new()
    };
    let slot = slot_at
        .as_ref()
        .map_or(String::new(), |c| format!("; {} {}", c.locator, c.state));
    let inventory = match (installed, base.memory_modules) {
        (0, _) => String::new(),
        (bytes, 0) => format!(" (inventory: {} GiB)", gib(bytes / 1024)),
        (bytes, modules) => format!(
            " (inventory: {modules} x {} GiB)",
            gib(bytes / 1024 / u64::from(modules))
        ),
    };
    let tail = slot_at.as_ref().map_or(String::new(), |c| {
        format!(" | SMBIOS {}: {}", c.locator, c.raw)
    });
    Some(Finding {
        component: "memory",
        subject: slot_at
            .as_ref()
            .map_or_else(|| "memory".to_owned(), |c| c.locator.clone()),
        message: format!("{head}: MemTotal {mem} kB{before}{slot}{inventory}"),
        raw: format!("MemTotal: {mem} kB{tail}"),
    })
}

/// The first slot the high-water mark holds that the report lacks or holds smaller, else the first
/// slot the report lists with no module.
fn culprit(high: &[Slot], report: &Capacity, empty: &[String]) -> Option<Culprit> {
    let of = |slot: &Slot, state, raw| Culprit {
        locator: slot.locator.clone(),
        state,
        raw,
    };
    high.iter()
        .find_map(|slot| {
            match report
                .memory_devices
                .iter()
                .find(|now| now.locator == slot.locator)
            {
                None if empty.contains(&slot.locator) => Some(of(slot, "empty", "no module")),
                None => Some(of(slot, "missing", "no module")),
                Some(now) if now.size_bytes < slot.size_bytes => {
                    Some(of(slot, "smaller", "smaller module"))
                }
                Some(_) => None,
            }
        })
        .or_else(|| {
            empty.first().map(|locator| Culprit {
                locator: locator.clone(),
                state: "empty",
                raw: "no module",
            })
        })
}

/// `kib` KiB in GiB, to one decimal when it is not a whole number of them.
fn gib(kib: u64) -> String {
    let tenths = kib.saturating_mul(10) / GIB_KIB;
    if tenths.is_multiple_of(10) {
        format!("{}", tenths / 10)
    } else {
        format!("{}.{}", tenths / 10, tenths % 10)
    }
}

/// The CPUs finding: fewer present than the high-water mark.
fn cpus(high: &Capacity, report: &Capacity) -> Option<Finding> {
    (report.cpus_present < high.cpus_present).then(|| Finding {
        component: "cpu",
        subject: "CPUs".to_owned(),
        message: format!(
            "CPUs: {} present, was {}",
            report.cpus_present, high.cpus_present
        ),
        raw: format!(
            "cpus_present {}, high {}",
            report.cpus_present, high.cpus_present
        ),
    })
}

/// Whether the disk `was` of the baseline is the disk `now` of a report: by the digest of their
/// serial when the baseline's disk has one, else by name.
fn same_disk(was: &Disk, now: &Disk) -> bool {
    if was.serial_digest == 0 {
        was.name == now.name
    } else {
        was.serial_digest == now.serial_digest
    }
}

/// The disk findings: a disk of the high-water mark that the report lacks or holds smaller.
fn disks(high: &Capacity, report: &Capacity) -> Vec<Finding> {
    high.disks
        .iter()
        .filter_map(|was| {
            let message = match report.disks.iter().find(|now| same_disk(was, now)) {
                None => format!("Disk {} missing, was {} bytes", was.name, was.size_bytes),
                Some(now) if now.size_bytes < was.size_bytes => format!(
                    "Disk {} smaller: {} bytes, was {} bytes",
                    was.name, now.size_bytes, was.size_bytes
                ),
                Some(_) => return None,
            };
            Some(Finding {
                component: "disk",
                subject: was.name.clone(),
                raw: message.clone(),
                message,
            })
        })
        .collect()
}

/// The NIC findings: an interface of the high-water mark (it had a carrier) that the report lacks
/// or holds with no carrier.
fn nics(high: &Capacity, report: &Capacity) -> Vec<Finding> {
    high.nics
        .iter()
        .filter(|was| {
            report
                .nics
                .iter()
                .find(|now| now.name == was.name)
                .is_none_or(|now| now.speed_mbps == 0)
        })
        .map(|was| Finding {
            component: "pcie",
            subject: was.name.clone(),
            message: format!(
                "NIC {} lost its link, was {} Mb/s",
                was.name, was.speed_mbps
            ),
            raw: format!("nic {}: no carrier, was {} Mb/s", was.name, was.speed_mbps),
        })
        .collect()
}

/// The high-water marks `high` holds with `report`'s: the most memory and CPUs, each memory slot
/// at its largest, each disk at its largest (by the digest of its serial, else its name), each
/// interface with a carrier at its fastest.
fn high_water(high: &Capacity, report: &Capacity) -> Capacity {
    let mut next = high.clone();
    next.mem_total_kib = high.mem_total_kib.max(report.mem_total_kib);
    next.cpus_present = high.cpus_present.max(report.cpus_present);
    for slot in report.memory_devices.iter().filter(|s| s.size_bytes > 0) {
        match next
            .memory_devices
            .iter_mut()
            .find(|held| held.locator == slot.locator)
        {
            Some(held) => held.size_bytes = held.size_bytes.max(slot.size_bytes),
            None => next.memory_devices.push(slot.clone()),
        }
    }
    for disk in &report.disks {
        match next.disks.iter_mut().find(|held| same_disk(held, disk)) {
            Some(held) => held.size_bytes = held.size_bytes.max(disk.size_bytes),
            None => next.disks.push(disk.clone()),
        }
    }
    for nic in report.nics.iter().filter(|n| n.speed_mbps > 0) {
        match next.nics.iter_mut().find(|held| held.name == nic.name) {
            Some(held) => held.speed_mbps = held.speed_mbps.max(nic.speed_mbps),
            None => next.nics.push(Nic {
                name: nic.name.clone(),
                speed_mbps: nic.speed_mbps,
            }),
        }
    }
    next
}

#[cfg(test)]
#[path = "baseline_judge_tests.rs"]
mod tests;
