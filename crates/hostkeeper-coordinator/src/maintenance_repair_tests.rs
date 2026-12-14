//! A host cordoned for repair at its heartbeats (docs/design/host-health-alerts.md, section 6):
//! its repair turn starts past the batch, the order of hosts and the serving count, once its
//! daemon lists `repair` on demand and runs no package update, holds no batch place, and goes
//! before its turns of other runs, which wait for its put back; and the gate orders it no package,
//! an update or an uninstall, from the order of its turn until it is put back. The repair runs are
//! seeded in the store as the coordinator's cordon leaves them.

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::agent::v1::{MaintenanceKind, MaintenanceStep};
use hostkeeper_wire::wire::{Heartbeat, ServiceReply};

use crate::converge::{Convergence, State};
use crate::decide::{Gate, Why};
use crate::decide_maintenance::tests::{
    ORDER, RUN, at_step, beat, group_with, maintain_id, steps, table, tell,
};
use crate::group_decision_support::{Farm, policy, stages};
use crate::host_groups_support::{SELF, UNIX, World};
use crate::maintenance::{kept_of, text_of};
use crate::maintenance_calls_tests::{
    GROUP, LINUX, cancel, edit_runs, host_at, kept, run_of, seed_runs,
};
use crate::maintenance_runs::{Kind, Run, Step};
use crate::marks_support::{runs, update};
use crate::orders::Order;
use crate::testutil::version;

/// The id of the repair run of the tests: scheduled after [`RUN`].
const REPAIR: &str = "run-1900000000-2";

/// The order id of [`REPAIR`]'s `maintain`.
const REPAIR_ORDER: &str = "maintain-run-1900000000-2";

/// What the gate tells a host cordoned for repair of a package it is behind on.
const CORDONED: Option<Why> = Some(Why::Gate(Gate::CordonedForRepair));

/// The policy of a plan of one stage of every host in which two hosts may update at once.
fn wide() -> hostkeeper_proto::hostkeeper::operator::v1::RolloutPolicy {
    policy(|p| {
        p.stages = stages(&[100]);
        p.max_updating = Some(2);
    })
}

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
        ..run_of(
            REPAIR,
            vec![host_at(host, GROUP, step, UNIX, &[Kind::Repair])],
        )
    }
}

/// The run [`RUN`] of [`GROUP`] of the kind `linux`, with `turns` at their steps and `batch`.
fn linux_run(turns: &[(&str, Step)], batch: Option<u32>) -> Run {
    let hosts = turns
        .iter()
        .map(|(host, step)| host_at(host, GROUP, *step, 0, &[Kind::Linux]))
        .collect();
    Run {
        batch,
        ..run_of(RUN, hosts)
    }
}

/// `beat` of a daemon that announces `host-health-v1` too, as every daemon that knows the kind
/// `repair` does, and some that do not.
fn healthy(mut beat: Heartbeat) -> Heartbeat {
    beat.agent_features
        .push(crate::host_health::FEATURE.to_owned());
    beat
}

/// [`healthy`] of a daemon whose report lists `repair` on demand: one that knows the kind.
fn repairing(beat: Heartbeat) -> Heartbeat {
    let mut said = healthy(beat);
    let mut report = kept_of(&said).expect("a kept report").report().clone();
    report.on_demand = vec![MaintenanceKind::Repair as i32];
    said.maintenance = Some(text_of(&report));
    said
}

/// The step of `host`'s turn of [`REPAIR`].
fn repair_step(world: &World) -> Step {
    world
        .ops()
        .maintenance_runs
        .iter()
        .find(|run| run.id == REPAIR)
        .expect("the repair run")
        .hosts[0]
        .step
}

