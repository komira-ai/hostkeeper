//! The repair cordon over a coordinator: which alerts cordon (thermal and fan warnings alone never
//! do), the run and the note an alert that cordons makes, an observation repeated, a second alert
//! that joins the run, a host put back and a new alert after it, and a log that could not be read,
//! a note the log refuses and a change the store refuses. Each coordinator reads a fixed time;
//! none reads a clock.

use std::sync::atomic::Ordering;

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use super::{MAX_REASON_BYTES, cordons, note, repair_run};
use crate::alerts::log_alerts::HealthFacts;
use crate::alerts::{Alert, Kind as AlertKind, Observed, Said, Subject};
use crate::alerts_notes::tests::{FINDING, UNIX, World, dimm, host, world, write};
use crate::audit_actions::MAINTENANCE_SCHEDULE;
use crate::hardware_log::Record;
use crate::host_groups_support::{SELF, World as GroupWorld};
use crate::log_records::digest_id;
use crate::maintenance_runs::{Run, Step, new_id};
use crate::ops::AuditEntry;

/// An alert of `kind` of `d1` about `component`, at `severity`, from the records `events`.
fn alert(
    kind: AlertKind,
    component: &str,
    severity: Option<proto::AlertSeverity>,
    events: &[&str],
) -> Alert {
    Alert {
        subject: Subject {
            host: "d1".to_owned(),
            finding: format!("{component}/x"),
            ..Subject::of(kind)
        },
        message: "d1: something".to_owned(),
        said: Said {
            severity,
            events: events.iter().map(|id| (*id).to_owned()).collect(),
            component: component.to_owned(),
            ..Said::default()
        },
    }
}

/// The maintenance runs `world` holds.
fn runs(world: &World) -> Vec<Run> {
    world.rig.coordinator.ops.state().maintenance_runs
}

/// The `maintenance_schedule` entries of the audit, oldest first.
fn scheduled(entries: Vec<AuditEntry>) -> Vec<AuditEntry> {
    entries
        .into_iter()
        .filter(|entry| entry.action == MAINTENANCE_SCHEDULE)
        .collect()
}

/// The coordinator's repair notes of `name`'s log, oldest first.
fn repair_notes(world: &World, name: &str) -> Vec<Record> {
    let mut notes: Vec<Record> = world
        .rig
        .coordinator
        .host_records(&host(name))
        .expect("read")
        .into_iter()
        .filter(|record| record.source == "coordinator" && record.code == "note")
        .collect();
    notes.reverse();
    notes
}

/// Observes the alerts of `world`.
fn observe(world: &World) {
    world.rig.coordinator.observe_alerts().expect("observed");
}

/// The reason, the note's line and the run of the alert of [`FINDING`].
const NAMED: &str = "hardware_fault memory_uncorrectable/DIMM D1";

/// Proves: a critical `hardware_fault`, a critical `storage_failing` and a `capacity_regressed`
/// of memory, CPUs or disks cordon their host; a warning fault, a warning disk, a short NIC, a
/// full filesystem (no record), an alert of no record and an alert of another kind do not.
///
/// Catches: a warning that takes a host out of service, a NIC's lost carrier that drains a host,
/// and a cordon of an alert no record names (a full disk an operator clears by deleting files).
#[test]
fn only_critical_faults_and_shortages_of_memory_cpus_or_disks_cordon() {
    use proto::AlertSeverity::{Critical, Warning};
    let rows = [
        (AlertKind::HardwareFault, "memory", Some(Critical), true),
        (AlertKind::HardwareFault, "cpu", Some(Warning), false),
        (AlertKind::HardwareFault, "memory", None, false),
        (AlertKind::StorageFailing, "disk", Some(Critical), true),
        (AlertKind::StorageFailing, "disk", Some(Warning), false),
        (AlertKind::CapacityRegressed, "memory", None, true),
        (AlertKind::CapacityRegressed, "cpu", None, true),
        (AlertKind::CapacityRegressed, "disk", None, true),
        (AlertKind::CapacityRegressed, "pcie", None, false),
        (AlertKind::UnexpectedReboot, "host", Some(Critical), false),
    ];
    for (kind, component, severity, cordoning) in rows {
        let found = alert(kind, component, severity, &["sel:1"]);
        assert_eq!(
            cordons(&found),
            cordoning,
            "{kind:?} {component} {severity:?}"
        );
    }
    let unrecorded = alert(AlertKind::StorageFailing, "disk", Some(Critical), &[]);
    assert!(!cordons(&unrecorded));
}

