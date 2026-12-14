//! A repair turn that never drained (docs/design/host-health-alerts.md, section 6): its daemon's
//! refusal of the order, kept on the turn and shown `refused` until the daemon takes the order
//! ([`crate::decide_maintenance::refused`]); and its end by an operator's put back, waiting,
//! staging or refused ([`crate::maintenance_runs::RunHost::put_back_undrained`]), with the turn
//! that goes on should the daemon take the order it was sent after all. The repair run is seeded
//! as the coordinator's cordon stores it, and started by the heartbeats.

use std::sync::atomic::Ordering;

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::agent::v1::{MaintenanceKind, MaintenanceStep};
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_proto::hostkeeper::operator::v1::MaintenanceHostStep;
use hostkeeper_wire::wire::Heartbeat;

use crate::decide_maintenance::tests::{beat, group_with, maintain_id, table, tell};
use crate::holds::marks_of;
use crate::host_groups_support::{World, operator_entry};
use crate::maintenance::{kept_of, text_of};
use crate::maintenance_calls_tests::{GROUP, LINUX, get, host_at, kept, run_of, seed_runs};
use crate::maintenance_runs::{Act, Kind, NOT_DRAINED, Run, RunHost, Step};
use crate::maintenance_service::host_proto;
use crate::marks_support::operator;
use crate::orders::Order;

/// The id of the repair run of the tests.
const REPAIR: &str = "run-1900000000-2";

/// The order id of [`REPAIR`]'s `maintain`.
const REPAIR_ORDER: &str = "maintain-run-1900000000-2";

/// What a daemon says of a leftover package it cannot read, as it refuses the repair's order.
const DETAIL: &str = "hello: the manifest cannot be read: target.json is not an entry: \
                      hello/0.1.92 holds no target.json";

/// The notes of the operator's put back.
const NOTES: &str = "the host never drained; nothing was repaired";

/// The repair run [`REPAIR`] of `host` of [`GROUP`], its turn at `step`, as the coordinator's
/// cordon stores it.
fn repair_of(host: &str, step: Step) -> Run {
    Run {
        kinds: vec![Kind::Repair],
        host_ids: vec![host.to_owned()],
        host_group: String::new(),
        drain_deadline_secs: Some(0),
        take_last_host: true,
        by: "coordinator".to_owned(),
        ..run_of(REPAIR, vec![host_at(host, GROUP, step, 0, &[Kind::Repair])])
    }
}

/// A world named `name` of the group [`GROUP`] with h1 and h2, h1 waiting in [`REPAIR`].
fn waiting_repair(name: &str) -> World {
    let world = World::new(name);
    group_with(&world, GROUP, table(1, 0), &["h1", "h2"]);
    seed_runs(&world, vec![repair_of("h1", Step::Waiting)]);
    world
}

/// [`waiting_repair`] with h1 sent the repair's order, its turn staging; and the order it was
/// sent.
fn ordered_repair(name: &str) -> (World, Order) {
    let world = waiting_repair(name);
    let order = tell(&world, "h1", said(None, None)).expect("the repair's order");
    assert_eq!(maintain_id(Some(&order)), Some(REPAIR_ORDER));
    assert_eq!(turn(&world).step, Step::Staging);
    (world, order)
}

/// A heartbeat of a daemon that lists `repair` on demand and reports `record` (the step of its
/// run record of [`REPAIR`] taken by [`REPAIR_ORDER`], with the reason) and `refused`.
fn said(
    record: Option<(MaintenanceStep, &str)>,
    refused: Option<agent::MaintainRefusal>,
) -> Heartbeat {
    let mut said = beat(LINUX, None);
    let mut report = kept_of(&said).expect("a kept report").report().clone();
    report.on_demand = vec![MaintenanceKind::Repair as i32];
    report.run = record.map(|(step, reason)| agent::MaintenanceRunState {
        run_id: REPAIR.to_owned(),
        order_id: REPAIR_ORDER.to_owned(),
        step: step as i32,
        applied: Vec::new(),
        halted_reason: reason.to_owned(),
    });
    report.refused = refused;
    said.maintenance = Some(text_of(&report));
    said
}

