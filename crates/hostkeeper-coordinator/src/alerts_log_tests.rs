//! The alerts derived from a host's hardware event log and last health: `hardware_fault`,
//! `capacity_regressed`, `storage_failing`, `unexpected_reboot` and `bmc_missing`, each from the
//! records that raise it, with the finding that tells two faults apart, the records that end it,
//! the severity it carries and the acknowledgement of an operator. Pure: the records and the
//! time are given.

use std::cmp::Reverse;
use std::time::Duration;

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_wire::HostId;

use super::{FAULT_WINDOW_SECS, HealthFacts, REBOOT_WINDOW_SECS, severity_token};
use crate::alerts::{Alert, At, EnrollmentFacts, Kind, Said, Subject, Thresholds, derive};
use crate::fleet::{Fleet, QUIET_START};
use crate::hardware_log::Record;
use crate::maintenance_calls_tests::{host_at, run_of};
use crate::maintenance_runs::{Kind as RunKind, Step};
use crate::ops::OpsState;
use crate::testutil::{kbf_services, secs};

/// The unix time of the observations of these tests.
const UNIX: u64 = 1_800_000_000;

/// The host `name`.
fn host(name: &str) -> HostId {
    name.parse().expect("a host id")
}

/// An `event` record of `d1`'s log with `id`, of memory at warning, from the source `sel`, `time`
/// unix seconds, whose code is `code` and subject `subject`.
fn event(id: &str, code: &str, subject: &str, time: u64) -> Record {
    Record {
        host_id: "d1".to_owned(),
        event_id: id.to_owned(),
        time_unix: time,
        observed_unix: time,
        boot_id: "b1".to_owned(),
        component: "memory".to_owned(),
        subject: subject.to_owned(),
        severity: "warning".to_owned(),
        state: "event".to_owned(),
        source: "sel".to_owned(),
        code: code.to_owned(),
        message: format!("{code} on {subject} ({id})"),
        ..Record::default()
    }
}

/// The record of `d1`'s log that is `record` with the state `state`.
fn stated(record: Record, state: &str) -> Record {
    Record {
        state: state.to_owned(),
        ..record
    }
}

/// The record of `d1`'s log that ends the assertion `about`: a `deasserted` record at info.
fn deasserted(id: &str, about: &str, time: u64) -> Record {
    Record {
        severity: "info".to_owned(),
        about: about.to_owned(),
        ..stated(
            event(id, "memory_uncorrectable", "DIMM D1", time),
            "deasserted",
        )
    }
}

/// An operator's acknowledgement of `about`, in the words `Alerts.Acknowledge` writes them: `raw`
/// is its line.
fn note(id: &str, about: &str, raw: &str) -> Record {
    Record {
        about: about.to_owned(),
        raw: raw.to_owned(),
        source: "operator".to_owned(),
        code: "note".to_owned(),
        component: "memory".to_owned(),
        severity: "info".to_owned(),
        by: "operator".to_owned(),
        message: "looked at it".to_owned(),
        ..event(id, "note", "", UNIX - 10)
    }
}

/// The facts of a coordinator that has heard `d1`, whose log holds `records` and whose last
/// health is `health`: the log newest first, as the log lists it.
fn facts(mut records: Vec<Record>, health: Option<agent::HostHealth>) -> EnrollmentFacts {
    records.sort_by_key(|record| Reverse(record.place()));
    EnrollmentFacts {
        health: HealthFacts {
            records: [(host("d1"), records)].into(),
            last: health
                .map(|health| (host("d1"), health))
                .into_iter()
                .collect(),
            read: true,
            ..HealthFacts::default()
        },
        ..EnrollmentFacts::default()
    }
}

/// The health of `d1` in the boot `boot`.
fn health_in(boot: &str) -> agent::HostHealth {
    agent::HostHealth {
        boot_id: boot.to_owned(),
        ..agent::HostHealth::default()
    }
}