/// Proves: a critical fault of `d1`'s memory, at its observation, stores one run of the
/// coordinator's: the kind `repair` on `d1` alone, no window, no batch, no drain deadline, the
/// group's last host taken, `d1` waiting, the reason `repair: hardware_fault <finding>`;
/// audits it `maintenance_schedule` by `coordinator`, the reason followed by `run <id>`; and
/// writes one note of the coordinator's to `d1`'s log, about the fault's first record, in the
/// boot `d1`'s health names. A second observation of the same alert changes nothing.
///
/// Catches: an alert that cordons nothing, a run another run's batch or window holds back, a
/// cordon no one can find in the audit or the log, and a run or note at every observation.
#[test]
fn a_critical_fault_cordons_its_host_once_with_a_run_an_entry_and_a_note() {
    let world = world("repair-cordons");
    world.rig.coordinator.health.reports.note(
        &host("d1"),
        agent::HostHealth {
            boot_id: "b7".to_owned(),
            ..agent::HostHealth::default()
        },
    );
    write(&world, "d1", vec![dimm("sel:1", UNIX - 60, "DIMM D1")]);
    observe(&world);

    let id = new_id(&[], UNIX);
    let reason = format!("repair: {NAMED}");
    assert_eq!(
        runs(&world),
        vec![repair_run(
            id.clone(),
            &host("d1"),
            "",
            reason.clone(),
            UNIX
        )]
    );
    let run = &runs(&world)[0];
    assert_eq!(run.kinds, vec![crate::maintenance_runs::Kind::Repair]);
    assert_eq!(run.host_ids, vec!["d1".to_owned()]);
    assert_eq!(run.drain_deadline_secs, Some(0));
    assert!(run.take_last_host && run.batch.is_none());
    assert_eq!(
        (run.by.as_str(), run.hosts[0].step),
        ("coordinator", Step::Waiting)
    );
    assert!(run.holds_for_repair("d1"));
    assert!(
        !run.cordons_for_repair("d1"),
        "a waiting turn cordons nothing"
    );

    let entries = scheduled(world.rig.coordinator.ops.state().audit);
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].by, "coordinator");
    assert_eq!(entries[0].node_id.as_deref(), Some("d1"));
    assert_eq!(entries[0].host_group, None);
    assert_eq!(entries[0].reason, Some(format!("{reason} run {id}")));

    let notes = repair_notes(&world, "d1");
    assert_eq!(
        notes,
        vec![Record {
            host_id: "d1".to_owned(),
            machine_serial: notes[0].machine_serial.clone(),
            event_id: digest_id("note", &["d1", "repair", &id, "sel:1"]),
            time_unix: UNIX,
            observed_unix: UNIX,
            boot_id: "b7".to_owned(),
            component: "memory".to_owned(),
            severity: "info".to_owned(),
            state: "event".to_owned(),
            source: "coordinator".to_owned(),
            code: "note".to_owned(),
            message: format!("cordoned for repair: {NAMED}; drained and held until put back"),
            raw: format!("repair {id} {NAMED}"),
            about: "sel:1".to_owned(),
            by: "coordinator".to_owned(),
            ..Record::default()
        }]
    );

    observe(&world);
    assert_eq!(runs(&world).len(), 1);
    assert_eq!(scheduled(world.rig.coordinator.ops.state().audit).len(), 1);
    assert_eq!(repair_notes(&world, "d1"), notes);
}

/// Proves: a second alert that cordons a host already cordoned joins its run: `; <kind>
/// <finding>` is added to the run's reason, audited the same way, and noted about its own first
/// record, with no second run.
///
/// Catches: two repair runs of one host (the second waiting on the first, which never ends
/// before a put back) and an alert that cordoned the host with no word of it in the run.
#[test]
fn a_second_alert_of_a_cordoned_host_joins_its_run() {
    let world = world("repair-joins");
    write(&world, "d1", vec![dimm("sel:1", UNIX - 60, "DIMM D1")]);
    observe(&world);
    write(&world, "d1", vec![dimm("sel:2", UNIX - 30, "DIMM D2")]);
    observe(&world);

    let id = new_id(&[], UNIX);
    let reason = format!("repair: {NAMED}; hardware_fault memory_uncorrectable/DIMM D2");
    let held = runs(&world);
    assert_eq!(held.len(), 1);
    assert_eq!(held[0].reason, reason);
    let entries = scheduled(world.rig.coordinator.ops.state().audit);
    assert_eq!(entries.len(), 2);
    assert_eq!(entries[1].reason, Some(format!("{reason} run {id}")));
    let mut abouts: Vec<String> = repair_notes(&world, "d1")
        .into_iter()
        .map(|note| note.about)
        .collect();
    // Both notes are of one second: the log orders them by id.
    abouts.sort();
    assert_eq!(abouts, ["sel:1", "sel:2"]);
}