/// The daemon's refusal `release_unreadable` with `detail` of the order `order_id` of `run`, try 1.
fn refusal(run: &str, order_id: &str, detail: &str) -> agent::MaintainRefusal {
    agent::MaintainRefusal {
        run_id: run.to_owned(),
        order_id: order_id.to_owned(),
        order_try: 1,
        refusal: "release_unreadable".to_owned(),
        detail: detail.to_owned(),
    }
}

/// h1's turn of [`REPAIR`].
fn turn(world: &World) -> RunHost {
    world
        .ops()
        .maintenance_runs
        .iter()
        .find(|run| run.id == REPAIR)
        .expect("the repair run")
        .hosts[0]
        .clone()
}

/// The time the world's coordinator reads now.
fn now(world: &World) -> u64 {
    world.coordinator().ops.unix_now()
}

/// Whether the marks of the world's store hold h1 cordoned for repair.
fn cordoned(world: &World) -> bool {
    marks_of(&world.ops())
        .cordoned_for_repair
        .iter()
        .any(|host| host.as_str() == "h1")
}

/// `PutBack` of h1 in [`REPAIR`] with [`NOTES`], by the operator.
fn put_back(
    world: &World,
) -> Result<proto::PutBackMaintenanceHostResponse, proto::MaintenanceRefusal> {
    world.coordinator().maintenance_put_back(
        &operator(),
        proto::PutBackMaintenanceHostRequest {
            run_id: REPAIR.to_owned(),
            host_id: "h1".to_owned(),
            reason: NOTES.to_owned(),
        },
    )
}

/// Proves: a daemon that refuses the repair's order (`release_unreadable`, as it reports in
/// `MaintenanceReport.refused`) has its turn kept staging with the reason
/// `release_unreadable: <detail>`, since the heartbeat that reported it, shown `refused` with that
/// reason by `Maintenance.Get`, audited once `maintenance_step` as `run <id> refused`; the host
/// stays cordoned, and is sent the same order again at each heartbeat. The same refusal again
/// changes nothing; a refusal with other words keeps the time the refusal began. The heartbeat
/// whose daemon reports the order's record clears the refusal (staging, no reason), and a refusal
/// still carried next to that record changes nothing.
///
/// Catches: a refusal left in the daemon's log, so that a turn shows staging for ever (and the
/// operator cannot tell what holds it), one that stops the order being sent (a refusal that passes
/// would never be retried), and one kept once the daemon took the order.
#[test]
fn a_refused_repair_order_is_shown_refused_until_the_daemon_takes_it() {
    let (world, order) = ordered_repair("mre-refused");
    let audited = world.audit().len();
    world.rig.clock.fetch_add(60, Ordering::SeqCst);
    let refused_at = now(&world);

    let again = tell(
        &world,
        "h1",
        said(None, Some(refusal(REPAIR, REPAIR_ORDER, DETAIL))),
    );
    assert_eq!(again.as_ref(), Some(&order), "the order is sent again");
    let words = format!("release_unreadable: {DETAIL}");
    let held = turn(&world);
    assert_eq!(
        (held.step, held.reason.as_str(), held.since_unix),
        (Step::Staging, words.as_str(), refused_at)
    );
    assert!(held.refused());
    assert!(cordoned(&world));
    let shown = get(&world, REPAIR).expect("the run").hosts;
    assert_eq!(shown, vec![host_proto(&held)]);
    assert_eq!(
        (shown[0].step, shown[0].reason.as_str()),
        (MaintenanceHostStep::Refused as i32, words.as_str())
    );
    let entries = world.audit_after(audited);
    assert_eq!(entries.len(), 1);
    assert_eq!(
        (
            entries[0].action.as_str(),
            entries[0].node_id.as_deref(),
            entries[0].reason.as_deref()
        ),
        (
            "maintenance_step",
            Some("h1"),
            Some(format!("run {REPAIR} refused").as_str())
        )
    );

    let before = kept(&world);
    let again = tell(
        &world,
        "h1",
        said(None, Some(refusal(REPAIR, REPAIR_ORDER, DETAIL))),
    );
    assert_eq!(again.as_ref(), Some(&order));
    assert_eq!(kept(&world), before, "the same refusal stores nothing");

    world.rig.clock.fetch_add(60, Ordering::SeqCst);
    tell(
        &world,
        "h1",
        said(None, Some(refusal(REPAIR, REPAIR_ORDER, "busy now"))),
    );
    let held = turn(&world);
    assert_eq!(
        (held.reason.as_str(), held.since_unix),
        ("release_unreadable: busy now", refused_at)
    );

    world.rig.clock.fetch_add(60, Ordering::SeqCst);
    let taken = tell(
        &world,
        "h1",
        said(Some((MaintenanceStep::Waiting, "")), None),
    );
    assert_eq!(
        maintain_id(taken.as_ref()),
        None,
        "the order's record is reported"
    );
    let held = turn(&world);
    assert_eq!(
        (held.step, held.reason.as_str(), held.since_unix),
        (Step::Staging, "", now(&world))
    );
    assert!(!held.refused());
    assert_eq!(
        get(&world, REPAIR).expect("the run").hosts[0].step,
        MaintenanceHostStep::Staging as i32
    );

    let before = kept(&world);
    tell(
        &world,
        "h1",
        said(
            Some((MaintenanceStep::Waiting, "")),
            Some(refusal(REPAIR, REPAIR_ORDER, DETAIL)),
        ),
    );
    assert_eq!(
        kept(&world),
        before,
        "the record is the daemon's word on the turn"
    );
}