/// The alerts of host health at [`UNIX`] over `ops` and `enrollment`, of a fleet that has heard
/// nobody.
fn derived_over(ops: &OpsState, enrollment: &EnrollmentFacts) -> Vec<Alert> {
    derive(
        &Fleet::new(Duration::ZERO, QUIET_START),
        ops,
        &kbf_services(),
        enrollment,
        At {
            now: secs(1_000),
            unix: UNIX,
        },
        &Thresholds::default(),
    )
}

/// The alerts of the log `records` of `d1` at [`UNIX`].
fn derived(records: Vec<Record>) -> Vec<Alert> {
    derived_over(&OpsState::default(), &facts(records, None))
}

/// The subject of an alert of `kind` about `d1` with `finding`.
fn subject(kind: Kind, finding: &str) -> Subject {
    Subject {
        host: "d1".to_owned(),
        finding: finding.to_owned(),
        ..Subject::of(kind)
    }
}

/// The kinds and findings of `alerts`.
fn findings(alerts: &[Alert]) -> Vec<(Kind, String)> {
    alerts
        .iter()
        .map(|alert| (alert.subject.kind, alert.subject.finding.clone()))
        .collect()
}

/// Proves: a critical memory record of the last 7 days is one `hardware_fault` of its host whose
/// finding is the record's code and subject, whose message is the host and the record's message,
/// whose severity is the record's, whose events are the record's id and whose component is the
/// record's; nothing is acknowledged.
///
/// Catches: a fault read as the kind's severity, an alert that does not name its records, and one
/// that is not about its host.
#[test]
fn a_critical_memory_record_is_a_hardware_fault_with_its_own_severity_and_records() {
    let record = Record {
        severity: "critical".to_owned(),
        message: "Uncorrectable ECC error on DIMM D1".to_owned(),
        ..event("sel:1", "memory_uncorrectable", "DIMM D1", UNIX - 100)
    };
    assert_eq!(
        derived(vec![record]),
        vec![Alert {
            subject: subject(Kind::HardwareFault, "memory_uncorrectable/DIMM D1"),
            message: "d1: Uncorrectable ECC error on DIMM D1".to_owned(),
            said: Said {
                severity: Some(proto::AlertSeverity::Critical),
                events: vec!["sel:1".to_owned()],
                component: "memory".to_owned(),
                ..Said::default()
            },
        }]
    );
}

/// Proves: every component of the hardware list (`memory`, `cpu`, `pcie`, `thermal`, `power`,
/// `board`) at warning or critical is a `hardware_fault`, and a record at info, of the component
/// `host`, or from one of the coordinator's own sources (`coordinator`, `baseline`, `operator`,
/// `shutdown`) is none; a record whose state is neither `event` nor `asserted` is none.
///
/// Catches: a component missing from the list, the coordinator's own records (an alert's raising
/// is a record of the host's log) raising an alert of their own, and a record at info raising one.
#[test]
fn the_hardware_components_raise_a_fault_and_the_coordinators_own_records_do_not() {
    let components = ["memory", "cpu", "pcie", "thermal", "power", "board"];
    let records: Vec<Record> = components
        .iter()
        .map(|component| Record {
            component: (*component).to_owned(),
            ..event(&format!("sel:{component}"), "fault", component, UNIX - 5)
        })
        .collect();
    assert_eq!(
        findings(&derived(records)),
        ["board", "cpu", "memory", "pcie", "power", "thermal"]
            .map(|subject| (Kind::HardwareFault, format!("fault/{subject}")))
    );
    let mut none = vec![
        Record {
            severity: "info".to_owned(),
            ..event("sel:info", "fault", "info", UNIX - 5)
        },
        Record {
            component: "host".to_owned(),
            ..event("sel:host", "fault", "host", UNIX - 5)
        },
        stated(
            event("sel:state", "fault", "state", UNIX - 5),
            "unspecified",
        ),
    ];
    for source in ["coordinator", "baseline", "operator", "shutdown"] {
        none.push(Record {
            source: source.to_owned(),
            ..event(&format!("own:{source}"), "fault", source, UNIX - 5)
        });
    }
    assert_eq!(derived(none), Vec::new());
}

