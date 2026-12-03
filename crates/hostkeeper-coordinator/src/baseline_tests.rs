//! The coordinator's side of the capacity baselines ([`crate::baseline`]): the installed memory an
//! inventory gives a host, the rebaseline an operator makes, and the judging of a heartbeat's
//! health (records written before the baseline is put, each failure of the store or the log, a Mac,
//! and a host in a turn of a maintenance run). The judge's own rules are in
//! `baseline_judge_tests.rs`. Each test's coordinator reads a clock the test sets.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_wire::{HostId, Platform};

use super::{
    BaselineStore, Capacity, Disk, HostBaseline, MemoryBaselines, Nic, Open, RebaselineError, Slot,
};
use crate::audit_file::UnixClock;
use crate::hardware_log::{HardwareLog, Query, Record};
use crate::log_records::digest_id;
use crate::maintenance_calls_tests::{host_at, run_of};
use crate::maintenance_runs::Step;
use crate::marks_support::who;
use crate::ops::{AuditEntry, Write};
use crate::service::Coordinator;
use crate::testutil::{Rig, ops_of};

/// The time the clock of a test starts at.
const NOW: u64 = 1_800_000_000;

/// The incident's `MemTotal` before and after the fault, KiB.
const BEFORE: u64 = 268_320_876;
const AFTER: u64 = 251_543_660;

/// The installed memory of the incident host: 16 modules of 16 GiB.
const INSTALLED: u64 = 256 << 30;

/// The host `name`.
fn host(name: &str) -> HostId {
    name.parse().expect("a host id")
}

/// A coordinator on a directory of its own whose Unix time is `clock`, and the rig that keeps its
/// directory.
fn coordinator(name: &str, clock: &Arc<AtomicU64>) -> (Rig, Coordinator) {
    let rig = Rig::new(name);
    let now = Arc::clone(clock);
    let unix: UnixClock = Arc::new(move || now.load(Ordering::SeqCst));
    let coordinator = Rig::start(&rig.dir, &rig.clock).with_ops(ops_of(&rig.dir).with_unix(unix));
    (rig, coordinator)
}

/// A clock that reads [`NOW`].
fn clock() -> Arc<AtomicU64> {
    Arc::new(AtomicU64::new(NOW))
}

/// A coordinator over the store `store` and the clock `clock`.
fn over(name: &str, clock: &Arc<AtomicU64>, store: Arc<dyn BaselineStore>) -> (Rig, Coordinator) {
    let (rig, coordinator) = coordinator(name, clock);
    (rig, coordinator.with_baselines(store))
}

/// A coordinator over a memory store it shares, on a clock it shares.
fn with_store(name: &str) -> (Rig, Coordinator, Arc<MemoryBaselines>, Arc<AtomicU64>) {
    let clock = clock();
    let store = Arc::new(MemoryBaselines::default());
    let (rig, coordinator) = over(name, &clock, store.clone());
    (rig, coordinator, store, clock)
}

/// A store that fails the reads or the writes it is told to, over a memory store.
#[derive(Default)]
struct Broken {
    held: MemoryBaselines,
    reads: bool,
    writes: bool,
}

impl BaselineStore for Broken {
    fn get(&self, host: &str) -> Result<Option<HostBaseline>, String> {
        if self.reads {
            return Err("the baselines cannot be read".to_owned());
        }
        self.held.get(host)
    }

    fn all(&self) -> Result<std::collections::BTreeMap<String, HostBaseline>, String> {
        self.held.all()
    }

    fn put(&self, host: &str, baseline: &HostBaseline) -> Result<(), String> {
        if self.writes {
            return Err("the baselines cannot be written".to_owned());
        }
        self.held.put(host, baseline)
    }
}

/// A hardware log that cannot be written.
struct Unwritable;

impl HardwareLog for Unwritable {
    fn write(&self, _: &[Record]) -> Result<(), String> {
        Err("the log cannot be written".to_owned())
    }

    fn page(&self, _: &Query) -> Result<Vec<Record>, String> {
        Ok(Vec::new())
    }
}

/// The capacity of a host of `mem_kib` of memory and 64 CPUs.
fn capacity(mem_kib: u64) -> Capacity {
    Capacity {
        mem_total_kib: mem_kib,
        cpus_present: 64,
        ..Capacity::default()
    }
}

