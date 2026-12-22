//! `Alerts.Acknowledge` and `Alerts.Rebaseline` over a coordinator: who may call, each refusal in
//! its order, the audit entry and the note record each success writes, an acknowledged alert
//! listed as such, a rebaseline that ends the open capacity assertion, and the failures of the
//! audit, the hardware event log and the baseline store. Each coordinator reads a fixed time; none
//! reads a clock.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_wire::HostId;

use crate::audit_file::UnixClock;
use crate::baseline::{BaselineStore, Capacity, HostBaseline, MemoryBaselines, Open};
use crate::hardware_log::{HardwareLog, MemoryLog, Query, Record};
use crate::log_records::digest_id;
use crate::marks_support::{NEW_DAEMON, WEB, ask, beat_of, operator, rig, runs, start};
use crate::operator::{Caller, entry_proto};
use crate::testutil::{Rig, ops_of};

use proto::AlertsRefusal as Refusal;

/// The time the coordinators of these tests read.
pub(crate) const UNIX: u64 = 1_800_000_000;

/// The finding of the alert of DIMM D1 the tests acknowledge.
pub(crate) const FINDING: &str = "memory_uncorrectable/DIMM D1";

/// The notes of the calls that are not about the notes.
pub(crate) const NOTES: &str = "replaced DIMM D1";

/// The host `name`.
pub(crate) fn host(name: &str) -> HostId {
    name.parse().expect("a host id")
}

/// How a [`FlakyBaselines`] fails.
#[derive(Clone, Copy, Debug)]
pub(crate) enum Mode {
    /// It does not.
    Whole,
    /// Every read fails.
    ReadsFail,
    /// Every write fails.
    WritesFail,
    /// This many `get`s answer what is held; after them every read answers that nothing is.
    VanishesAfter(usize),
}

/// Baselines in memory that fail as the test says: the store of a coordinator whose database
/// answers badly.
#[derive(Debug)]
pub(crate) struct FlakyBaselines {
    inner: MemoryBaselines,
    mode: Mutex<Mode>,
}

impl FlakyBaselines {
    /// A store that holds nothing and does not fail.
    pub(crate) fn new() -> Arc<Self> {
        Arc::new(Self {
            inner: MemoryBaselines::default(),
            mode: Mutex::new(Mode::Whole),
        })
    }

    /// From now on, fail as `mode` says.
    pub(crate) fn fail(&self, mode: Mode) {
        *self.mode.lock().unwrap_or_else(PoisonError::into_inner) = mode;
    }
}

impl BaselineStore for FlakyBaselines {
    fn get(&self, host: &str) -> Result<Option<HostBaseline>, String> {
        let mut mode = self.mode.lock().unwrap_or_else(PoisonError::into_inner);
        match &mut *mode {
            Mode::ReadsFail => Err("the table cannot be read".to_owned()),
            Mode::VanishesAfter(0) => Ok(None),
            Mode::VanishesAfter(left) => {
                *left -= 1;
                self.inner.get(host)
            }
            Mode::Whole | Mode::WritesFail => self.inner.get(host),
        }
    }

    fn all(&self) -> Result<BTreeMap<String, HostBaseline>, String> {
        let mode = *self.mode.lock().unwrap_or_else(PoisonError::into_inner);
        match mode {
            Mode::ReadsFail => Err("the table cannot be read".to_owned()),
            _ => self.inner.all(),
        }
    }

    fn put(&self, host: &str, baseline: &HostBaseline) -> Result<(), String> {
        let mode = *self.mode.lock().unwrap_or_else(PoisonError::into_inner);
        match mode {
            Mode::WritesFail => Err("the table cannot be written".to_owned()),
            _ => self.inner.put(host, baseline),
        }
    }
}

/// A hardware event log in memory that refuses writes while `down`.
#[derive(Debug, Default)]
pub(crate) struct FlakyLog {
    inner: MemoryLog,
    pub(crate) down: AtomicBool,
}

impl HardwareLog for FlakyLog {
    fn write(&self, records: &[Record]) -> Result<(), String> {
        if self.down.load(Ordering::SeqCst) {
            return Err("the disk is full".to_owned());
        }
        self.inner.write(records)
    }