/// Proves: many records of one finding are one alert: its events are all their ids, oldest first,
/// its message is the newest record's, its severity is the worst of them (critical though the
/// newest is a warning), and a second finding on the same host (another DIMM) is a second alert.
///
/// Catches: a hundredth record of one fault raising a hundredth alert, an alert anchored at the
/// newest record (an acknowledgement would be lost with every new record), and two DIMMs merged.
#[test]
fn many_records_of_one_finding_are_one_alert_and_two_findings_are_two() {
    let critical = Record {
        severity: "critical".to_owned(),
        ..event("sel:2", "memory_uncorrectable", "DIMM D1", UNIX - 200)
    };
    let alerts = derived(vec![
        event("sel:3", "memory_uncorrectable", "DIMM D1", UNIX - 100),
        critical,
        event("sel:1", "memory_uncorrectable", "DIMM D1", UNIX - 300),
        event("sel:4", "memory_uncorrectable", "DIMM D2", UNIX - 50),
    ]);
    let [first, second] = alerts.as_slice() else {
        panic!("two alerts: {alerts:?}");
    };
    assert_eq!(first.subject.finding, "memory_uncorrectable/DIMM D1");
    assert_eq!(first.said.events, ["sel:1", "sel:2", "sel:3"]);
    assert_eq!(first.message, "d1: memory_uncorrectable on DIMM D1 (sel:3)");
    assert_eq!(first.said.severity, Some(proto::AlertSeverity::Critical));
    assert_eq!(second.subject.finding, "memory_uncorrectable/DIMM D2");
    assert_eq!(second.said.events, ["sel:4"]);
    assert_eq!(second.said.severity, Some(proto::AlertSeverity::Warning));
}

/// Proves: an event record stands for 7 days and no longer (a record exactly 7 days old stands, one
/// a second older does not); an asserted record stands however old until a `deasserted` record is
/// about it, and a `deasserted` record about another record ends nothing.
///
/// Catches: a window off by a second or a day, a condition that ends by its age, and an
/// assertion that never ends.
#[test]
fn a_fault_ends_when_it_is_out_of_its_window_or_deasserted() {
    let edge = UNIX - FAULT_WINDOW_SECS;
    assert_eq!(
        findings(&derived(vec![event("sel:1", "ecc", "DIMM D1", edge)])),
        [(Kind::HardwareFault, "ecc/DIMM D1".to_owned())]
    );
    assert_eq!(
        derived(vec![event("sel:1", "ecc", "DIMM D1", edge - 1)]),
        Vec::new()
    );
    let open = stated(
        event("sel:2", "ecc", "DIMM D2", UNIX - 90 * 86_400),
        "asserted",
    );
    assert_eq!(
        findings(&derived(vec![open.clone()])),
        [(Kind::HardwareFault, "ecc/DIMM D2".to_owned())]
    );
    assert_eq!(
        findings(&derived(vec![
            open.clone(),
            deasserted("sel:3", "sel:other", UNIX - 10)
        ])),
        [(Kind::HardwareFault, "ecc/DIMM D2".to_owned())]
    );
    assert_eq!(
        derived(vec![open, deasserted("sel:3", "sel:2", UNIX - 10)]),
        Vec::new()
    );
}