/// Proves: a repair run's reason that a joining alert takes past its bound is cut to
/// [`MAX_REASON_BYTES`], keeps its start and the joined alert's, and is audited once more.
///
/// Catches: a reason that grows past what the stores and the console take.
#[test]
fn a_joined_reason_is_cut_to_its_bound() {
    let world = world("repair-cut");
    write(&world, "d1", vec![dimm("sel:1", UNIX - 60, "DIMM D1")]);
    observe(&world);
    world
        .rig
        .coordinator
        .ops
        .change(
            crate::ops::Write::BeforeMemory,
            AuditEntry::new("test", "seed"),
            |state| {
                state.maintenance_runs[0].reason = "r".repeat(230);
            },
        )
        .expect("seeded");
    write(&world, "d1", vec![dimm("sel:2", UNIX - 30, "DIMM D2")]);
    observe(&world);
    let reason = runs(&world)[0].reason.clone();
    assert_eq!(reason.len(), MAX_REASON_BYTES);
    assert!(
        reason.starts_with(&format!("{}; hardware_fault memory_", "r".repeat(230))),
        "{reason}"
    );
    assert_eq!(scheduled(world.rig.coordinator.ops.state().audit).len(), 2);
}

/// Proves: a host whose repair turn ended (an operator put it back) is not cordoned again by the
/// alert that cordoned it, still standing; a new alert of it stores a new repair run.
///
/// Catches: a host drained again at every observation after its put back while the alert
/// stands, and a host never cordoned again once it was.
#[test]
fn a_host_put_back_is_cordoned_again_by_a_new_alert_alone() {
    let world = world("repair-put-back");
    write(&world, "d1", vec![dimm("sel:1", UNIX - 60, "DIMM D1")]);
    observe(&world);
    world
        .rig
        .coordinator
        .ops
        .change(
            crate::ops::Write::BeforeMemory,
            AuditEntry::new("test", "seed"),
            |state| {
                state.maintenance_runs[0].hosts[0].step = Step::Done;
            },
        )
        .expect("seeded");
    observe(&world);
    assert_eq!(runs(&world).len(), 1);

    write(&world, "d1", vec![dimm("sel:3", UNIX - 10, "DIMM D3")]);
    observe(&world);
    let held = runs(&world);
    assert_eq!(held.len(), 2);
    let fresh = held
        .iter()
        .find(|run| run.holds_for_repair("d1"))
        .expect("a new run");
    assert_eq!(
        fresh.reason,
        "repair: hardware_fault memory_uncorrectable/DIMM D3"
    );
    assert_eq!(fresh.id, format!("run-{UNIX}-2"));
}

/// Proves: when the log refuses the note, the run and its entry are stored all the same; the
/// next observation writes the note and neither joins the alert to the run again nor audits.
///
/// Catches: a note lost for good (the alert would cordon the host again after its put back), and
/// a reason that names one alert twice.
#[test]
fn a_note_the_log_refuses_is_written_at_the_next_observation() {
    let world = world("repair-note-refused");
    write(&world, "d1", vec![dimm("sel:1", UNIX - 60, "DIMM D1")]);
    world.log.down.store(true, Ordering::SeqCst);
    observe(&world);
    assert_eq!(runs(&world).len(), 1);
    assert_eq!(repair_notes(&world, "d1"), Vec::<Record>::new());

    world.log.down.store(false, Ordering::SeqCst);
    observe(&world);
    let held = runs(&world);
    assert_eq!(held.len(), 1);
    assert_eq!(held[0].reason, format!("repair: {NAMED}"));
    assert_eq!(scheduled(world.rig.coordinator.ops.state().audit).len(), 1);
    assert_eq!(repair_notes(&world, "d1").len(), 1);
}