/// A health of the boot `boot` whose daemon found a clean shutdown before it, reporting `mem_kib`.
fn health(boot: &str, mem_kib: u64) -> agent::HostHealth {
    agent::HostHealth {
        baseline: Some(agent::Baseline {
            mem_total_kib: mem_kib,
            cpus_present: 64,
            cpus_online: 64,
            ..agent::Baseline::default()
        }),
        boot_id: boot.to_owned(),
        boot_unix: NOW - 100,
        clean_previous_shutdown: true,
        ..agent::HostHealth::default()
    }
}

/// A baseline whose last report is the incident's, in the boot `b1`, with two assertions open.
fn two_open() -> HostBaseline {
    HostBaseline {
        high: capacity(BEFORE),
        last: capacity(AFTER),
        boot_id: "b1".to_owned(),
        boot_first_unix: NOW - 1_000,
        open: vec![
            Open {
                finding: "memory".to_owned(),
                component: "memory".to_owned(),
                event_id: "baseline:first".to_owned(),
            },
            Open {
                finding: "nvme1n1".to_owned(),
                component: "disk".to_owned(),
                event_id: "baseline:second".to_owned(),
            },
        ],
        ..HostBaseline::default()
    }
}

/// Proves: the installed memory of a host is set, read and cleared, and each keeps the rest of the
/// host's baseline; a host with no baseline holds none, is given one by a set, and is left with
/// none by a clear.
///
/// Catches: a set that drops the marks and open assertions a host holds, a clear that creates a
/// baseline, and a host with none read as an error.
#[test]
fn the_installed_memory_is_set_read_and_cleared_keeping_the_rest() {
    let (_rig, coordinator, store, _) = with_store("baseline-installed-memory");
    assert_eq!(coordinator.health.baselines.get("s1"), Ok(None));
    coordinator
        .set_installed_memory("s1", 0, 0)
        .expect("cleared");
    assert_eq!(store.all(), Ok(std::collections::BTreeMap::new()));

    coordinator
        .set_installed_memory("s1", INSTALLED, 16)
        .expect("set");
    assert_eq!(
        coordinator.health.baselines.get("s1"),
        Ok(Some(HostBaseline {
            installed_memory_bytes: INSTALLED,
            memory_modules: 16,
            ..HostBaseline::default()
        }))
    );

    store.put("s2", &two_open()).expect("put");
    coordinator
        .set_installed_memory("s2", INSTALLED, 16)
        .expect("set");
    let held = store.get("s2").expect("read").expect("held");
    assert_eq!(
        held,
        HostBaseline {
            installed_memory_bytes: INSTALLED,
            memory_modules: 16,
            ..two_open()
        }
    );
    coordinator
        .set_installed_memory("s2", 0, 0)
        .expect("cleared");
    assert_eq!(store.get("s2"), Ok(Some(two_open())));
}

/// Proves: a store that cannot be read fails the set of the installed memory with its reason, and
/// one that cannot be written fails the set with its reason.
///
/// Catches: a failed store answered as no installed memory, which a set would then write over the
/// baseline held.
#[test]
fn a_failing_store_fails_the_installed_memory_calls() {
    let clock = clock();
    let unreadable = Arc::new(Broken {
        reads: true,
        ..Broken::default()
    });
    let (_rig, coordinator) = over("baseline-installed-unreadable", &clock, unreadable);
    let why = "the baselines cannot be read".to_owned();
    assert_eq!(coordinator.health.baselines.get("s1"), Err(why.clone()));
    assert_eq!(
        coordinator.set_installed_memory("s1", INSTALLED, 16),
        Err(why)
    );

    let unwritable = Arc::new(Broken {
        writes: true,
        ..Broken::default()
    });
    let (_rig, coordinator) = over("baseline-installed-unwritable", &clock, unwritable);
    assert_eq!(
        coordinator.set_installed_memory("s1", INSTALLED, 16),
        Err("the baselines cannot be written".to_owned())
    );
}

/// Proves: a rebaseline of a host with no baseline, and of one whose last report is empty, is
/// refused with `NoBaseline` and changes nothing.
///
/// Catches: a rebaseline that confirms a host to nothing, which would then judge every report
/// against an empty baseline.
#[test]
fn a_rebaseline_with_no_report_to_baseline_to_is_refused() {
    let (_rig, coordinator, store, _) = with_store("baseline-rebaseline-none");
    assert_eq!(
        coordinator.rebaseline_capacity(&host("s1")),
        Err(RebaselineError::NoBaseline)
    );
    coordinator
        .set_installed_memory("s1", INSTALLED, 16)
        .expect("set");
    let before = store.get("s1");
    assert_eq!(
        coordinator.rebaseline_capacity(&host("s1")),
        Err(RebaselineError::NoBaseline)
    );
    assert_eq!(store.get("s1"), before);
}