/// Proves: a `disk` record at warning or above, whatever its code, is a `storage_failing` with the
/// record's severity, one for each code and subject, and no `hardware_fault`; the coordinator's own
/// sources raise none (a capacity found short in a disk is `capacity_regressed`'s).
///
/// Catches: a disk fault that is no alert, one counted as a hardware fault as well, and the
/// raising of a `storage_failing` alert (a record of the coordinator, component `disk`) keeping
/// its own alert standing.
#[test]
fn a_disk_record_of_any_code_is_a_storage_failing_alert() {
    let disk = |id: &str, code: &str, severity: &str| Record {
        component: "disk".to_owned(),
        severity: severity.to_owned(),
        ..event(id, code, "nvme0n1", UNIX - 60)
    };
    let alerts = derived(vec![
        disk("smart:1", "disk_failing", "critical"),
        disk("smart:2", "io_error", "warning"),
        Record {
            source: "baseline".to_owned(),
            ..stated(disk("base:1", "capacity_short", "warning"), "asserted")
        },
        Record {
            source: "coordinator".to_owned(),
            ..stated(disk("coord:1", "alert_raised", "warning"), "asserted")
        },
    ]);
    assert_eq!(
        findings(&alerts),
        [
            (Kind::CapacityRegressed, "capacity_short/nvme0n1".to_owned()),
            (Kind::StorageFailing, "disk_failing/nvme0n1".to_owned()),
            (Kind::StorageFailing, "io_error/nvme0n1".to_owned()),
        ]
    );
    let storage: Vec<&Alert> = alerts
        .iter()
        .filter(|alert| alert.subject.kind == Kind::StorageFailing)
        .collect();
    assert_eq!(
        storage
            .iter()
            .map(|alert| alert.said.severity)
            .collect::<Vec<_>>(),
        [
            Some(proto::AlertSeverity::Critical),
            Some(proto::AlertSeverity::Warning)
        ]
    );
    assert_eq!(storage[0].said.component, "disk");
}

/// A filesystem of `mount` of 100 bytes with `available` of them available.
fn filesystem(mount: &str, available: u64) -> agent::FilesystemUse {
    agent::FilesystemUse {
        mount: mount.to_owned(),
        size_bytes: 100,
        available_bytes: available,
    }
}

/// Proves: a filesystem the host's last health reports 90% used is a warning `storage_failing`
/// and one 97% used a critical one, each with the finding `filesystem_full/<mount>`, no events,
/// the component `disk` and the message of the filesystem's own words; one under 90% is none, and a
/// health that lists no filesystem raises none.
///
/// Catches: a full disk that is no alert, one shown at the wrong severity, a filesystem alert that
/// names a record that does not exist, and a heartbeat without filesystems read as full ones.
#[test]
fn a_nearly_full_filesystem_is_a_storage_failing_alert_with_no_record() {
    let health = agent::HostHealth {
        filesystems: vec![
            filesystem("/", 10),
            filesystem("/var", 3),
            filesystem("/data", 11),
        ],
        ..health_in("b1")
    };
    let alerts = derived_over(&OpsState::default(), &facts(Vec::new(), Some(health)));
    assert_eq!(
        alerts,
        vec![
            Alert {
                subject: subject(Kind::StorageFailing, "filesystem_full//"),
                message: "d1: filesystem / is 90% full: 10 of 100 bytes available".to_owned(),
                said: Said {
                    severity: Some(proto::AlertSeverity::Warning),
                    component: "disk".to_owned(),
                    ..Said::default()
                },
            },
            Alert {
                subject: subject(Kind::StorageFailing, "filesystem_full//var"),
                message: "d1: filesystem /var is 97% full: 3 of 100 bytes available".to_owned(),
                said: Said {
                    severity: Some(proto::AlertSeverity::Critical),
                    component: "disk".to_owned(),
                    ..Said::default()
                },
            },
        ]
    );
    let silent = derived_over(
        &OpsState::default(),
        &facts(Vec::new(), Some(health_in("b1"))),
    );
    assert_eq!(silent, Vec::new());
}