/// A critical fault of `name`'s memory as an observation finds it.
fn fault_of(name: &str) -> Observed {
    let mut found = alert(
        AlertKind::HardwareFault,
        "memory",
        Some(proto::AlertSeverity::Critical),
        &["sel:1"],
    );
    found.subject.host = name.to_owned();
    found.subject.finding = FINDING.to_owned();
    Observed {
        alert: found,
        first_unix: UNIX,
    }
}

/// Proves: nothing is cordoned while a log could not be read, nor for an alert whose host is no
/// host id.
///
/// Catches: a cordon decided on part of a log (a host cordoned again by an alert whose note the
/// unread log holds).
#[test]
fn nothing_is_cordoned_while_a_log_could_not_be_read() {
    let world = world("repair-unread");
    let unread = HealthFacts::default();
    world
        .rig
        .coordinator
        .cordon_for_repair(&[fault_of("d1")], &unread);
    let read = HealthFacts {
        read: true,
        ..HealthFacts::default()
    };
    world
        .rig
        .coordinator
        .cordon_for_repair(&[fault_of("not a host!")], &read);
    assert_eq!(runs(&world), Vec::<Run>::new());
    assert_eq!(repair_notes(&world, "d1"), Vec::<Record>::new());
}

/// Proves: a change the store refuses stores no run and writes no note; once the store takes
/// changes again the same alert cordons its host, the run's host in the group the host is
/// enrolled in, and the entry naming that group.
///
/// Catches: a note that says the host is cordoned when no run holds it (it would never be
/// cordoned), and a turn with no group.
#[test]
fn a_change_the_store_refuses_cordons_nothing_until_it_is_taken() {
    let world = GroupWorld::new("repair-store");
    world.enroll("h1");
    world.put("web", &[SELF], None).expect("put");
    world.move_to("h1", "web").expect("moved");
    let facts = HealthFacts {
        read: true,
        ..HealthFacts::default()
    };
    world.fake.fail();
    world
        .coordinator()
        .cordon_for_repair(&[fault_of("h1")], &facts);
    let state = world.coordinator().ops.state();
    assert_eq!(state.maintenance_runs, Vec::<Run>::new());
    assert!(
        world
            .coordinator()
            .host_records(&host("h1"))
            .expect("read")
            .is_empty()
    );

    world.fake.heal();
    world
        .coordinator()
        .cordon_for_repair(&[fault_of("h1")], &facts);
    let held = world.coordinator().ops.state().maintenance_runs;
    assert_eq!(held.len(), 1);
    assert_eq!(held[0].host_group, "");
    assert_eq!(held[0].hosts[0].host_group, "web");
    let entries = scheduled(world.coordinator().ops.state().audit);
    assert_eq!(
        entries.last().and_then(|entry| entry.host_group.clone()),
        Some("web".to_owned())
    );
    assert_eq!(
        world
            .coordinator()
            .host_records(&host("h1"))
            .expect("read")
            .len(),
        1
    );
}

/// Proves: the note of an alert of the host's own records (no component) names the component
/// `host`, as every record must name one.
///
/// Catches: a note the log refuses for good for an empty component, so the alert cordons the host
/// again after its put back.
#[test]
fn the_note_of_an_alert_of_no_component_names_the_host() {
    let found = alert(
        AlertKind::HardwareFault,
        "",
        Some(proto::AlertSeverity::Critical),
        &["sel:9"],
    );
    let written = note(&host("d1"), "run-1-1", &found, UNIX, "");
    assert_eq!(
        (written.component.as_str(), written.about.as_str()),
        ("host", "sel:9")
    );
}

/// A `thermal_critical` record of `source` about `subject`, at warning: an hwmon sensor at its
/// `crit`, or the BMC's serious temperature event.
fn thermal(event_id: &str, time_unix: u64, (source, subject): (&str, &str), state: &str) -> Record {
    Record {
        event_id: event_id.to_owned(),
        time_unix,
        component: "thermal".to_owned(),
        subject: subject.to_owned(),
        severity: "warning".to_owned(),
        state: state.to_owned(),
        source: source.to_owned(),
        code: "thermal_critical".to_owned(),
        message: format!("Sensor {subject} at or over its critical"),
        ..Record::default()
    }
}