    fn page(&self, query: &Query) -> Result<Vec<Record>, String> {
        self.inner.page(query)
    }
}

/// A coordinator over a log and baselines that can fail, and what it runs on.
pub(crate) struct World {
    pub(crate) rig: Rig,
    pub(crate) log: Arc<FlakyLog>,
    pub(crate) baselines: Arc<FlakyBaselines>,
}

/// A world named `name`, its time [`UNIX`], with the host `d1` heard.
pub(crate) fn world(name: &str) -> World {
    let mut rig = rig(name, "");
    let log = Arc::new(FlakyLog::default());
    let baselines = FlakyBaselines::new();
    let unix: UnixClock = Arc::new(|| UNIX);
    rig.coordinator = start(&rig.dir, &rig.clock, "")
        .with_ops(ops_of(&rig.dir).with_unix(unix))
        .with_hardware_log(log.clone())
        .with_baselines(baselines.clone());
    hear(&rig, "d1");
    World {
        rig,
        log,
        baselines,
    }
}

/// A heartbeat of the daemon of `name` that announces `host-health-v1`.
pub(crate) fn hear(rig: &Rig, name: &str) {
    let mut beat = beat_of(NEW_DAEMON, vec![runs(WEB, "1.0")]);
    beat.agent_features
        .push(crate::host_health::FEATURE.to_owned());
    ask(rig, name, "daemon", beat);
}

/// A record of a fault a daemon read of `component`, `code` and `subject`, as `severity`.
pub(crate) fn fault(
    event_id: &str,
    time_unix: u64,
    (component, code, subject): (&str, &str, &str),
    severity: &str,
) -> Record {
    Record {
        event_id: event_id.to_owned(),
        time_unix,
        component: component.to_owned(),
        subject: subject.to_owned(),
        severity: severity.to_owned(),
        state: "event".to_owned(),
        source: "sel".to_owned(),
        code: code.to_owned(),
        message: format!("{code} on {subject}"),
        ..Record::default()
    }
}

/// The record of an uncorrectable error of DIMM `dimm`.
pub(crate) fn dimm(event_id: &str, time_unix: u64, dimm: &str) -> Record {
    fault(
        event_id,
        time_unix,
        ("memory", "memory_uncorrectable", dimm),
        "critical",
    )
}

/// Writes `records` to the log of `name`.
pub(crate) fn write(world: &World, name: &str, records: Vec<Record>) {
    world
        .rig
        .coordinator
        .write_own_records(&host(name), records)
        .expect("written");
}

/// Every record of `d1`'s log a person wrote, newest first.
pub(crate) fn notes(world: &World) -> Vec<Record> {
    world
        .rig
        .coordinator
        .host_records(&host("d1"))
        .expect("read")
        .into_iter()
        .filter(|record| record.source == "operator")
        .collect()
}

/// The alerts `Alerts.List` answers.
fn listed(world: &World) -> Vec<proto::Alert> {
    world
        .rig
        .coordinator
        .list_alerts(&operator(), proto::ListAlertsRequest {})
        .expect("listed")
        .alerts
}

/// The alert of `kind` with `finding`.
pub(crate) fn alert_of(
    world: &World,
    kind: proto::AlertKind,
    finding: &str,
) -> Option<proto::Alert> {
    listed(world)
        .into_iter()
        .find(|alert| alert.kind() == kind && alert.finding == finding)
}

/// The audit entries of the alerts' two actions, oldest first, in the ring.
pub(crate) fn audited(world: &World) -> Vec<crate::ops::AuditEntry> {
    world
        .rig
        .coordinator
        .ops
        .state()
        .audit
        .into_iter()
        .filter(|entry| entry.action.starts_with("alert_"))
        .collect()
}

/// An acknowledgement of `finding` of `host` with `notes`.
pub(crate) fn ack(host: &str, finding: &str, notes: &str) -> proto::AcknowledgeAlertRequest {
    proto::AcknowledgeAlertRequest {
        host_id: host.to_owned(),
        finding: finding.to_owned(),
        notes: notes.to_owned(),
    }
}

/// A rebaseline of `host` with `notes`.
pub(crate) fn rebase(host: &str, notes: &str) -> proto::RebaselineHostRequest {
    proto::RebaselineHostRequest {
        host_id: host.to_owned(),
        notes: notes.to_owned(),
    }
}

