//! `Alerts.Rebaseline` over a coordinator, and the failures of the audit, the hardware event log
//! and the baseline store under both calls: a rebaseline that ends the open capacity assertion
//! and confirms the baseline, one that has nothing open, a host with no capacity report, the audit
//! that cannot be appended, a log that cannot be written and a baseline store that fails. The
//! helpers are those of `alerts_notes_tests.rs`.

use std::sync::atomic::Ordering;

use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use crate::alerts_notes::tests::{
    FINDING, Mode, NOTES, UNIX, ack, acknowledge, alert_of, audited, capacity, dimm, host, notes,
    rebase, short_baseline, short_record, world, write,
};
use crate::baseline::{BaselineStore, HostBaseline};
use crate::hardware_log::Record;
use crate::log_records::digest_id;
use crate::marks_support::operator;
use crate::operator::entry_proto;

use proto::AlertsRefusal as Refusal;

// ---- Alerts.Rebaseline ---------------------------------------------------------------------

/// Proves: a rebaseline of a host with an open `capacity_short` audits `alert_rebaseline` (one
/// entry, answered as the ring holds it), replaces the baseline by the last report and confirms
/// it, keeps the installed memory, ends the open assertion with a record about it, writes one
/// note (about the assertion it ended, raw `rebaseline`, component `memory`, every other field
/// as an acknowledgement's), and the `capacity_regressed` alert is gone.
///
/// Catches: a rebaseline that leaves the assertion open, one that loses the installed memory, a
/// note about no assertion, and an alert that stands after its condition was accepted.
#[test]
fn a_rebaseline_ends_the_open_capacity_assertion_and_confirms_the_baseline() {
    let world = world("alerts-notes-rebaseline");
    write(&world, "d1", vec![short_record()]);
    world
        .baselines
        .put("d1", &short_baseline())
        .expect("seeded");
    assert!(
        alert_of(
            &world,
            proto::AlertKind::CapacityRegressed,
            "capacity_short/memory"
        )
        .is_some()
    );

    let done = world
        .rig
        .coordinator
        .rebaseline_host(&operator(), rebase("d1", NOTES))
        .expect("rebaselined");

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
        ("alert_rebaseline", "operator", Some("d1"), Some(NOTES))
    );
    let held = world
        .baselines
        .get("d1")
        .expect("read")
        .expect("a baseline");
    assert_eq!(
        (
            held.confirmed,
            held.high,
            held.last,
            held.open,
            held.installed_memory_bytes,
            held.memory_modules
        ),
        (
            true,
            capacity(251_543_660),
            capacity(251_543_660),
            vec![],
            274_877_906_944,
            16
        )
    );
    let records = world
        .rig
        .coordinator
        .host_records(&host("d1"))
        .expect("read");
    assert!(
        records
            .iter()
            .any(|r| r.state == "deasserted" && r.about == "baseline:short"),
        "{records:?}"
    );
    let want = Record {
        host_id: "d1".to_owned(),
        event_id: digest_id(
            "note",
            &["d1", "", "rebaseline", &UNIX.to_string(), "operator", NOTES],
        ),
        time_unix: UNIX,
        observed_unix: UNIX,
        component: "memory".to_owned(),
        severity: "info".to_owned(),
        state: "event".to_owned(),
        source: "operator".to_owned(),
        code: "note".to_owned(),
        message: NOTES.to_owned(),
        raw: "rebaseline".to_owned(),
        about: "baseline:short".to_owned(),
        by: "operator".to_owned(),
        ..Record::default()
    };
    assert_eq!(notes(&world), vec![want]);
    assert!(
        alert_of(
            &world,
            proto::AlertKind::CapacityRegressed,
            "capacity_short/memory"
        )
        .is_none()
    );
}

/// Proves: a rebaseline of a host with nothing open confirms its baseline and writes a note about
/// no record.
///
/// Catches: a rebaseline that needs an open assertion, and a note about a record that is not
/// there.
#[test]
fn a_rebaseline_with_nothing_open_confirms_the_baseline_and_is_about_no_record() {
    let world = world("alerts-notes-rebaseline-quiet");
    let quiet = HostBaseline {
        open: Vec::new(),
        ..short_baseline()
    };
    world.baselines.put("d1", &quiet).expect("seeded");

    world
        .rig
        .coordinator
        .rebaseline_host(&operator(), rebase("d1", NOTES))
        .expect("rebaselined");

    let held = world
        .baselines
        .get("d1")
        .expect("read")
        .expect("a baseline");
    assert!(held.confirmed);
    let written = notes(&world);
    let [note] = written.as_slice() else {
        panic!("one note: {written:?}");
    };
    assert_eq!((note.about.as_str(), note.raw.as_str()), ("", "rebaseline"));
}

/// Proves: a host the coordinator holds no baseline of, and one whose baseline holds no capacity
/// report (only the installed memory its inventory record gave), is `unknown_host`, and a refused
/// call writes no audit entry and no note.
///
/// Catches: a baseline of nothing confirmed by a call, which would judge every later report
/// against an empty one.
#[test]
fn a_host_with_no_capacity_report_is_unknown_to_a_rebaseline() {
    let world = world("alerts-notes-rebaseline-unknown");
    let rebased = || {
        world
            .rig
            .coordinator
            .rebaseline_host(&operator(), rebase("d1", NOTES))
            .map(drop)
    };
    assert_eq!(rebased(), Err(Refusal::UnknownHost));
    let seeded = HostBaseline {
        installed_memory_bytes: 274_877_906_944,
        memory_modules: 16,
        ..HostBaseline::default()
    };
    world.baselines.put("d1", &seeded).expect("seeded");
    assert_eq!(rebased(), Err(Refusal::UnknownHost));
    assert_eq!(audited(&world), vec![]);
    assert_eq!(notes(&world), vec![]);
    assert_eq!(world.baselines.get("d1").expect("read"), Some(seeded));
}