/// Proves: a `capacity_short` record of the baseline that is asserted and not deasserted is one
/// `capacity_regressed` per subject at the kind's own severity (a warning, no severity of its
/// own), anchored at its record; once a `deasserted` record is about it, or when the record is
/// from another source, it is none.
///
/// Catches: a short capacity that raises nothing, one that stays after the baseline ended it, and
/// a daemon's record named `capacity_short` raising the baseline's alert.
#[test]
fn a_short_capacity_is_capacity_regressed_until_the_baseline_deasserts_it() {
    let short = Record {
        component: "memory".to_owned(),
        source: "baseline".to_owned(),
        message: "Memory 16 GiB short".to_owned(),
        ..stated(
            event("baseline:1", "capacity_short", "memory", UNIX - 30 * 86_400),
            "asserted",
        )
    };
    assert_eq!(
        derived(vec![short.clone()]),
        vec![Alert {
            subject: subject(Kind::CapacityRegressed, "capacity_short/memory"),
            message: "d1: Memory 16 GiB short".to_owned(),
            said: Said {
                events: vec!["baseline:1".to_owned()],
                component: "memory".to_owned(),
                ..Said::default()
            },
        }]
    );
    assert_eq!(
        derived(vec![short, deasserted("baseline:2", "baseline:1", UNIX)]),
        Vec::new()
    );
    let from_a_daemon = Record {
        source: "sel".to_owned(),
        component: "host".to_owned(),
        ..stated(event("sel:1", "capacity_short", "memory", UNIX), "asserted")
    };
    assert_eq!(derived(vec![from_a_daemon]), Vec::new());
}

/// Proves: an `unexpected_reboot` record of the last 24 hours (a record exactly 24 hours old
/// counts) is one `unexpected_reboot` alert for each boot, with the boot in its finding, at warning,
/// anchored at its record, of the component `host`; a record without a boot is told by its id; an
/// older record is none.
///
/// Catches: a window off by a second, two reboots merged into one alert, and a reboot that raises
/// for ever.
#[test]
fn an_unexpected_reboot_is_one_alert_for_each_boot_for_a_day() {
    let reboot = |id: &str, boot: &str, time: u64| Record {
        component: "host".to_owned(),
        source: "shutdown".to_owned(),
        boot_id: boot.to_owned(),
        message: "Rebooted with no clean shutdown".to_owned(),
        ..event(id, "unexpected_reboot", "host", time)
    };
    let alerts = derived(vec![
        reboot("shutdown:old", "b0", UNIX - REBOOT_WINDOW_SECS - 1),
        reboot("shutdown:b1", "b1", UNIX - REBOOT_WINDOW_SECS),
        reboot("shutdown:b2", "b2", UNIX - 3_600),
        reboot("shutdown:b2-again", "b2", UNIX - 3_000),
        reboot("shutdown:nobody", "", UNIX - 60),
    ]);
    assert_eq!(
        findings(&alerts),
        [
            (Kind::UnexpectedReboot, "unexpected_reboot/b1".to_owned()),
            (Kind::UnexpectedReboot, "unexpected_reboot/b2".to_owned()),
            (
                Kind::UnexpectedReboot,
                "unexpected_reboot/shutdown:nobody".to_owned()
            ),
        ]
    );
    let b2 = &alerts[1];
    assert_eq!(b2.said.events, ["shutdown:b2", "shutdown:b2-again"]);
    assert_eq!(b2.said.severity, None);
    assert_eq!(b2.said.component, "host");
    assert_eq!(b2.message, "d1: Rebooted with no clean shutdown");
}

/// Proves: a host in its turn of a maintenance run (a step that has started and not ended, the
/// rebooting one included) raises no `unexpected_reboot`; a host whose turn is done, or waits, or
/// whose turn is another host's, does.
///
/// Catches: a planned reboot raised as a crash, and a turn that silences a host for ever.
#[test]
fn a_host_in_its_maintenance_turn_raises_no_unexpected_reboot() {
    let reboot = Record {
        component: "host".to_owned(),
        source: "shutdown".to_owned(),
        ..event("shutdown:b1", "unexpected_reboot", "host", UNIX - 60)
    };
    let enrollment = facts(vec![reboot], None);
    let turns = |id: &str, step: Step| {
        let mut ops = OpsState::default();
        ops.maintenance_runs = vec![run_of(
            "run-1",
            vec![host_at(id, "web", step, UNIX, &[RunKind::Linux])],
        )];
        ops
    };
    let kinds = |ops: &OpsState| findings(&derived_over(ops, &enrollment));
    let raised = [(Kind::UnexpectedReboot, "unexpected_reboot/b1".to_owned())];
    assert_eq!(kinds(&turns("d1", Step::Rebooting)), Vec::new());
    assert_eq!(kinds(&turns("d1", Step::Checking)), Vec::new());
    assert_eq!(kinds(&turns("d1", Step::Done)), raised);
    assert_eq!(kinds(&turns("d1", Step::Waiting)), raised);
    assert_eq!(kinds(&turns("d2", Step::Rebooting)), raised);
    assert_eq!(kinds(&OpsState::default()), raised);
}