/// `Alerts.Acknowledge` of `finding` of `d1` as an operator, with [`NOTES`].
pub(crate) fn acknowledge(
    world: &World,
    finding: &str,
) -> Result<proto::AcknowledgeAlertResponse, Refusal> {
    world
        .rig
        .coordinator
        .acknowledge_alert(&operator(), ack("d1", finding, NOTES))
}

/// A capacity of `mem_total_kib` of memory and nothing else.
pub(crate) fn capacity(mem_total_kib: u64) -> Capacity {
    Capacity {
        mem_total_kib,
        ..Capacity::default()
    }
}

/// The baseline of a 256 GiB host that lost 16 GiB: its highest report, the one it sent last, the
/// 16 modules its inventory record names, and one open `capacity_short`.
pub(crate) fn short_baseline() -> HostBaseline {
    HostBaseline {
        installed_memory_bytes: 274_877_906_944,
        memory_modules: 16,
        high: capacity(268_320_876),
        last: capacity(251_543_660),
        boot_id: "b7c1".to_owned(),
        boot_first_unix: UNIX - 3_600,
        open: vec![Open {
            finding: "memory".to_owned(),
            component: "memory".to_owned(),
            event_id: "baseline:short".to_owned(),
        }],
        ..HostBaseline::default()
    }
}

/// The record that asserts the short memory [`short_baseline`] holds open.
pub(crate) fn short_record() -> Record {
    Record {
        event_id: "baseline:short".to_owned(),
        time_unix: UNIX - 3_600,
        component: "memory".to_owned(),
        subject: "memory".to_owned(),
        severity: "warning".to_owned(),
        state: "asserted".to_owned(),
        source: "baseline".to_owned(),
        code: "capacity_short".to_owned(),
        message: "Memory 16 GiB short".to_owned(),
        ..Record::default()
    }
}

// ---- who may call and what each call refuses -----------------------------------------------

/// Proves: neither call is the CI token's (`forbidden`) or an anonymous caller's
/// (`unauthorized`), whatever the request holds, and a refused call writes no audit entry, no
/// note and no baseline.
///
/// Catches: a call that reaches the audit or the log before it knows who calls.
#[test]
fn neither_call_is_ci_s_or_an_anonymous_caller_s() {
    let world = world("alerts-notes-callers");
    write(&world, "d1", vec![dimm("sel:1", UNIX - 60, "DIMM D1")]);
    world
        .baselines
        .put("d1", &short_baseline())
        .expect("seeded");
    for (caller, refusal) in [
        (Caller::Ci, Refusal::Forbidden),
        (Caller::Anonymous, Refusal::Unauthorized),
    ] {
        let acked = world
            .rig
            .coordinator
            .acknowledge_alert(&caller, ack("d1", FINDING, NOTES));
        assert_eq!(acked, Err(refusal));
        let rebased = world
            .rig
            .coordinator
            .rebaseline_host(&caller, rebase("d1", NOTES));
        assert_eq!(rebased, Err(refusal));
    }
    assert_eq!(audited(&world), vec![]);
    assert_eq!(notes(&world), vec![]);
    assert_eq!(
        world.baselines.get("d1").expect("read"),
        Some(short_baseline())
    );
}