/// Proves: a rebaseline makes the host's baseline its last report: the marks are the report's, the
/// host is confirmed, each open assertion is ended by one `deasserted` record about it (info,
/// source `baseline`, the coordinator's time), and the ids of the assertions ended come back oldest
/// first; the report that was short is then judged as healthy, and a second rebaseline ends
/// nothing and still succeeds.
///
/// Catches: a rebaseline that leaves the alert up, ends them out of order, or leaves the marks
/// high so that the host stays short.
#[test]
fn a_rebaseline_confirms_the_last_report_and_ends_the_open_assertions() {
    let (_rig, coordinator, store, _) = with_store("baseline-rebaseline");
    store.put("s1", &two_open()).expect("put");
    assert_eq!(
        coordinator.rebaseline_capacity(&host("s1")),
        Ok(vec![
            "baseline:first".to_owned(),
            "baseline:second".to_owned()
        ])
    );
    assert_eq!(
        store.get("s1"),
        Ok(Some(HostBaseline {
            confirmed: true,
            high: capacity(AFTER),
            open: Vec::new(),
            ..two_open()
        }))
    );
    let mut ended = coordinator.host_records(&host("s1")).expect("read");
    ended.sort_by(|a, b| a.about.cmp(&b.about));
    let expected = |about: &str, finding: &str, component: &str| Record {
        event_id: digest_id("baseline-end", &[about]),
        host_id: "s1".to_owned(),
        time_unix: NOW,
        observed_unix: NOW,
        boot_id: "b1".to_owned(),
        component: component.to_owned(),
        subject: finding.to_owned(),
        severity: "info".to_owned(),
        state: "deasserted".to_owned(),
        source: "baseline".to_owned(),
        code: "capacity_short".to_owned(),
        message: format!("Capacity restored: {finding}"),
        about: about.to_owned(),
        ..Record::default()
    };
    assert_eq!(
        ended,
        [
            expected("baseline:first", "memory", "memory"),
            expected("baseline:second", "nvme1n1", "disk"),
        ]
    );

    assert_eq!(coordinator.rebaseline_capacity(&host("s1")), Ok(Vec::new()));
    assert_eq!(
        coordinator.host_records(&host("s1")).expect("read").len(),
        2
    );
    coordinator
        .judge_health(&host("s1"), &health("b1", AFTER))
        .expect("judged");
    assert_eq!(
        coordinator.host_records(&host("s1")).expect("read").len(),
        2
    );
}

/// Proves: a rebaseline that cannot read the baseline, cannot write the records of the ends, or
/// cannot put the baseline, is refused with the reason as `Store`, and the one that cannot write
/// the records puts nothing.
///
/// Catches: a baseline confirmed whose assertions were never ended in the log, and a failed store
/// answered as having no baseline.
#[test]
fn a_rebaseline_that_cannot_read_or_write_is_refused_with_the_reason() {
    let clock = clock();
    let unreadable = Arc::new(Broken {
        reads: true,
        ..Broken::default()
    });
    let (_rig, coordinator) = over("baseline-rebaseline-unreadable", &clock, unreadable);
    assert_eq!(
        coordinator.rebaseline_capacity(&host("s1")),
        Err(RebaselineError::Store(
            "the baselines cannot be read".to_owned()
        ))
    );

    let unwritable = Arc::new(Broken {
        writes: true,
        ..Broken::default()
    });
    unwritable.held.put("s1", &two_open()).expect("held");
    let (_rig, coordinator) = over("baseline-rebaseline-unwritable", &clock, unwritable);
    assert_eq!(
        coordinator.rebaseline_capacity(&host("s1")),
        Err(RebaselineError::Store(
            "the baselines cannot be written".to_owned()
        ))
    );

    let store = Arc::new(MemoryBaselines::default());
    store.put("s1", &two_open()).expect("held");
    let (_rig, coordinator) = over("baseline-rebaseline-no-log", &clock, store.clone());
    let coordinator = coordinator.with_hardware_log(Arc::new(Unwritable));
    assert_eq!(
        coordinator.rebaseline_capacity(&host("s1")),
        Err(RebaselineError::Store(
            "the log cannot be written".to_owned()
        ))
    );
    assert_eq!(store.get("s1"), Ok(Some(two_open())));
}

