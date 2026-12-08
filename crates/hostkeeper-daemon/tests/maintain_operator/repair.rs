//! A repair turn through `Daemon::order` (docs/design/host-health-alerts.md section 6): the
//! coordinator's `maintain` of the kind `repair` drains every service that names a `drain` and
//! launches no step of the maintenance hook (no `prepare`, `cutover` or `verify`); the turn then
//! stands halted `held_for_repair`, which the heartbeat reports, across a restart of the daemon,
//! until a `PUT_BACK` resumes the drained services in reverse and ends it done; a `RETRY` of it is
//! refused and changes nothing. All on the rig's scripted launcher.

use crate::support::Rig;
use crate::support_maintain::{
    ORDER, RUN, draining, launched, maintain, order_of, plain, record, terms,
};
use hostkeeper_daemon::maintenance_state::{run_state, wire_kind};
use hostkeeper_daemon::{Refusal, Reply};
use hostkeeper_hook::Verdict;
use hostkeeper_proto::hostkeeper::agent::v1::{
    MaintainAction, MaintenanceKind, MaintenanceStep, Order,
};
use hostkeeper_steps::maintenance::{HELD_FOR_REPAIR, Kind, MaintenanceRecord, RunStep};

const REPAIR: [MaintenanceKind; 1] = [MaintenanceKind::Repair];

/// A rig whose services `alpha` and `beta` both drain.
fn host(label: &str) -> Rig {
    let rig = Rig::new(label);
    draining(&rig, "alpha", "1.0.0");
    draining(&rig, "beta", "1.0.0");
    rig
}

/// The order [`ORDER`] of the repair run with `action`, try `order_try`.
fn acting(action: MaintainAction, order_try: u64) -> Order {
    let mut terms = terms(&REPAIR, None);
    terms.action = action.into();
    order_of(ORDER, order_try, terms)
}

fn halt(reason: &str, resent: bool) -> Reply {
    Reply::Finished {
        verdict: Verdict::Halt,
        reason: Some(reason.to_owned()),
        resent,
    }
}

fn strings(steps: &[&str]) -> Vec<String> {
    steps.iter().map(|step| (*step).to_owned()).collect()
}

/// Runs the repair turn of [`ORDER`] try 1 on `rig`, which must end held for repair; its record.
fn held(rig: &Rig) -> MaintenanceRecord {
    assert_eq!(
        rig.daemon().order(&maintain(&REPAIR)),
        halt(HELD_FOR_REPAIR, false)
    );
    record(rig).expect("the held record")
}

/// Catches a repair turn that stages, applies or checks (which would run the maintenance hook's
/// `prepare`, `cutover` or `verify` on a host held for repair), or that is not held once drained:
/// the order drains `alpha` then `beta` and nothing else, answers a halt `held_for_repair`, and
/// its record stands at the apply with both services drained, nothing applied and no halt
/// written.
#[test]
fn a_repair_order_drains_each_service_and_holds_the_host_for_repair() {
    let rig = host("maintain-repair-drains");
    let rec = held(&rig);
    assert_eq!(launched(&rig), strings(&["alpha drain", "beta drain"]));
    assert_eq!(rec.kinds.len(), 1);
    assert_eq!(rec.kinds[0].kind, Kind::Repair);
    assert!(!rec.kinds[0].applied);
    assert_eq!(rec.step, RunStep::Apply);
    assert_eq!(rec.halted, None);
    assert_eq!(rec.drained.len(), 2);
}

/// Catches a held repair turn reported as anything but halted, or with another reason, which
/// would let the coordinator read the cordon as over: the heartbeat's run state is `HALTED`,
/// `held_for_repair`, with no kind applied; and the wire's word of the kind is `REPAIR`.
#[test]
fn the_heartbeat_reports_a_held_repair_turn_halted_held_for_repair() {
    let rig = host("maintain-repair-report");
    let state = run_state(&held(&rig));
    assert_eq!(state.run_id, RUN);
    assert_eq!(state.order_id, ORDER);
    assert_eq!(state.step, i32::from(MaintenanceStep::Halted));
    assert_eq!(state.halted_reason, HELD_FOR_REPAIR);
    assert!(state.applied.is_empty());
    assert_eq!(wire_kind(Kind::Repair), MaintenanceKind::Repair);
}