/// Proves: a `bmc_missing` record asserted and not deasserted is one `bmc_missing` alert at the
/// kind's severity, whatever its component and severity; a `deasserted` record about it ends it.
///
/// Catches: a missing BMC that raises nothing, and one that stays after the daemon said a BMC
/// answers again.
#[test]
fn a_missing_bmc_is_an_alert_until_it_is_deasserted() {
    let missing = Record {
        component: "host".to_owned(),
        severity: "info".to_owned(),
        ..stated(
            event("bmc_missing@1790000000", "bmc_missing", "BMC", UNIX - 99),
            "asserted",
        )
    };
    let alerts = derived(vec![missing.clone()]);
    assert_eq!(
        findings(&alerts),
        [(Kind::BmcMissing, "bmc_missing/BMC".to_owned())]
    );
    assert_eq!(alerts[0].said.events, ["bmc_missing@1790000000"]);
    assert_eq!(alerts[0].said.severity, None);
    let ended = deasserted("bmc_missing@1790000000:end", "bmc_missing@1790000000", UNIX);
    assert_eq!(derived(vec![missing, ended]), Vec::new());
}

/// Whether the alert of the fault `sel:1`, at `severity`, is acknowledged by an operator's note
/// about `about` whose line is `raw`, the host being in the boot `boot` (`None`: it sent no
/// health); `None` when there is no alert.
fn acknowledged_by(severity: &str, raw: &str, about: &str, boot: Option<&str>) -> Option<bool> {
    let fault = Record {
        severity: severity.to_owned(),
        ..event("sel:1", "memory_uncorrectable", "DIMM D1", UNIX - 100)
    };
    let enrollment = facts(vec![fault, note("note:1", about, raw)], boot.map(health_in));
    derived_over(&OpsState::default(), &enrollment)
        .first()
        .map(|alert| alert.said.acknowledged)
}

/// Proves: an operator's note about the alert's first record that says its kind, its finding, a
/// severity at least the alert's and the boot the host is in acknowledges it; with no note, or
/// a note of another boot, a lower severity, another finding, another kind, another record, a
/// note that is not an acknowledgement or a line that does not parse, it is not; a note that names
/// no boot (`-`) holds for any, and so does a host that sent no health, and a note of a higher
/// severity holds for a lower one.
///
/// Catches: an acknowledgement that outlives a new boot or a worse severity, and one that silences
/// another fault of the host.
#[test]
fn an_alert_is_acknowledged_by_a_note_of_its_boot_finding_and_severity() {
    let finding = "memory_uncorrectable/DIMM D1";
    let ack = |kind: &str, severity: &str, boot: &str, finding: &str| {
        format!("acknowledge {kind} {severity} {boot} {finding}")
    };
    let same = ack("hardware_fault", "critical", "b1", finding);
    assert_eq!(
        acknowledged_by("critical", &same, "sel:1", Some("b1")),
        Some(true)
    );
    assert_eq!(
        acknowledged_by("critical", &same, "sel:1", Some("b2")),
        Some(false)
    );
    assert_eq!(
        acknowledged_by("critical", &same, "sel:1", None),
        Some(true)
    );
    let any_boot = ack("hardware_fault", "critical", "-", finding);
    assert_eq!(
        acknowledged_by("critical", &any_boot, "sel:1", Some("b2")),
        Some(true)
    );
    let warned = ack("hardware_fault", "warning", "b1", finding);
    assert_eq!(
        acknowledged_by("critical", &warned, "sel:1", Some("b1")),
        Some(false)
    );
    assert_eq!(
        acknowledged_by("warning", &warned, "sel:1", Some("b1")),
        Some(true)
    );
    assert_eq!(
        acknowledged_by("warning", &same, "sel:1", Some("b1")),
        Some(true)
    );
    let loud = ack("hardware_fault", "loud", "b1", finding);
    assert_eq!(
        acknowledged_by("warning", &loud, "sel:1", Some("b1")),
        Some(false)
    );
    let other = ack(
        "hardware_fault",
        "critical",
        "b1",
        "memory_uncorrectable/DIMM D2",
    );
    assert_eq!(
        acknowledged_by("critical", &other, "sel:1", Some("b1")),
        Some(false)
    );
    let kind = ack("storage_failing", "critical", "b1", finding);
    assert_eq!(
        acknowledged_by("critical", &kind, "sel:1", Some("b1")),
        Some(false)
    );
    assert_eq!(
        acknowledged_by("critical", &same, "sel:9", Some("b1")),
        Some(false)
    );
    assert_eq!(
        acknowledged_by("critical", "rebaseline", "sel:1", Some("b1")),
        Some(false)
    );
    let short = "acknowledge hardware_fault critical b1";
    assert_eq!(
        acknowledged_by("critical", short, "sel:1", Some("b1")),
        Some(false)
    );
    let blank = ack("hardware_fault", "critical", "b1", "");
    assert_eq!(
        acknowledged_by("critical", &blank, "sel:1", Some("b1")),
        Some(false)
    );
}