/// Proves: the incident end to end through the coordinator: a host whose inventory names 256 GiB
/// in 16 modules reports 268320876 kB, then 251543660 kB in a new boot: the first report of the
/// new boot is not judged, the report two minutes after it is, one `capacity_short` record is
/// written to the host's log (stamped with the host and the coordinator's time) before the
/// baseline holds it open, and a later heartbeat of the same short boot writes nothing more.
///
/// Catches: records and baseline written in the wrong order, a record that is not in the log, and
/// the same shortage written at every heartbeat.
#[test]
fn a_short_boot_writes_one_record_and_then_holds_it_open() {
    let (_rig, coordinator, store, clock) = with_store("baseline-judge-incident");
    let host = host("s1");
    coordinator
        .set_installed_memory("s1", INSTALLED, 16)
        .expect("set");
    coordinator
        .judge_health(&host, &health("b1", BEFORE))
        .expect("judged");
    clock.store(NOW + 3_600, Ordering::SeqCst);
    coordinator
        .judge_health(&host, &health("b2", AFTER))
        .expect("judged");
    assert_eq!(coordinator.host_records(&host), Ok(Vec::new()));

    clock.store(NOW + 3_720, Ordering::SeqCst);
    coordinator
        .judge_health(&host, &health("b2", AFTER))
        .expect("judged");
    let written = coordinator.host_records(&host).expect("read");
    assert_eq!(written.len(), 1);
    let record = &written[0];
    assert_eq!(
        (
            record.host_id.as_str(),
            record.observed_unix,
            record.time_unix
        ),
        ("s1", NOW + 3_720, NOW + 3_720)
    );
    assert_eq!(
        (
            record.component.as_str(),
            record.state.as_str(),
            record.code.as_str()
        ),
        ("memory", "asserted", "capacity_short")
    );
    assert!(record.message.contains("16 GiB"), "{}", record.message);
    let held = store.get("s1").expect("read").expect("held");
    assert_eq!(held.open.len(), 1);
    assert_eq!(held.open[0].event_id, record.event_id);
    assert_eq!(held.high, capacity(BEFORE));

    clock.store(NOW + 3_750, Ordering::SeqCst);
    coordinator
        .judge_health(&host, &health("b2", AFTER))
        .expect("judged");
    assert_eq!(coordinator.host_records(&host).expect("read").len(), 1);
    assert_eq!(store.get("s1"), Ok(Some(held)));
}

/// Proves: a health with no capacity and no boot leaves the store untouched, and a health with a
/// boot only is kept as the host's boot.
///
/// Catches: a baseline written for every heartbeat, and one created with nothing in it.
#[test]
fn a_health_with_nothing_to_judge_puts_nothing() {
    let (_rig, coordinator, store, _) = with_store("baseline-judge-nothing");
    coordinator
        .judge_health(&host("s1"), &agent::HostHealth::default())
        .expect("judged");
    assert_eq!(store.all(), Ok(std::collections::BTreeMap::new()));
    let boot_only = agent::HostHealth {
        boot_id: "b1".to_owned(),
        ..agent::HostHealth::default()
    };
    coordinator
        .judge_health(&host("s1"), &boot_only)
        .expect("judged");
    let held = store.get("s1").expect("read").expect("held");
    assert_eq!((held.boot_id.as_str(), held.boot_first_unix), ("b1", NOW));
    assert_eq!(held.last, Capacity::default());
}

/// A heartbeat of the host `id` as a daemon of `platform` sends it, so that the coordinator knows
/// its platform.
fn heard(coordinator: &Coordinator, id: &str, platform: Platform) {
    let mut beat = crate::testutil::beat("1.0");
    beat.platform = platform;
    coordinator
        .heartbeat(who(id, "storage"), beat)
        .expect("answered");
}

/// The codes of the records of `id`'s log.
fn codes(coordinator: &Coordinator, id: &str) -> Vec<String> {
    coordinator
        .host_records(&host(id))
        .expect("read")
        .into_iter()
        .map(|record| record.code)
        .collect()
}