/// Proves: a host whose only hardware records are `thermal_critical` warnings (three hwmon
/// sensors, one of them hot, cooled and hot again, and one of the BMC's) raises one warning
/// `hardware_fault` for each sensor, and no observation of them, however often, stores a repair
/// run, an audit entry or a note; a critical uncorrectable memory error of the same host still
/// cordons it, with a reason that names the memory alone.
///
/// Catches: a CPU that throttles itself under load taking its host out of service and holding
/// every release from it, and a burst of thermal warnings counted up to a repair cause.
#[test]
fn thermal_warnings_alone_never_cordon_and_a_memory_fault_still_does() {
    let world = world("repair-thermal-warnings");
    let hot = |subject: &str, second: u64| {
        let id = format!("hwmon:{subject}:hot:{second}");
        thermal(&id, second, ("hwmon", subject), "asserted")
    };
    let core = "coretemp/Core 17";
    let cooled = Record {
        about: format!("hwmon:{core}:hot:{}", UNIX - 600),
        ..thermal(
            &format!("hwmon:{core}:cool:{}", UNIX - 500),
            UNIX - 500,
            ("hwmon", core),
            "deasserted",
        )
    };
    write(
        &world,
        "d1",
        vec![
            hot(core, UNIX - 600),
            cooled,
            hot(core, UNIX - 400),
            hot("coretemp/Package id 1", UNIX - 300),
            hot("coretemp/Core 3", UNIX - 200),
            thermal("sel:7", UNIX - 100, ("sel", "CPU1 Temp"), "event"),
        ],
    );
    observe(&world);
    observe(&world);
    let mut faults: Vec<(String, Option<proto::AlertSeverity>)> = world
        .rig
        .coordinator
        .observe_alerts()
        .expect("observed")
        .into_iter()
        .map(|one| one.alert)
        .filter(|alert| alert.subject.kind == AlertKind::HardwareFault)
        .map(|alert| (alert.subject.finding, alert.said.severity))
        .collect();
    faults.sort_by(|a, b| a.0.cmp(&b.0));
    let warning = Some(proto::AlertSeverity::Warning);
    assert_eq!(
        faults,
        [
            ("thermal_critical/CPU1 Temp".to_owned(), warning),
            ("thermal_critical/coretemp/Core 17".to_owned(), warning),
            ("thermal_critical/coretemp/Core 3".to_owned(), warning),
            ("thermal_critical/coretemp/Package id 1".to_owned(), warning),
        ]
    );
    assert_eq!(runs(&world), Vec::<Run>::new());
    assert_eq!(
        scheduled(world.rig.coordinator.ops.state().audit),
        Vec::<AuditEntry>::new()
    );
    assert_eq!(repair_notes(&world, "d1"), Vec::<Record>::new());

    write(&world, "d1", vec![dimm("sel:8", UNIX - 60, "DIMM D1")]);
    observe(&world);
    let held = runs(&world);
    assert_eq!(held.len(), 1);
    assert_eq!(held[0].reason, format!("repair: {NAMED}"));
    let abouts: Vec<String> = repair_notes(&world, "d1")
        .into_iter()
        .map(|note| note.about)
        .collect();
    assert_eq!(abouts, ["sel:8"]);
}

/// Proves: a critical memory fault cordons its host; once its repair turn is ordered and refused
/// by the daemon (staging with the refusal as its reason) the host is cordoned, and an operator's
/// put back of that turn, with the fault still standing, ends the turn done and the cordon; the
/// next observation of the same fault stores no second run and does not cordon the host again,
/// since the repair note of the fault's first record stands. A new record of a new episode would.
///
/// Catches: a host put back while its hardware alert stands that is cordoned again at the next
/// observation, so a put back of a turn that never drained lifts the cordon for an instant only.
#[test]
fn a_repair_turn_put_back_before_it_drained_is_not_cordoned_again_by_its_standing_alert() {
    let world = world("repair-put-back-early");
    let memory = crate::alerts_notes::tests::fault(
        "sel:7",
        UNIX - 60,
        ("memory", "memory_uncorrectable", "DIMM D1"),
        "critical",
    );
    write(&world, "d1", vec![memory]);
    observe(&world);
    assert_eq!(runs(&world).len(), 1);
    let cordoned = |world: &World| {
        crate::holds::marks_of(&world.rig.coordinator.ops.state())
            .cordoned_for_repair
            .iter()
            .any(|held| held.as_str() == "d1")
    };
    assert!(!cordoned(&world), "a waiting turn cordons nothing");
    world
        .rig
        .coordinator
        .ops
        .change(
            crate::ops::Write::BeforeMemory,
            AuditEntry::new("test", "seed"),
            |state| {
                let turn = &mut state.maintenance_runs[0].hosts[0];
                turn.step = Step::Staging;
                turn.order_try = 1;
                "invalid_order: the order's maintain.kinds".clone_into(&mut turn.reason);
            },
        )
        .expect("seeded");
    assert!(cordoned(&world));

    let run_id = runs(&world)[0].id.clone();
    world
        .rig
        .coordinator
        .maintenance_put_back(
            &crate::marks_support::operator(),
            proto::PutBackMaintenanceHostRequest {
                run_id,
                host_id: "d1".to_owned(),
                reason: "DIMM reseated; the alert is stale".to_owned(),
            },
        )
        .expect("taken");
    assert_eq!(runs(&world)[0].hosts[0].step, Step::Done);
    assert!(!cordoned(&world));

    observe(&world);
    let held = runs(&world);
    assert_eq!(held.len(), 1, "no second repair run");
    assert!(!held[0].holds_for_repair("d1"));
    assert!(!cordoned(&world));
}