/// Proves: only an operator's `note` counts as an acknowledgement: the same line written by
/// another source or under another code acknowledges nothing; and a filesystem alert, which has
/// no record, is acknowledged by a note about no record.
///
/// Catches: an acknowledgement forged by a daemon's record, and a filesystem alert that cannot be
/// acknowledged.
#[test]
fn only_an_operators_note_acknowledges_and_a_filesystem_alert_is_told_by_no_record() {
    let line = "acknowledge hardware_fault warning b1 ecc/DIMM D1";
    let fault = event("sel:1", "ecc", "DIMM D1", UNIX - 100);
    let forged = |source: &str, code: &str| Record {
        source: source.to_owned(),
        code: code.to_owned(),
        ..note("note:1", "sel:1", line)
    };
    for (source, code) in [("sel", "note"), ("operator", "other")] {
        let enrollment = facts(
            vec![fault.clone(), forged(source, code)],
            Some(health_in("b1")),
        );
        let alerts = derived_over(&OpsState::default(), &enrollment);
        assert!(!alerts[0].said.acknowledged, "{source} {code}");
    }
    let enrollment = facts(vec![fault.clone(), forged("operator", "note")], None);
    assert!(
        derived_over(&OpsState::default(), &enrollment)[0]
            .said
            .acknowledged
    );

    let full = agent::HostHealth {
        filesystems: vec![filesystem("/var", 3)],
        ..health_in("b1")
    };
    let words = "acknowledge storage_failing critical b1 filesystem_full//var";
    let enrollment = facts(vec![note("note:2", "", words)], Some(full.clone()));
    let alerts = derived_over(&OpsState::default(), &enrollment);
    assert_eq!(
        findings(&alerts),
        [(Kind::StorageFailing, "filesystem_full//var".to_owned())]
    );
    assert!(alerts[0].said.acknowledged);
    let worse = facts(
        vec![note(
            "note:2",
            "",
            "acknowledge storage_failing warning b1 filesystem_full//var",
        )],
        Some(full),
    );
    assert!(
        !derived_over(&OpsState::default(), &worse)[0]
            .said
            .acknowledged
    );
}