/// Proves: a host waiting in a repair run is not started while its daemon's report does not list
/// `repair` on demand, though the daemon announces `host-health-v1` (a daemon from before the kind
/// does); once it lists it, it is sent the repair's `maintain` (try 1, `RUN`, the one kind
/// `repair`, no drain deadline) although the group's one batch place is taken by another host's
/// turn and its serving count would not let a host go, and its turn is staging.
///
/// Catches: a broken host kept in service by its group's batch or serving count, and an older
/// daemon sent a kind it does not know, which it refuses `invalid_order` at every heartbeat.
#[test]
fn a_repair_turn_starts_past_the_batch_and_serving_count_once_its_daemon_lists_repair() {
    let world = World::new("mr-start");
    group_with(&world, GROUP, table(1, 2), &["h1", "h2"]);
    seed_runs(
        &world,
        vec![
            linux_run(&[("h2", Step::Draining)], None),
            repair_of("h1", Step::Waiting),
        ],
    );

    for older in [beat(LINUX, None), healthy(beat(LINUX, None))] {
        assert_eq!(maintain_id(tell(&world, "h1", older).as_ref()), None);
        assert_eq!(repair_step(&world), Step::Waiting);
    }

    match tell(&world, "h1", repairing(beat(LINUX, None))) {
        Some(Order::Maintain {
            maintain,
            order_id,
            order_try,
        }) => {
            assert_eq!((order_id.as_str(), order_try), (REPAIR_ORDER, 1));
            assert_eq!(maintain.run_id, REPAIR);
            assert_eq!(maintain.action, agent::MaintainAction::Run);
            assert_eq!(maintain.kinds, vec![MaintenanceKind::Repair]);
            assert_eq!(maintain.drain_deadline_secs, None);
        }
        other => panic!("not the repair's maintain: {other:?}"),
    }
    assert_eq!(repair_step(&world), Step::Staging);
}

/// Proves: a repair turn waits while its host runs an update of a package its group lists (one
/// that began before the cordon: a cordoned host is ordered none), and starts at the heartbeat
/// that reports the update over.
///
/// Catches: a host drained in the middle of a package update (two things at once on a host).
#[test]
fn a_repair_turn_waits_for_a_package_update_running_on_its_host() {
    let farm = Farm::new("mr-busy");
    farm.group(GROUP, &["web"], Some(policy(|p| p.stages = stages(&[100]))));
    farm.host("a1", GROUP);
    edit_runs(&farm.world, |held| {
        held.push(repair_of("a1", Step::Waiting))
    });
    let beat_listing = |web| {
        let mut said = repairing(beat(LINUX, None));
        said.services = Some(vec![runs(SELF, "1.0"), web]);
        said
    };

    let mut updating = runs("web", "1.0");
    updating.updating = Some(version("2.0"));
    let busy = tell(&farm.world, "a1", beat_listing(updating));
    assert_eq!(maintain_id(busy.as_ref()), None);
    assert_eq!(repair_step(&farm.world), Step::Waiting);

    let order = tell(&farm.world, "a1", beat_listing(runs("web", "2.0")));
    assert_eq!(maintain_id(order.as_ref()), Some(REPAIR_ORDER));
}

/// Proves: a host held halted for repair takes no batch place of its group, and its waiting turn
/// of another run is not offered ahead of the group's other hosts: with a batch of one, the
/// group's other host is started in that run, and the cordoned host stays waiting in it and is
/// sent nothing.
///
/// Catches: a host out for repair, for days, that holds its group's maintenance back (its batch
/// place taken, or the first place in the order of hosts taken by a host that cannot start).
#[test]
fn a_cordoned_host_holds_no_place_of_its_groups_other_runs() {
    let world = World::new("mr-places");
    group_with(&world, GROUP, table(1, 0), &["h1", "h2"]);
    seed_runs(
        &world,
        vec![
            linux_run(&[("h1", Step::Waiting), ("h2", Step::Waiting)], Some(1)),
            repair_of("h1", Step::Halted),
        ],
    );

    assert_eq!(
        maintain_id(tell(&world, "h1", repairing(beat(LINUX, None))).as_ref()),
        None
    );
    assert_eq!(
        maintain_id(tell(&world, "h2", beat(LINUX, None)).as_ref()),
        Some(ORDER)
    );
    assert_eq!(
        steps(&world),
        vec![
            ("h1".to_owned(), Step::Waiting),
            ("h2".to_owned(), Step::Staging)
        ]
    );
    assert_eq!(repair_step(&world), Step::Halted);
}

/// Proves: a host waiting in another run and in a repair run is offered the repair first, though
/// the other run was stored first.
///
/// Catches: a broken host updated and rebooted by an operator's run before it is drained for
/// repair.
#[test]
fn a_host_waiting_in_two_runs_is_offered_its_repair_first() {
    let world = World::new("mr-first");
    group_with(&world, GROUP, table(1, 0), &["h1"]);
    seed_runs(
        &world,
        vec![
            linux_run(&[("h1", Step::Waiting)], None),
            repair_of("h1", Step::Waiting),
        ],
    );

    let order = tell(&world, "h1", repairing(beat(LINUX, None)));
    assert_eq!(maintain_id(order.as_ref()), Some(REPAIR_ORDER));
    assert_eq!(steps(&world), vec![("h1".to_owned(), Step::Waiting)]);
}