/// A fan record of the BMC's in `d1`'s log, about `subject`, with `code` at `severity`, asserted.
fn fan(event_id: &str, (code, subject): (&str, &str), severity: &str) -> Record {
    Record {
        event_id: event_id.to_owned(),
        time_unix: UNIX - 300,
        component: "thermal".to_owned(),
        subject: subject.to_owned(),
        severity: severity.to_owned(),
        state: "asserted".to_owned(),
        source: "sel".to_owned(),
        code: code.to_owned(),
        message: format!("Fan below its lower critical threshold on {subject}"),
        ..Record::default()
    }
}

/// Proves: a host whose only open alerts are of its fans (a `fan_threshold` warning, and a
/// `fan_failed` record a daemon of the release before stored at critical) has two warning
/// `hardware_fault` alerts, and no observation of them, however often, stores a repair run, an
/// audit entry or a note; a critical `cpu_thermal_trip` of the same host still cordons it, with a
/// reason that names the thermal trip alone.
///
/// Catches: a fan idling at its board's factory lower limit, or an old `fan_failed` record still
/// standing after the update, taking a healthy host out of service; and a real cooling failure,
/// told by the CPU's thermal trip, no longer cordoning.
#[test]
fn fan_alerts_alone_never_cordon_and_a_cpu_thermal_trip_still_does() {
    let world = world("repair-fans");
    write(
        &world,
        "d1",
        vec![
            fan("sel:1", ("fan_failed", "FAN3"), "critical"),
            fan("sel:2", ("fan_threshold", "FAN4"), "warning"),
        ],
    );
    observe(&world);
    observe(&world);
    let mut faults: Vec<(String, Option<proto::AlertSeverity>)> = world
        .rig
        .coordinator
        .observe_alerts()
        .expect("observed")
        .into_iter()
        .map(|one| one.alert)
        .filter(|alert| alert.subject.kind == AlertKind::HardwareFault)
        .map(|alert| (alert.subject.finding, alert.said.severity))
        .collect();
    faults.sort();
    let warning = Some(proto::AlertSeverity::Warning);
    assert_eq!(
        faults,
        [
            ("fan_failed/FAN3".to_owned(), warning),
            ("fan_threshold/FAN4".to_owned(), warning),
        ]
    );
    assert_eq!(runs(&world), Vec::<Run>::new());
    assert_eq!(
        scheduled(world.rig.coordinator.ops.state().audit),
        Vec::<AuditEntry>::new()
    );
    assert_eq!(repair_notes(&world, "d1"), Vec::<Record>::new());

    let trip = crate::alerts_notes::tests::fault(
        "sel:9",
        UNIX - 60,
        ("cpu", "cpu_thermal_trip", "CPU1 Status"),
        "critical",
    );
    write(&world, "d1", vec![trip]);
    observe(&world);
    let held = runs(&world);
    assert_eq!(held.len(), 1);
    assert_eq!(
        held[0].reason,
        "repair: hardware_fault cpu_thermal_trip/CPU1 Status"
    );
    let abouts: Vec<String> = repair_notes(&world, "d1")
        .into_iter()
        .map(|note| note.about)
        .collect();
    assert_eq!(abouts, ["sel:9"]);
}