/// Proves: a refusal is folded only into the staging turn of the order it names: a refusal of
/// another run, of an earlier order of the run, of a host the run does not hold, or of a turn
/// that has moved on (draining, by its record) changes nothing; and a refusal's words are cut to
/// the 256 bytes of a turn's reason at a character's boundary (a detail whose 256th byte falls
/// inside a two-byte character keeps the 255 bytes before it).
///
/// Catches: a stale refusal (of an order the daemon was sent before, or of another run) that marks
/// the turn refused, a turn taken back from draining by one, and a reason over the operator API's
/// bound.
#[test]
fn a_refusal_marks_only_the_staging_turn_of_its_order_within_the_reasons_bound() {
    let (world, _) = ordered_repair("mre-refused-scope");
    let stale = [
        refusal("run-1900000000-9", REPAIR_ORDER, DETAIL),
        refusal(REPAIR, "maintain-run-1900000000-2-2", DETAIL),
    ];
    for refused in stale {
        let before = kept(&world);
        tell(&world, "h1", said(None, Some(refused.clone())));
        assert_eq!(kept(&world), before, "{refused:?}");
    }
    let before = kept(&world);
    tell(
        &world,
        "h2",
        said(None, Some(refusal(REPAIR, REPAIR_ORDER, DETAIL))),
    );
    assert_eq!(kept(&world), before, "h2 is not in the repair run");

    let long = format!("{}é", "x".repeat(235));
    tell(
        &world,
        "h1",
        said(None, Some(refusal(REPAIR, REPAIR_ORDER, &long))),
    );
    let held = turn(&world);
    assert_eq!(
        held.reason,
        format!("release_unreadable: {}", "x".repeat(235))
    );
    assert_eq!(held.reason.len(), 255);

    tell(
        &world,
        "h1",
        said(Some((MaintenanceStep::Draining, "")), None),
    );
    assert_eq!(turn(&world).step, Step::Draining);
    let before = kept(&world);
    tell(
        &world,
        "h1",
        said(
            Some((MaintenanceStep::Draining, "")),
            Some(refusal(REPAIR, REPAIR_ORDER, DETAIL)),
        ),
    );
    assert_eq!(kept(&world), before);
}