/// Proves: a boot after no clean shutdown is an `unexpected_reboot` record of a Linux host, none of
/// a Mac (whose daemon writes its own), and none of a host in a turn of a maintenance run that has
/// started, though one whose turn waits for its start is written.
///
/// Catches: a Mac's reboot written twice, a maintenance reboot raised, and a host that merely waits
/// for its turn excused.
#[test]
fn an_unclean_boot_is_written_for_a_linux_host_not_a_mac_or_a_turn() {
    let (_rig, coordinator, _, _) = with_store("baseline-judge-reboots");
    heard(&coordinator, "s1", Platform::LinuxX86_64);
    heard(&coordinator, "s2", Platform::DarwinArm64);
    heard(&coordinator, "s3", Platform::LinuxX86_64);
    heard(&coordinator, "s4", Platform::LinuxX86_64);
    coordinator
        .ops
        .change(
            Write::BeforeMemory,
            AuditEntry::new("test", "seed"),
            |state| {
                state.maintenance_runs.push(run_of(
                    "r1",
                    vec![
                        host_at("s3", "alpha", Step::Rebooting, 0, &[]),
                        host_at("s4", "alpha", Step::Waiting, 0, &[]),
                    ],
                ));
            },
        )
        .expect("seeded");
    for id in ["s1", "s2", "s3", "s4"] {
        let first = health("b1", AFTER);
        let second = agent::HostHealth {
            clean_previous_shutdown: false,
            ..health("b2", AFTER)
        };
        coordinator.judge_health(&host(id), &first).expect("judged");
        coordinator
            .judge_health(&host(id), &second)
            .expect("judged");
    }
    assert_eq!(codes(&coordinator, "s1"), ["unexpected_reboot"]);
    assert_eq!(codes(&coordinator, "s2"), Vec::<String>::new());
    assert_eq!(codes(&coordinator, "s3"), Vec::<String>::new());
    assert_eq!(codes(&coordinator, "s4"), ["unexpected_reboot"]);
}

/// A health of the boot `boot` whose memory devices are two modules of `sizes` GiB (0: a slot with
/// no module) and whose `smbios` source is `status`.
fn modules(boot: &str, sizes: [u64; 2], status: agent::SourceStatus) -> agent::HostHealth {
    let device = |locator: &str, gib: u64| agent::MemoryDevice {
        locator: locator.to_owned(),
        size_bytes: gib << 30,
    };
    let mut report = health(boot, 268_435_456);
    if let Some(capacity) = report.baseline.as_mut() {
        capacity.memory_devices = vec![device("DIMM D1", sizes[0]), device("DIMM D2", sizes[1])];
    }
    report.sources = vec![
        agent::SourceState {
            source: "sel".to_owned(),
            status: agent::SourceStatus::Ok.into(),
            reason: String::new(),
        },
        agent::SourceState {
            source: "smbios".to_owned(),
            status: status.into(),
            reason: String::new(),
        },
    ];
    report
}

/// Proves: the SMBIOS slots of a health reach the judge as they are: a module that reads 0 bytes is
/// an empty slot the record names `DIMM D2 empty`, only while the `smbios` source is read (a source
/// of another name that is read does not count, and an unreadable one is not judged), and a slot
/// that is listed with its module is no shortage.
///
/// Catches: an empty slot dropped before the judge, the SMBIOS trusted when it was unreadable, and
/// another source's state taken for it.
#[test]
fn the_smbios_of_a_health_names_an_empty_slot_only_while_it_was_read() {
    let ok = agent::SourceStatus::Ok;
    let (_rig, coordinator, store, clock) = with_store("baseline-judge-smbios");
    let host = host("s1");
    coordinator
        .set_installed_memory("s1", 32 << 30, 2)
        .expect("set");
    coordinator
        .judge_health(&host, &modules("b1", [16, 16], ok))
        .expect("judged");
    clock.store(NOW + 120, Ordering::SeqCst);
    coordinator
        .judge_health(&host, &modules("b1", [16, 16], ok))
        .expect("judged");
    assert_eq!(coordinator.host_records(&host), Ok(Vec::new()));
    let held = store.get("s1").expect("read").expect("held");
    assert_eq!(
        held.high.memory_devices,
        [
            Slot {
                locator: "DIMM D1".to_owned(),
                size_bytes: 16 << 30
            },
            Slot {
                locator: "DIMM D2".to_owned(),
                size_bytes: 16 << 30
            }
        ]
    );

    clock.store(NOW + 240, Ordering::SeqCst);
    coordinator
        .judge_health(
            &host,
            &modules("b1", [16, 16], agent::SourceStatus::Unreadable),
        )
        .expect("judged");
    coordinator
        .judge_health(
            &host,
            &modules("b1", [16, 0], agent::SourceStatus::Unreadable),
        )
        .expect("judged");
    assert_eq!(coordinator.host_records(&host), Ok(Vec::new()));

    coordinator
        .judge_health(&host, &modules("b1", [16, 0], ok))
        .expect("judged");
    let written = coordinator.host_records(&host).expect("read");
    assert_eq!(written.len(), 1);
    assert_eq!(written[0].subject, "DIMM D2");
    assert!(
        written[0].message.contains("DIMM D2 empty"),
        "{}",
        written[0].message
    );
}