/// Proves: notes that are empty or only white space are `notes_required`, notes over 120 bytes
/// once trimmed or with a control character (a line break too) are `invalid_request`, for both
/// calls, and the notes are judged before the host id: no notes with a host id that is no node
/// id is `notes_required`. Notes of exactly 120 bytes, white space around them left out, are
/// taken as they are trimmed.
///
/// Catches: a call accepted with no word on what was done, notes the log's record cannot hold, a
/// host id read before the notes, and a bound that is off by one.
#[test]
fn notes_are_required_trimmed_and_at_most_120_bytes_with_no_control_character() {
    let world = world("alerts-notes-notes");
    write(&world, "d1", vec![dimm("sel:1", UNIX - 60, "DIMM D1")]);
    world
        .baselines
        .put("d1", &short_baseline())
        .expect("seeded");
    let call = |host: &str, notes: &str| {
        (
            world
                .rig
                .coordinator
                .acknowledge_alert(&operator(), ack(host, FINDING, notes))
                .map(drop),
            world
                .rig
                .coordinator
                .rebaseline_host(&operator(), rebase(host, notes))
                .map(drop),
        )
    };
    for notes in ["", "   ", "\n\t ", "\u{a0}"] {
        assert_eq!(
            call("d1", notes),
            (Err(Refusal::NotesRequired), Err(Refusal::NotesRequired)),
            "{notes:?}"
        );
    }
    assert_eq!(
        call("Not A Host", ""),
        (Err(Refusal::NotesRequired), Err(Refusal::NotesRequired))
    );
    let long = "n".repeat(121);
    for notes in [long.as_str(), "a\u{7}b", "line\nbreak", " tab\there "] {
        assert_eq!(
            call("d1", notes),
            (Err(Refusal::InvalidRequest), Err(Refusal::InvalidRequest)),
            "{notes:?}"
        );
    }
    assert_eq!(audited(&world), vec![]);

    let exactly = "n".repeat(120);
    let padded = format!("  {exactly}\n");
    let done = world
        .rig
        .coordinator
        .acknowledge_alert(&operator(), ack("d1", FINDING, &padded))
        .expect("acknowledged");
    assert_eq!(done.entry.expect("an entry").reason, Some(exactly));
}

/// Proves: a host id that is no node id is `invalid_request` for both calls, and a finding that is
/// empty, over 96 bytes or has a control character is `invalid_request` for an acknowledgement;
/// a finding of exactly 96 bytes is read, and is `unknown_alert` for no alert has it.
///
/// Catches: a host or a finding the log cannot hold written to it, and a finding bound off by one.
#[test]
fn a_host_id_and_a_finding_that_break_their_rule_are_invalid() {
    let world = world("alerts-notes-invalid");
    let acked = |host: &str, finding: &str| {
        world
            .rig
            .coordinator
            .acknowledge_alert(&operator(), ack(host, finding, NOTES))
            .map(drop)
    };
    assert_eq!(acked("Not A Host", FINDING), Err(Refusal::InvalidRequest));
    assert_eq!(
        world
            .rig
            .coordinator
            .rebaseline_host(&operator(), rebase("Not A Host", NOTES))
            .map(drop),
        Err(Refusal::InvalidRequest)
    );
    let long = "f".repeat(97);
    for finding in ["", long.as_str(), "a\u{7}b", "a\nb"] {
        assert_eq!(
            acked("d1", finding),
            Err(Refusal::InvalidRequest),
            "{finding:?}"
        );
    }
    assert_eq!(acked("d1", &"f".repeat(96)), Err(Refusal::UnknownAlert));
    assert_eq!(audited(&world), vec![]);
}

/// Proves: an acknowledgement of a finding the host has no alert of, of a finding another host
/// has, or of a host the coordinator never heard, is `unknown_alert`, and writes no audit entry
/// and no note.
///
/// Catches: a note written for an alert that is not there, which would flag the alert of the same
/// finding when it comes.
#[test]
fn an_alert_the_host_does_not_have_is_unknown() {
    let world = world("alerts-notes-unknown-alert");
    hear(&world.rig, "d2");
    write(&world, "d1", vec![dimm("sel:1", UNIX - 60, "DIMM D1")]);
    for (host, finding) in [
        ("d1", "memory_uncorrectable/DIMM D2"),
        ("d2", FINDING),
        ("d9", FINDING),
    ] {
        assert_eq!(
            world
                .rig
                .coordinator
                .acknowledge_alert(&operator(), ack(host, finding, NOTES))
                .map(drop),
            Err(Refusal::UnknownAlert),
            "{host} {finding}"
        );
    }
    assert_eq!(audited(&world), vec![]);
    assert_eq!(notes(&world), vec![]);
}