/// Catches a host with nothing to drain whose repair turn launches anything, or ends: it is held
/// at once.
#[test]
fn a_repair_order_with_nothing_to_drain_holds_the_host_at_once() {
    let rig = Rig::new("maintain-repair-lone");
    plain(&rig, "alpha", "1.0.0");
    held(&rig);
    assert!(launched(&rig).is_empty());
}

/// Catches a cordon lifted by a restart: a daemon started again resumes nothing of the held
/// turn, a resend of the order answers the same halt as a resend and launches nothing, another
/// `maintain` is refused `busy`, and the heartbeat still reports the turn halted
/// `held_for_repair`.
#[test]
fn a_held_repair_turn_stays_held_across_a_restart_of_the_daemon() {
    let rig = host("maintain-repair-restart");
    held(&rig);
    let before = launched(&rig).len();
    let restarted = rig.daemon();
    assert_eq!(restarted.resume_maintenance(), None);
    assert_eq!(
        restarted.order(&maintain(&REPAIR)),
        halt(HELD_FOR_REPAIR, true)
    );
    let other = order_of("order-2", 1, terms(&[MaintenanceKind::Linux], None));
    assert!(matches!(
        restarted.order(&other),
        Reply::Refused {
            refusal: Refusal::Busy,
            ..
        }
    ));
    assert_eq!(launched(&rig).len(), before);
    let state = run_state(&record(&rig).expect("the record"));
    assert_eq!(state.step, i32::from(MaintenanceStep::Halted));
    assert_eq!(state.halted_reason, HELD_FOR_REPAIR);
}

/// Catches a Put back of a held repair turn that does not resume every drained service in
/// reverse, keeps the old try, drops the note, or does not end done: `PUT_BACK` try 2 launches
/// `beta`'s then `alpha`'s `resume` and nothing else, answers done, and the record ends with
/// nothing drained, try 2 and the note `held_for_repair`.
#[test]
fn a_put_back_of_a_held_repair_turn_resumes_in_reverse_and_ends_done() {
    let rig = host("maintain-repair-put-back");
    held(&rig);
    let before = launched(&rig).len();
    assert_eq!(
        rig.daemon().order(&acting(MaintainAction::PutBack, 2)),
        Reply::Finished {
            verdict: Verdict::Succeeded {
                promotion_pending: false,
            },
            reason: None,
            resent: false,
        }
    );
    assert_eq!(
        launched(&rig)[before..].to_vec(),
        strings(&["beta resume", "alpha resume"])
    );
    let done = record(&rig).expect("the record");
    assert_eq!(done.step, RunStep::Done);
    assert_eq!(done.order_try, 2);
    assert!(done.drained.is_empty());
    assert_eq!(done.put_back.as_deref(), Some(HELD_FOR_REPAIR));
    let state = run_state(&done);
    assert_eq!(state.step, i32::from(MaintenanceStep::Done));
    assert_eq!(state.halted_reason, "");
}

/// Catches a Retry that lifts a repair cordon: `RETRY` try 2 of a held repair turn is refused
/// `invalid_order` word for word, launches nothing and leaves the record as it was.
#[test]
fn a_retry_of_a_repair_turn_is_refused_and_changes_nothing() {
    let rig = host("maintain-repair-retry");
    let before = held(&rig);
    let steps = launched(&rig).len();
    assert_eq!(
        rig.daemon().order(&acting(MaintainAction::Retry, 2)),
        Reply::Refused {
            refusal: Refusal::InvalidOrder,
            detail: "the maintenance turn of order order-1 (run run-1) is a repair turn, which is \
                     not retried: it is put back"
                .to_owned(),
        }
    );
    assert_eq!(launched(&rig).len(), steps);
    assert_eq!(record(&rig), Some(before));
}

/// Catches a repair turn whose drain defers (exit 75) and is then put back as a deferral of an
/// update is, which would end the cordon with no operator: the turn halts with the drain's
/// reason, launches no `resume` and no hook step, and keeps both services drained.
#[test]
fn a_repair_turn_whose_drain_defers_halts_and_resumes_nothing() {
    let rig = host("maintain-repair-drain-75");
    rig.launcher.additive_exits("beta", &[75]);
    assert_eq!(
        rig.daemon().order(&maintain(&REPAIR)),
        halt("drain beta: exit 75", false)
    );
    assert_eq!(launched(&rig), strings(&["alpha drain", "beta drain"]));
    let rec = record(&rig).expect("the record");
    assert_eq!(rec.halted.as_deref(), Some("drain beta: exit 75"));
    assert_eq!(rec.deferred, None);
    assert_eq!(rec.drained.len(), 2);
}