/// Proves: a heartbeat's health whose baseline cannot be read, whose records cannot be written, or
/// whose baseline cannot be put, is not judged and says why: the read fails first, the records
/// before the baseline, and a baseline that could not be put is judged again by the next
/// heartbeat.
///
/// Catches: a failure swallowed, and a baseline put after records that were not written.
#[test]
fn a_health_that_cannot_be_judged_says_why() {
    let clock = clock();
    let unreadable = Arc::new(Broken {
        reads: true,
        ..Broken::default()
    });
    let (_rig, coordinator) = over("baseline-judge-unreadable", &clock, unreadable);
    assert_eq!(
        coordinator.judge_health(&host("s1"), &health("b1", AFTER)),
        Err("the baselines cannot be read".to_owned())
    );

    let unwritable = Arc::new(Broken {
        writes: true,
        ..Broken::default()
    });
    let (_rig, coordinator) = over("baseline-judge-unwritable", &clock, unwritable);
    assert_eq!(
        coordinator.judge_health(&host("s1"), &health("b1", AFTER)),
        Err("the baselines cannot be written".to_owned())
    );

    let store = Arc::new(MemoryBaselines::default());
    let (_rig, coordinator) = over("baseline-judge-no-log", &clock, store.clone());
    let coordinator = coordinator.with_hardware_log(Arc::new(Unwritable));
    coordinator
        .set_installed_memory("s1", INSTALLED, 16)
        .expect("set");
    coordinator
        .judge_health(&host("s1"), &health("b1", BEFORE))
        .expect("the first report writes no record");
    clock.store(NOW + 120, Ordering::SeqCst);
    let before = store.get("s1");
    assert_eq!(
        coordinator.judge_health(&host("s1"), &health("b1", AFTER)),
        Err("the log cannot be written".to_owned())
    );
    assert_eq!(store.get("s1"), before);
}

/// Proves: a daemon's baseline becomes a capacity of its populated memory slots (a slot with no
/// module is left out), its CPUs present (not those online), its disks with their serial digests,
/// and the interfaces that have a carrier (one with a speed of 0 is left out).
///
/// Catches: an empty slot or an interface with no carrier held as part of the capacity, which the
/// marks would then hold as lost when it was never there.
#[test]
fn a_capacity_holds_the_populated_slots_and_the_interfaces_with_a_carrier() {
    let said = agent::Baseline {
        mem_total_kib: 10,
        memory_devices: vec![
            agent::MemoryDevice {
                locator: "DIMM A1".to_owned(),
                size_bytes: 4 << 30,
            },
            agent::MemoryDevice {
                locator: "DIMM A2".to_owned(),
                size_bytes: 0,
            },
        ],
        cpus_present: 2,
        cpus_online: 1,
        smt: "off".to_owned(),
        disks: vec![agent::BaselineDisk {
            name: "nvme0n1".to_owned(),
            size_bytes: 100,
            serial_digest: 5,
        }],
        nics: vec![
            agent::BaselineNic {
                name: "eno1".to_owned(),
                speed_mbps: 1_000,
            },
            agent::BaselineNic {
                name: "eno2".to_owned(),
                speed_mbps: 0,
            },
        ],
    };
    assert_eq!(
        Capacity::of(&said),
        Capacity {
            mem_total_kib: 10,
            memory_devices: vec![Slot {
                locator: "DIMM A1".to_owned(),
                size_bytes: 4 << 30
            }],
            cpus_present: 2,
            disks: vec![Disk {
                name: "nvme0n1".to_owned(),
                size_bytes: 100,
                serial_digest: 5
            }],
            nics: vec![Nic {
                name: "eno1".to_owned(),
                speed_mbps: 1_000
            }],
        }
    );
}