/// Proves: the alerts of two hosts are told apart: each host's records raise its own alerts,
/// a host that only sent a health (no log) still raises its filesystem alert, and a host's
/// acknowledgement does not silence another's.
///
/// Catches: one host's log read for another's, and a host with no log skipped.
#[test]
fn each_hosts_alerts_come_from_its_own_log_and_health() {
    let mut enrollment = facts(
        vec![event("sel:1", "ecc", "DIMM D1", UNIX - 100)],
        Some(health_in("b1")),
    );
    enrollment.health.last.insert(
        host("d2"),
        agent::HostHealth {
            filesystems: vec![filesystem("/", 1)],
            ..health_in("b9")
        },
    );
    let alerts = derived_over(&OpsState::default(), &enrollment);
    assert_eq!(
        alerts
            .iter()
            .map(|alert| (alert.subject.host.as_str(), alert.subject.kind))
            .collect::<Vec<_>>(),
        [("d1", Kind::HardwareFault), ("d2", Kind::StorageFailing)]
    );
}

/// Proves: a severity goes into the words of a record and of an acknowledgement as `critical` or
/// `warning`.
///
/// Catches: a token respelled, which no acknowledgement written before would match.
#[test]
fn a_severity_is_worded_critical_or_warning() {
    assert_eq!(severity_token(proto::AlertSeverity::Critical), "critical");
    assert_eq!(severity_token(proto::AlertSeverity::Warning), "warning");
}

/// A BMC record of `d1`'s log with `id`, of the component `thermal`, at `severity`, asserted
/// (`asserted`) or an event, whose code is `code` and subject `subject`.
fn bmc_record(id: &str, (code, subject): (&str, &str), severity: &str, state: &str) -> Record {
    Record {
        component: "thermal".to_owned(),
        severity: severity.to_owned(),
        state: state.to_owned(),
        ..event(id, code, subject, UNIX - 100)
    }
}

/// Proves: a fan's record is never a critical alert, whatever severity it was stored at: a
/// `fan_failed` record a daemon of the release before stored at critical (asserted, not
/// deasserted) is a warning `hardware_fault`, as is a `fan_threshold` warning; a critical
/// record of any other code beside them keeps its own severity: a `cpu_thermal_trip` of the
/// component `cpu`, and a `power_supply_failed` given the fans' component `thermal`, since the
/// rule is the code's, not the component's; and an operator's acknowledgement of the stored
/// `fan_failed` at critical still acknowledges the warning it is now.
///
/// Catches: an alert of a fan stored before the change, or sent by a daemon not yet updated,
/// still critical, which would cordon a healthy host for repair again; and a rule wider than the
/// fans that would let a critical record of another part go below critical.
#[test]
fn a_fan_record_is_at_most_a_warning_whatever_severity_it_was_stored_at() {
    use proto::AlertSeverity::{Critical, Warning};
    let records = vec![
        bmc_record("sel:1", ("fan_failed", "FAN3"), "critical", "asserted"),
        bmc_record("sel:2", ("fan_threshold", "FAN4"), "warning", "asserted"),
        Record {
            component: "cpu".to_owned(),
            ..bmc_record(
                "sel:3",
                ("cpu_thermal_trip", "CPU1 Status"),
                "critical",
                "event",
            )
        },
        bmc_record(
            "sel:4",
            ("power_supply_failed", "PSU2"),
            "critical",
            "asserted",
        ),
    ];
    let mut judged: Vec<(String, Option<proto::AlertSeverity>)> = derived(records.clone())
        .into_iter()
        .map(|alert| (alert.subject.finding, alert.said.severity))
        .collect();
    judged.sort();
    assert_eq!(
        judged,
        [
            ("cpu_thermal_trip/CPU1 Status".to_owned(), Some(Critical)),
            ("fan_failed/FAN3".to_owned(), Some(Warning)),
            ("fan_threshold/FAN4".to_owned(), Some(Warning)),
            ("power_supply_failed/PSU2".to_owned(), Some(Critical)),
        ]
    );

    let acknowledged = note(
        "note:1",
        "sel:1",
        "acknowledge hardware_fault critical - fan_failed/FAN3",
    );
    let enrollment = facts(vec![records[0].clone(), acknowledged], None);
    let fan = derived_over(&OpsState::default(), &enrollment);
    assert_eq!(
        fan.iter()
            .map(|alert| (alert.said.severity, alert.said.acknowledged))
            .collect::<Vec<_>>(),
        [(Some(Warning), true)]
    );
}