/// Proves: when the alerts cannot be read (the enrollment store fails) an acknowledgement is
/// `store_failed`, not `unknown_alert`, and writes nothing.
///
/// Catches: an acknowledgement refused as naming no alert because the alerts were not read.
#[tokio::test]
async fn an_acknowledgement_is_store_failed_when_the_alerts_cannot_be_read() {
    use crate::enrollment::os_random;
    use crate::enrollment::tests::support::{Rig as EnrollmentRig, coordinator_over};
    let fs = Arc::new(hostkeeper_enrollment::fs::FaultFs::new());
    let enrollment = EnrollmentRig::over("alerts-notes-failing", fs.clone(), os_random());
    let rig = coordinator_over("alerts-notes-failing-coordinator", &enrollment).await;
    fs.fail_at(fs.count() + 1);
    let acked = rig
        .coordinator
        .acknowledge_alert(&operator(), ack("d1", FINDING, NOTES));
    assert_eq!(acked, Err(Refusal::StoreFailed));
    assert!(
        rig.coordinator
            .ops
            .state()
            .audit
            .iter()
            .all(|entry| !entry.action.starts_with("alert_"))
    );
}

// ---- Alerts.Acknowledge --------------------------------------------------------------------

/// Proves: an acknowledgement of the alert of DIMM D1 writes exactly one audit entry
/// (`alert_acknowledge`, by the operator, for host `d1`, the notes as the reason) answered as the
/// ring holds it, and exactly one note record with every field: source `operator`, code `note`,
/// by the operator, the notes as its message, about the alert's first record, the kind, severity,
/// boot (`-` for none known) and finding in its raw text, in the alert's component; the alert is
/// then listed `acknowledged`, the alert of DIMM D2 is not, and the same call again is a second
/// audit entry and the same note.
///
/// Catches: a note that is about the alert's newest record instead of its first, a finding
/// that flags its neighbour, a missing audit entry, and a second note for a repeated call.
#[test]
fn an_acknowledgement_is_one_audit_entry_and_one_note_and_flags_only_its_alert() {
    let world = world("alerts-notes-ack");
    write(
        &world,
        "d1",
        vec![
            dimm("sel:1", UNIX - 7_200, "DIMM D1"),
            dimm("sel:2", UNIX - 3_600, "DIMM D1"),
            dimm("sel:3", UNIX - 60, "DIMM D2"),
        ],
    );
    let first = alert_of(&world, proto::AlertKind::HardwareFault, FINDING).expect("an alert");
    assert_eq!(first.events, vec!["sel:1".to_owned(), "sel:2".to_owned()]);
    assert!(!first.acknowledged);

    let done = acknowledge(&world, FINDING).expect("acknowledged");

    let entries = audited(&world);
    let [entry] = entries.as_slice() else {
        panic!("one audit entry: {entries:?}");
    };
    assert_eq!(done.entry, Some(entry_proto(entry)));
    assert_eq!(
        (
            entry.action.as_str(),
            entry.by.as_str(),
            entry.node_id.as_deref(),
            entry.reason.as_deref()
        ),
        ("alert_acknowledge", "operator", Some("d1"), Some(NOTES))
    );
    let want = Record {
        host_id: "d1".to_owned(),
        event_id: digest_id(
            "note",
            &[
                "d1",
                FINDING,
                "hardware_fault",
                &UNIX.to_string(),
                "operator",
                NOTES,
            ],
        ),
        time_unix: UNIX,
        observed_unix: UNIX,
        component: "memory".to_owned(),
        severity: "info".to_owned(),
        state: "event".to_owned(),
        source: "operator".to_owned(),
        code: "note".to_owned(),
        message: NOTES.to_owned(),
        raw: format!("acknowledge hardware_fault critical - {FINDING}"),
        about: "sel:1".to_owned(),
        by: "operator".to_owned(),
        ..Record::default()
    };
    assert_eq!(notes(&world), vec![want.clone()]);
    let after = alert_of(&world, proto::AlertKind::HardwareFault, FINDING).expect("an alert");
    assert!(after.acknowledged, "{after:?}");
    let other = alert_of(
        &world,
        proto::AlertKind::HardwareFault,
        "memory_uncorrectable/DIMM D2",
    )
    .expect("an alert");
    assert!(!other.acknowledged, "{other:?}");

    acknowledge(&world, FINDING).expect("acknowledged again");
    assert_eq!(audited(&world).len(), 2);
    assert_eq!(notes(&world), vec![want]);
}