// ---- failures ------------------------------------------------------------------------------

/// Proves: with the audit file taking no lines, an acknowledgement and a rebaseline are
/// `audit_unavailable` and change nothing (no note, the baseline as it was, no entry); once the
/// file takes lines again the same calls are made.
///
/// Catches: a note or a rebaseline that stands with no audit line of who made it, and a refusal
/// reported as `store_failed`.
#[tokio::test]
async fn both_calls_are_audit_unavailable_when_the_audit_cannot_be_appended() {
    let (rig, down) = crate::audit_refusal_tests::full_disk("alerts-notes-audit").await;
    let unix = rig.coordinator.ops.unix_now();
    rig.coordinator
        .write_own_records(&host("d1"), vec![dimm("sel:1", unix - 60, "DIMM D1")])
        .expect("written");
    rig.coordinator
        .health
        .baselines
        .put("d1", &short_baseline())
        .expect("seeded");
    let acked = || {
        rig.coordinator
            .acknowledge_alert(&operator(), ack("d1", FINDING, NOTES))
            .map(drop)
    };
    let rebased = || {
        rig.coordinator
            .rebaseline_host(&operator(), rebase("d1", NOTES))
            .map(drop)
    };
    let operator_notes = || {
        rig.coordinator
            .host_records(&host("d1"))
            .expect("read")
            .into_iter()
            .filter(|record| record.source == "operator")
            .count()
    };

    assert_eq!(acked(), Err(Refusal::AuditUnavailable));
    assert_eq!(rebased(), Err(Refusal::AuditUnavailable));
    assert_eq!(operator_notes(), 0);
    let held = rig.coordinator.health.baselines.get("d1").expect("read");
    assert_eq!(held, Some(short_baseline()));

    down.store(false, Ordering::SeqCst);
    assert_eq!(acked(), Ok(()));
    assert_eq!(rebased(), Ok(()));
    assert_eq!(operator_notes(), 2);
}

/// Proves: when the log cannot be written an acknowledgement is `store_failed`, with its audit
/// entry standing and no note; once the log takes records again the same call writes the note; a
/// rebaseline that cannot write its note is `store_failed` with the baseline already confirmed
/// and its entry standing.
///
/// Catches: a failed log write reported as done, and a retry that cannot write the note the
/// failed call owed.
#[test]
fn a_log_that_cannot_be_written_is_store_failed_and_the_audit_entry_stands() {
    let world = world("alerts-notes-log-down");
    write(&world, "d1", vec![dimm("sel:1", UNIX - 60, "DIMM D1")]);
    world
        .baselines
        .put(
            "d1",
            &HostBaseline {
                open: Vec::new(),
                ..short_baseline()
            },
        )
        .expect("seeded");
    world.log.down.store(true, Ordering::SeqCst);

    assert_eq!(
        acknowledge(&world, FINDING).map(drop),
        Err(Refusal::StoreFailed)
    );
    assert_eq!(audited(&world).len(), 1);
    assert_eq!(notes(&world), vec![]);
    assert_eq!(
        world
            .rig
            .coordinator
            .rebaseline_host(&operator(), rebase("d1", NOTES))
            .map(drop),
        Err(Refusal::StoreFailed)
    );
    assert_eq!(audited(&world).len(), 2);
    assert!(
        world
            .baselines
            .get("d1")
            .expect("read")
            .expect("held")
            .confirmed
    );

    world.log.down.store(false, Ordering::SeqCst);
    acknowledge(&world, FINDING).expect("acknowledged");
    assert_eq!(notes(&world).len(), 1);
}

/// Proves: a baseline store that cannot be read is `store_failed` for a rebaseline before any
/// audit entry is written; one that cannot be written is `store_failed` after the entry, with the
/// baseline as it was; and one that loses the host between the check and the rebaseline is
/// `unknown_host`.
///
/// Catches: a rebaseline answered done over a baseline that was not replaced, and a store failure
/// answered as an unknown host.
#[test]
fn a_baseline_store_that_fails_is_store_failed_and_one_that_loses_the_host_is_unknown() {
    let world = world("alerts-notes-baseline-fails");
    write(&world, "d1", vec![short_record()]);
    world
        .baselines
        .put("d1", &short_baseline())
        .expect("seeded");
    let rebased = || {
        world
            .rig
            .coordinator
            .rebaseline_host(&operator(), rebase("d1", NOTES))
            .map(drop)
    };

    world.baselines.fail(Mode::ReadsFail);
    assert_eq!(rebased(), Err(Refusal::StoreFailed));
    assert_eq!(audited(&world), vec![]);

    world.baselines.fail(Mode::WritesFail);
    assert_eq!(rebased(), Err(Refusal::StoreFailed));
    assert_eq!(audited(&world).len(), 1);
    assert_eq!(notes(&world), vec![]);
    world.baselines.fail(Mode::Whole);
    assert_eq!(
        world.baselines.get("d1").expect("read"),
        Some(short_baseline())
    );

    world.baselines.fail(Mode::VanishesAfter(1));
    assert_eq!(rebased(), Err(Refusal::UnknownHost));
    assert_eq!(audited(&world).len(), 2);
}