/// Proves: `PutBack` with notes of a repair turn that has not drained (waiting, staging, or
/// staging and refused) ends it at once: done, since now, with the reason `put back before it
/// drained` and a put back queued under try 2; the answer is the turn ended; it is audited
/// `maintenance_put_back` with the notes followed by `run <id>`, and the notes are written to the
/// host's log; the host is no longer cordoned, and its next heartbeat is sent no `maintain`.
///
/// Catches: a repair turn whose daemon cannot take the order left cordoned for good (put back
/// refused `not_halted`, cancel and retry refused `repair_run`), and one ended without the
/// operator's notes in the audit and the host's log.
#[test]
fn a_repair_turn_that_never_drained_is_put_back_at_once() {
    for (label, step, reason, order_try) in [
        ("waiting", Step::Waiting, "", 0),
        ("staging", Step::Staging, "", 1),
        ("refused", Step::Staging, "release_unreadable: hello", 1),
    ] {
        let world = World::new(&format!("mre-put-back-{label}"));
        group_with(&world, GROUP, table(1, 0), &["h1"]);
        let mut run = repair_of("h1", step);
        reason.clone_into(&mut run.hosts[0].reason);
        run.hosts[0].order_try = order_try;
        seed_runs(&world, vec![run]);
        assert_eq!(cordoned(&world), step == Step::Staging, "{label}");
        world.rig.clock.fetch_add(60, Ordering::SeqCst);
        let audited = world.audit().len();

        let answered = put_back(&world).expect("taken");
        let held = turn(&world);
        assert_eq!(
            (
                held.step,
                held.reason.as_str(),
                held.since_unix,
                held.queued,
                held.order_try
            ),
            (Step::Done, NOT_DRAINED, now(&world), Some(Act::PutBack), 2),
            "{label}"
        );
        assert_eq!(answered.host, Some(host_proto(&held)), "{label}");
        let wanted = operator_entry(
            audited as u64 + 1,
            "maintenance_put_back",
            Some(GROUP),
            Some("h1"),
            &format!("{NOTES} run {REPAIR}"),
        );
        assert_eq!(world.audit_after(audited), vec![wanted], "{label}");
        let notes = world
            .coordinator()
            .host_records(&"h1".parse().expect("a host id"))
            .expect("read");
        assert_eq!(
            notes
                .iter()
                .map(|note| (note.message.as_str(), note.raw.clone()))
                .collect::<Vec<_>>(),
            vec![(NOTES, format!("put_back {REPAIR}"))],
            "{label}"
        );
        assert!(!cordoned(&world), "{label}");
        assert_eq!(
            maintain_id(tell(&world, "h1", said(None, None)).as_ref()),
            None,
            "{label}"
        );
        assert_eq!(
            turn(&world),
            held,
            "{label}: a silent daemon changes nothing"
        );
    }
}