/// Proves: a host in its turn of another run when the cordon came finishes that turn first: it
/// is sent no repair while it drains, and is sent the repair at the heartbeat that reports that
/// turn done.
///
/// Catches: two turns of one host at once (a repair drain sent to a host rebooting for an
/// update).
#[test]
fn a_host_in_another_runs_turn_finishes_it_before_its_repair() {
    let world = World::new("mr-after");
    group_with(&world, GROUP, table(1, 0), &["h1"]);
    seed_runs(
        &world,
        vec![
            linux_run(&[("h1", Step::Draining)], None),
            repair_of("h1", Step::Waiting),
        ],
    );

    let draining = tell(&world, "h1", repairing(at_step(MaintenanceStep::Draining)));
    assert_eq!(maintain_id(draining.as_ref()), None);
    assert_eq!(repair_step(&world), Step::Waiting);

    let done = tell(&world, "h1", repairing(at_step(MaintenanceStep::Done)));
    assert_eq!(maintain_id(done.as_ref()), Some(REPAIR_ORDER));
}

/// A farm with the group [`GROUP`] listing `packages` in a plan of one stage of every host that
/// lets both hosts update at once, its hosts a1 and a2 heard running each at 1.0, and a1 cordoned
/// in a repair run at `step`.
fn cordoned_farm(name: &str, packages: &[&str], step: Step) -> Farm {
    let farm = Farm::new(name);
    farm.group(GROUP, packages, Some(wide()));
    let running: Vec<(&str, &str)> = packages.iter().map(|package| (*package, "1.0")).collect();
    for host in ["a1", "a2"] {
        farm.host(host, GROUP);
        assert_eq!(farm.tell(host, &running), ServiceReply::Nothing);
    }
    edit_runs(&farm.world, |held| held.push(repair_of("a1", step)));
    farm
}

/// Proves: a host cordoned for repair, its turn ordered (staging, staging and refused by its
/// daemon, or held halted), is told `cordoned_for_repair` of an update and is ordered nothing,
/// while the other host of its group is ordered the update; once its turn is done (put back), it
/// is ordered the update.
///
/// Catches: a package rolled out to a host taken out of service for bad hardware, and a host never
/// ordered again once it was put back.
#[test]
fn a_cordoned_host_is_ordered_no_update_until_put_back() {
    let farm = cordoned_farm("mr-gate-update", &["web"], Step::Staging);
    farm.want(GROUP, "web", "2.0");

    assert_eq!(farm.why("a1", "web"), CORDONED);
    assert_eq!(farm.tell("a1", &[("web", "1.0")]), ServiceReply::Nothing);
    assert_eq!(farm.tell("a2", &[("web", "1.0")]), update("web", "2.0"));

    edit_runs(&farm.world, |held| {
        "invalid_order: the order's maintain.kinds".clone_into(&mut held[0].hosts[0].reason);
    });
    assert_eq!(farm.why("a1", "web"), CORDONED);
    assert_eq!(farm.tell("a1", &[("web", "1.0")]), ServiceReply::Nothing);

    edit_runs(&farm.world, |held| {
        held[0].hosts[0].step = Step::Halted;
        "held_for_repair".clone_into(&mut held[0].hosts[0].reason);
    });
    assert_eq!(farm.why("a1", "web"), CORDONED);
    assert_eq!(farm.tell("a1", &[("web", "1.0")]), ServiceReply::Nothing);

    edit_runs(&farm.world, |held| held[0].hosts[0].step = Step::Done);
    assert_eq!(farm.why("a1", "web"), None);
    assert_eq!(farm.tell("a1", &[("web", "1.0")]), update("web", "2.0"));
}

/// Proves: a host whose repair turn still waits (its daemon does not list `repair`, or it has not
/// beaten since the cordon) is not cordoned: it is ordered the update its group wants, its own
/// hostkeeper's among them, while the turn waits and is offered no other run's turn.
///
/// Catches: a host whose daemon cannot take the repair, held from the update that would teach it
/// the kind: a cordon no one can end.
#[test]
fn a_waiting_repair_turn_cordons_nothing() {
    let farm = cordoned_farm("mr-gate-waiting", &["web"], Step::Waiting);
    farm.want(GROUP, "web", "2.0");

    assert_eq!(farm.why("a1", "web"), None);
    assert_eq!(farm.tell("a1", &[("web", "1.0")]), update("web", "2.0"));
    assert_eq!(repair_step(&farm.world), Step::Waiting);
}

