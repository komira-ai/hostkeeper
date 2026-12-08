//! A repair turn (docs/design/host-health-alerts.md section 6), as the transition function answers
//! it: no stage, each service drained, then held for repair in place of an apply, with no
//! `cutover` and no `verify`; a deferred drain holds it too; Put back resumes the drained services
//! in reverse and ends it done; Retry is refused.

use hostkeeper_steps::maintenance::{
    Action, Ending, Event, HELD_FOR_REPAIR, Kind, Launch, MaintenanceRecord, Outcome, RunStep,
    TransitionError, next_action, transition,
};

use crate::support::{defer, drain, fail, on, record, resume, run_step, service};

fn held() -> Action {
    Action::End(Ending::Halted(HELD_FOR_REPAIR.to_owned()))
}

/// Every step a repair turn over `services` launches, each ended well, and the record and action
/// it stands at once nothing more is launched.
fn drained(services: &[&str]) -> (Vec<Launch>, MaintenanceRecord, Action) {
    let mut rec = record(&[Kind::Repair], services);
    let mut launches = Vec::new();
    let mut next = next_action(&rec);
    while let Action::Launch(_) = next {
        let (launch, after, action) = run_step(&rec, Outcome::Ok);
        launches.push(launch);
        rec = after;
        next = action;
    }
    (launches, rec, next)
}

/// Catches a repair turn that stages (`prepare`), applies (`cutover`) or checks (`verify`), or
/// that is not held once drained: a turn of `repair` over js-agent and tierstore launches their
/// two drains and nothing else, and then stands halted `held_for_repair` at the apply step,
/// a halt read from the record and not written to its `halted`.
#[test]
fn a_repair_turn_drains_each_service_and_is_then_held_for_repair() {
    let fresh = record(&[Kind::Repair], &["js-agent", "tierstore"]);
    assert!(fresh.repairs());
    assert_eq!(next_action(&fresh), drain("js-agent"));
    let (launches, rec, next) = drained(&["js-agent", "tierstore"]);
    assert_eq!(
        launches,
        [
            Launch::Drain(service("js-agent")),
            Launch::Drain(service("tierstore")),
        ]
    );
    assert_eq!(next, held());
    assert_eq!(next_action(&rec), held());
    assert_eq!(rec.halted, None);
    assert_eq!(rec.step, RunStep::Apply);
    assert_eq!(rec.drained, [service("js-agent"), service("tierstore")]);
    assert!(rec.kinds.iter().all(|kind| !kind.applied));
}

/// Catches a repair turn with no service to drain that launches anything or ends: it is held at
/// once.
#[test]
fn a_repair_turn_with_no_service_to_drain_is_held_at_once() {
    let rec = record(&[Kind::Repair], &[]);
    assert_eq!(next_action(&rec), held());
    let (launches, _, next) = drained(&[]);
    assert!(launches.is_empty());
    assert_eq!(next, held());
}

/// Catches a repair turn written under another name than `repair`, or a record of one that does
/// not read back as one: the kind is `repair` in the record's JSON and in words, and a turn of
/// another kind is no repair.
#[test]
fn the_repair_kind_is_written_and_named_repair() {
    let rec = record(&[Kind::Repair], &["js-agent"]);
    let written = serde_json::to_value(&rec).expect("JSON");
    assert_eq!(
        written["kinds"],
        serde_json::json!([{ "kind": "repair", "applied": false }])
    );
    let read: MaintenanceRecord = serde_json::from_value(written).expect("read back");
    assert!(read.repairs());
    assert_eq!(Kind::Repair.to_string(), "repair");
    assert!(!record(&[Kind::Linux], &["js-agent"]).repairs());
}

/// Catches a repair turn whose drain defers (exit 75) and is then put back as a deferral would
/// be, which would end the cordon with no operator: the turn halts with the drain's reason,
/// keeps the service drained, resumes nothing and is not deferred.
#[test]
fn a_repair_turn_whose_drain_defers_halts_and_resumes_nothing() {
    let rec = record(&[Kind::Repair], &["js-agent", "tierstore"]);
    let (launch, after, next) = run_step(&rec, defer("exit 75"));
    assert_eq!(launch, Launch::Drain(service("js-agent")));
    let reason = "drain js-agent: exit 75".to_owned();
    assert_eq!(next, Action::End(Ending::Halted(reason.clone())));
    assert_eq!(after.halted, Some(reason));
    assert_eq!(after.deferred, None);
    assert_eq!(after.drained, [service("js-agent")]);
}

/// Catches a Put back of a held repair turn that does not resume every drained service in
/// reverse, drops the halt's note, keeps the old try or does not end done: tierstore then
/// js-agent are resumed under try 2, the note is `held_for_repair`, and the turn ends done with
/// nothing drained and nothing applied.
#[test]
fn a_put_back_of_a_held_repair_turn_resumes_in_reverse_and_ends_done() {
    let (_, held_rec, _) = drained(&["js-agent", "tierstore"]);
    let (rec, next) = on(&held_rec, Event::PutBack { order_try: 2 });
    assert_eq!(next, resume("tierstore"));
    assert_eq!(rec.put_back, Some(HELD_FOR_REPAIR.to_owned()));
    assert_eq!(rec.order_try, 2);
    assert_eq!(rec.step, RunStep::PutBack);
    let (_, rec, next) = run_step(&rec, Outcome::Ok);
    assert_eq!(next, resume("js-agent"));
    let (_, rec, next) = run_step(&rec, Outcome::Ok);
    assert_eq!(next, Action::End(Ending::Done));
    assert_eq!(next_action(&rec), Action::End(Ending::Done));
    assert!(rec.drained.is_empty());
    assert!(rec.kinds.iter().all(|kind| !kind.applied));
}

/// Catches a Put back of a repair turn halted by a failed drain that does not resume what was
/// drained: the failed drain's service is resumed and the turn ends done.
#[test]
fn a_put_back_of_a_repair_turn_halted_by_its_drain_resumes_it() {
    let rec = record(&[Kind::Repair], &["js-agent"]);
    let (_, halted, _) = run_step(&rec, fail("exit 1"));
    let (rec, next) = on(&halted, Event::PutBack { order_try: 2 });
    assert_eq!(next, resume("js-agent"));
    assert_eq!(rec.put_back, Some("drain js-agent: exit 1".to_owned()));
    let (_, _, next) = run_step(&rec, Outcome::Ok);
    assert_eq!(next, Action::End(Ending::Done));
}

/// Catches a Retry that lifts a repair cordon: whether held for repair or halted by a failed
/// drain, a repair turn refuses Retry and nothing of it changes.
#[test]
fn a_retry_of_a_repair_turn_is_refused() {
    let (_, held_rec, _) = drained(&["js-agent"]);
    let (_, failed, _) = run_step(&record(&[Kind::Repair], &["js-agent"]), fail("exit 1"));
    for rec in [held_rec, failed] {
        let retried = Event::Retried {
            order_try: 2,
            boot: None,
        };
        assert_eq!(
            transition(&rec, retried),
            Err(TransitionError {
                event: "retried",
                at: "halted".to_owned(),
            })
        );
        assert_eq!(rec.order_try, 1);
    }
}

/// Catches a held repair turn that launches a step when it is started again (after a daemon
/// restart the sequencer asks the record what is next): `Started` does not fit it.
#[test]
fn a_held_repair_turn_launches_nothing_when_started() {
    let (_, held_rec, _) = drained(&["js-agent"]);
    assert_eq!(
        transition(&held_rec, Event::Started),
        Err(TransitionError {
            event: "started",
            at: "halted".to_owned(),
        })
    );
}