/// Proves: a repair turn put back before it drained whose daemon took the order after all goes on
/// from the daemon's report: draining, cordoned again, the put back still queued; at the
/// heartbeat that reports it halted the host is sent the `PUT_BACK` of the one kind `repair` under
/// the put back's try; and the heartbeat that reports it done ends it, the put back no longer
/// queued and the host not cordoned.
///
/// Catches: a host drained by a repair the coordinator shows done (and orders packages to), and a
/// put back the operator gave that is never sent, which would leave the host halted for good.
#[test]
fn a_repair_put_back_before_it_drained_is_sent_once_its_daemon_halts() {
    let (world, _) = ordered_repair("mre-put-back-late");
    put_back(&world).expect("taken");
    assert_eq!(turn(&world).step, Step::Done);

    tell(
        &world,
        "h1",
        said(Some((MaintenanceStep::Draining, "")), None),
    );
    let held = turn(&world);
    assert_eq!(
        (held.step, held.queued, held.order_try),
        (Step::Draining, Some(Act::PutBack), 2)
    );
    assert!(cordoned(&world));

    match tell(
        &world,
        "h1",
        said(Some((MaintenanceStep::Halted, "held_for_repair")), None),
    ) {
        Some(Order::Maintain {
            maintain,
            order_id,
            order_try,
        }) => {
            assert_eq!((order_id.as_str(), order_try), (REPAIR_ORDER, 2));
            assert_eq!(maintain.action, agent::MaintainAction::PutBack);
            assert_eq!(maintain.kinds, vec![MaintenanceKind::Repair]);
        }
        other => panic!("not the put back: {other:?}"),
    }
    assert_eq!(turn(&world).step, Step::Halted);

    tell(&world, "h1", said(Some((MaintenanceStep::Done, "")), None));
    let held = turn(&world);
    assert_eq!((held.step, held.queued), (Step::Done, None));
    assert!(!cordoned(&world));
}

/// Proves: `PutBack` of a turn of a run that is not a repair, waiting or staging, is still
/// `not_halted` and changes nothing, refused by its daemon or not.
///
/// Catches: an operator's run whose turn an early put back marks done without its update.
#[test]
fn a_turn_of_another_run_that_has_not_halted_is_not_put_back() {
    let world = World::new("mre-put-back-other");
    group_with(&world, GROUP, table(1, 0), &["h1"]);
    for (step, reason) in [
        (Step::Waiting, ""),
        (Step::Staging, ""),
        (Step::Staging, "busy: another turn"),
    ] {
        let mut run = Run {
            kinds: vec![Kind::Linux],
            ..repair_of("h1", step)
        };
        reason.clone_into(&mut run.hosts[0].reason);
        crate::maintenance_calls_tests::edit_runs(&world, |held| *held = vec![run]);
        let before = kept(&world);
        assert_eq!(
            put_back(&world).expect_err("refused"),
            proto::MaintenanceRefusal::NotHalted,
            "{step:?} {reason:?}"
        );
        assert_eq!(kept(&world), before);
    }
}

/// Proves: a turn is refused only when it is staging with a reason; it is shown `refused` then,
/// and by its step's name otherwise (staging with no reason, halted with one). A repair turn put
/// back before it drained is done since then, with the reason `put back before it drained`, a
/// put back queued under the next try; a done turn with no act queued, or with a retry queued, is
/// not one.
///
/// Catches: a halted turn's reason read as a refusal, and an early put back that leaves the turn
/// in its step or queues no put back.
#[test]
fn a_staging_turn_with_a_reason_is_refused_and_an_early_put_back_ends_it() {
    let mut turn = host_at("host-a", "web", Step::Staging, 0, &[Kind::Repair]);
    assert!(!turn.refused());
    assert_eq!(turn.shown_step(), "staging");
    "invalid_order: kinds".clone_into(&mut turn.reason);
    assert!(turn.refused());
    assert_eq!(turn.shown_step(), "refused");
    turn.step = Step::Halted;
    assert!(!turn.refused());
    assert_eq!(turn.shown_step(), "halted");

    let mut early = host_at("host-a", "web", Step::Waiting, 0, &[Kind::Repair]);
    early.order_try = 1;
    early.put_back_undrained(70);
    assert_eq!(
        (
            early.step,
            early.since_unix,
            early.reason.as_str(),
            early.queued,
            early.order_try
        ),
        (
            Step::Done,
            70,
            "put back before it drained",
            Some(Act::PutBack),
            2
        )
    );
    assert!(early.put_back_before_drain());
    early.queued = Some(Act::Retry);
    assert!(!early.put_back_before_drain());
    early.queued = None;
    assert!(!early.put_back_before_drain());
    let mut halted = host_at("host-a", "web", Step::Halted, 0, &[Kind::Repair]);
    halted.queued = Some(Act::PutBack);
    assert!(!halted.put_back_before_drain());
}