/// Proves: an uninstall of a package the group took out is not ordered to a host cordoned for
/// repair (it is told `cordoned_for_repair`), and is ordered to the other host.
///
/// Catches: a package taken off a host out for repair.
#[test]
fn a_cordoned_host_is_ordered_no_uninstall() {
    let farm = cordoned_farm("mr-gate-uninstall", &["cfg"], Step::Halted);
    farm.world
        .put_with(GROUP, &[SELF], Some(wide()), Some(1))
        .expect("put");

    assert_eq!(farm.why("a1", "cfg"), CORDONED);
    assert_eq!(farm.order("a1", &[("cfg", "1.0")]), None);
    assert!(matches!(
        farm.order("a2", &[("cfg", "1.0")]),
        Some(Order::Uninstall { service, .. }) if service == "cfg"
    ));
}

/// The convergence of `web` in [`GROUP`] now, as `Releases.Converge` and a wait read it.
fn web_convergence(farm: &Farm) -> Convergence {
    farm.world
        .coordinator()
        .convergence_in(GROUP, "web")
        .expect("a convergence")
}

/// Each role of `convergence` with its hosts at the desired version and its hosts down.
fn at_desired_and_down(convergence: &Convergence) -> Vec<(&str, usize, usize)> {
    convergence
        .roles
        .iter()
        .map(|counts| (counts.role.as_str(), counts.at_desired, counts.down))
        .collect()
}

/// Proves: a host cordoned for repair, its turn ordered (staging) or held halted, is in no count of its
/// group's convergence of a package: with the group's other host on the desired version, the
/// package is converged in the group, the counts are the other host's alone, and the convergence
/// names the cordoned host in repair.
///
/// Catches: every release of a package of the group ending red at its wait's deadline while one of
/// the group's hosts waits for a hands-on repair, the cordoned host counted as behind.
#[test]
fn a_cordoned_host_holds_no_convergence_of_its_group() {
    for (name, step) in [
        ("mr-converge-staging", Step::Staging),
        ("mr-converge-halted", Step::Halted),
    ] {
        let farm = cordoned_farm(name, &["web"], step);
        farm.want(GROUP, "web", "2.0");
        farm.tell("a2", &[("web", "2.0")]);

        let read = web_convergence(&farm);
        assert_eq!(read.state, State::Converged, "{step:?}");
        assert_eq!(at_desired_and_down(&read), [(GROUP, 1, 0)], "{step:?}");
        assert_eq!(read.in_repair, ["a1"], "{step:?}");
    }
}

/// Proves: a host whose repair turn still waits (it has not been ordered) is not cordoned, so its
/// group's convergence counts it as any other host and names no host in repair: behind, it keeps
/// the package in progress, while the turn still waits.
///
/// Catches: a host still ordered updates left out of the counts, so a release reads converged
/// while the host is behind.
#[test]
fn a_waiting_repair_turn_is_counted_in_its_groups_convergence() {
    let farm = cordoned_farm("mr-converge-waiting", &["web"], Step::Waiting);
    farm.want(GROUP, "web", "2.0");
    farm.tell("a2", &[("web", "2.0")]);

    let read = web_convergence(&farm);
    assert_eq!(read.state, State::InProgress);
    assert!(read.in_repair.is_empty());
    assert_eq!(repair_step(&farm.world), Step::Waiting);
}

/// Proves: a host put back (its repair turn done) is counted again at once: behind, it keeps its
/// group's package in progress and is ordered the desired version at its next heartbeat; once it
/// runs the version, the package is converged with both hosts counted, and none is in repair.
///
/// Catches: a put-back host still left out of the counts, so the release reads converged while the
/// host is behind, and a put-back host never ordered the version.
#[test]
fn a_host_put_back_counts_again_until_it_runs_the_version() {
    let farm = cordoned_farm("mr-converge-put-back", &["web"], Step::Halted);
    farm.want(GROUP, "web", "2.0");
    farm.tell("a2", &[("web", "2.0")]);
    assert_eq!(web_convergence(&farm).state, State::Converged);

    edit_runs(&farm.world, |held| held[0].hosts[0].step = Step::Done);
    let behind = web_convergence(&farm);
    assert_eq!(behind.state, State::InProgress);
    assert!(behind.in_repair.is_empty());
    assert_eq!(farm.tell("a1", &[("web", "1.0")]), update("web", "2.0"));

    farm.tell("a1", &[("web", "2.0")]);
    let done = web_convergence(&farm);
    assert_eq!(done.state, State::Converged);
    assert_eq!(at_desired_and_down(&done), [(GROUP, 2, 0)]);
}