/// Proves: an alert with no record (a filesystem nearly full, from the host's health) is
/// acknowledged with a note about no record, in the component the alert has (`disk`), with the
/// severity the alert has (`warning`) and the boot the host's last health names in its raw text
/// and in the record, and the alert is listed acknowledged.
///
/// Catches: a note of an alert with no first record that is about another alert's record, a
/// component dropped, a boot dropped from the note, and an alert of no record that no note can
/// flag.
#[test]
fn an_alert_with_no_record_is_acknowledged_with_the_hosts_boot() {
    let world = world("alerts-notes-ack-health");
    world.rig.coordinator.health.reports.note(
        &host("d1"),
        agent::HostHealth {
            boot_id: "b7c1".to_owned(),
            filesystems: vec![agent::FilesystemUse {
                mount: "/var".to_owned(),
                size_bytes: 100,
                available_bytes: 8,
            }],
            ..agent::HostHealth::default()
        },
    );
    let finding = "filesystem_full//var";
    let before = alert_of(&world, proto::AlertKind::StorageFailing, finding).expect("an alert");
    assert!(!before.acknowledged, "{before:?}");

    acknowledge(&world, finding).expect("acknowledged");

    let written = notes(&world);
    let [note] = written.as_slice() else {
        panic!("one note: {written:?}");
    };
    assert_eq!(
        (
            note.component.as_str(),
            note.about.as_str(),
            note.boot_id.as_str(),
            note.raw.as_str()
        ),
        (
            "disk",
            "",
            "b7c1",
            "acknowledge storage_failing warning b7c1 filesystem_full//var"
        )
    );
    let after = alert_of(&world, proto::AlertKind::StorageFailing, finding).expect("an alert");
    assert!(after.acknowledged, "{after:?}");
}

/// Proves: an alert whose records name no component is acknowledged by a note in the component
/// `host`, about its first record, with the boot of the alert in its raw text.
///
/// Catches: a note with an empty component, which a log of tokens does not take.
#[test]
fn an_alert_whose_records_name_no_component_is_noted_in_the_host_component() {
    let world = world("alerts-notes-ack-host");
    write(
        &world,
        "d1",
        vec![Record {
            event_id: "reboot:1".to_owned(),
            time_unix: UNIX - 60,
            boot_id: "b9".to_owned(),
            severity: "warning".to_owned(),
            state: "event".to_owned(),
            source: "shutdown".to_owned(),
            code: "unexpected_reboot".to_owned(),
            message: "Rebooted with no clean shutdown".to_owned(),
            ..Record::default()
        }],
    );

    acknowledge(&world, "unexpected_reboot/b9").expect("acknowledged");

    let written = notes(&world);
    let [note] = written.as_slice() else {
        panic!("one note: {written:?}");
    };
    assert_eq!(
        (
            note.component.as_str(),
            note.about.as_str(),
            note.raw.as_str()
        ),
        (
            "host",
            "reboot:1",
            "acknowledge unexpected_reboot warning - unexpected_reboot/b9"
        )
    );
}

/// Proves: two alerts of one host that have the same finding (a memory fault and a disk fault of
/// the same code and subject) are acknowledged by one call: one audit entry and one note for each,
/// each naming its own kind, with ids that differ.
///
/// Catches: an acknowledgement that flags the first alert it finds and leaves the other, and two
/// notes with one id of which the log keeps one.
#[test]
fn a_finding_two_alerts_have_is_acknowledged_for_both_by_one_call() {
    let world = world("alerts-notes-ack-both");
    write(
        &world,
        "d1",
        vec![
            fault("sel:1", UNIX - 60, ("memory", "fault", "S1"), "warning"),
            fault("smart:1", UNIX - 60, ("disk", "fault", "S1"), "warning"),
        ],
    );

    acknowledge(&world, "fault/S1").expect("acknowledged");

    assert_eq!(audited(&world).len(), 1);
    let mut raws: Vec<String> = notes(&world).into_iter().map(|note| note.raw).collect();
    raws.sort();
    assert_eq!(
        raws,
        vec![
            "acknowledge hardware_fault warning - fault/S1".to_owned(),
            "acknowledge storage_failing warning - fault/S1".to_owned(),
        ]
    );
    let ids: BTreeSet<String> = notes(&world)
        .into_iter()
        .map(|note| note.event_id)
        .collect();
    assert_eq!(ids.len(), 2);
}