/// Proves: a group every host of which is cordoned for repair counts no host and its package is
/// not converged, though each host runs the desired version: in progress, no role counted, both
/// hosts named in repair.
///
/// Catches: a group with every host out for repair read as a group with no hosts, which is
/// converged.
#[test]
fn a_group_whose_every_host_is_cordoned_is_never_converged() {
    let farm = cordoned_farm("mr-converge-all", &["web"], Step::Staging);
    edit_runs(&farm.world, |held| {
        held[0].host_ids.push("a2".to_owned());
        held[0]
            .hosts
            .push(host_at("a2", GROUP, Step::Staging, UNIX, &[Kind::Repair]));
    });
    farm.want(GROUP, "web", "2.0");
    farm.tell("a1", &[("web", "2.0")]);
    farm.tell("a2", &[("web", "2.0")]);

    let read = web_convergence(&farm);
    assert_eq!(read.state, State::InProgress);
    assert!(read.roles.is_empty());
    assert_eq!(read.in_repair, ["a1", "a2"]);
}

/// Proves: a host cordoned for repair that has not installed a package of its group (missing) is
/// in no count either: the package converges on the other host, the convergence names the host in
/// repair and counts it missing nowhere, and the wait does not list it; once it is put back, it is
/// missing again and the package is in progress.
///
/// Catches: a host out for repair that holds a package it never ran from converging, unnamed.
#[test]
fn a_cordoned_host_missing_a_package_holds_no_convergence() {
    let farm = Farm::new("mr-converge-missing");
    farm.group(GROUP, &["web"], Some(wide()));
    for host in ["a1", "a2"] {
        farm.host(host, GROUP);
    }
    // a1 runs only hostkeeper, from a daemon that takes installs: missing `web`.
    farm.order("a1", &[]);
    farm.tell("a2", &[("web", "1.0")]);
    edit_runs(&farm.world, |held| {
        held.push(repair_of("a1", Step::Staging))
    });
    farm.want(GROUP, "web", "2.0");
    farm.tell("a2", &[("web", "2.0")]);

    let read = web_convergence(&farm);
    assert_eq!(read.state, State::Converged);
    assert_eq!(read.in_repair, ["a1"]);
    assert_eq!(read.hosts.map_or(0, |hosts| hosts.missing), 0);
    let not_yet = farm.world.coordinator().not_yet("web", GROUP, "2.0");
    assert!(not_yet.hosts.is_empty(), "{:?}", not_yet.hosts);

    edit_runs(&farm.world, |held| held[0].hosts[0].step = Step::Done);
    let back = web_convergence(&farm);
    assert_eq!(back.state, State::InProgress);
    assert!(back.in_repair.is_empty());
    assert_eq!(back.hosts.map_or(0, |hosts| hosts.missing), 1);
}

/// Proves: a wait's listing of what it still waits on leaves out a host cordoned for repair, as
/// the convergence does, and lists it again once it is put back.
///
/// Catches: a wait that ends not converged naming, as the host it waits on, one that no version is
/// ordered to until a person puts it back.
#[test]
fn a_wait_does_not_list_a_cordoned_host() {
    let farm = cordoned_farm("mr-converge-not-yet", &["web"], Step::Staging);
    farm.want(GROUP, "web", "2.0");
    let listed = |farm: &Farm| -> Vec<String> {
        let not_yet = farm.world.coordinator().not_yet("web", GROUP, "2.0");
        not_yet.hosts.into_iter().map(|host| host.node_id).collect()
    };
    assert_eq!(listed(&farm), ["a2"]);

    edit_runs(&farm.world, |held| held[0].hosts[0].step = Step::Done);
    assert_eq!(listed(&farm), ["a1", "a2"]);
}

/// Proves: `Cancel` of a repair run is refused `repair_run` and changes nothing, waiting or held:
/// the host stays cordoned until it is put back.
///
/// Catches: a cordon an operator lifts by cancelling the run, which leaves the host's drained
/// services stopped with no notes of what was done.
#[test]
fn a_repair_run_is_not_cancelled() {
    let world = World::new("mr-cancel");
    group_with(&world, GROUP, table(1, 0), &["h1"]);
    for step in [Step::Waiting, Step::Halted] {
        edit_runs(&world, |held| *held = vec![repair_of("h1", step)]);
        let before = kept(&world);
        assert_eq!(
            cancel(&world, REPAIR, "not needed").expect_err("refused"),
            hostkeeper_proto::hostkeeper::operator::v1::MaintenanceRefusal::RepairRun,
            "{step:?}"
        );
        assert_eq!(kept(&world), before);
    }
}
