//! The `restart` order: one of the loop's orders, run one at a time and reported as theirs are,
//! but no update: its verdict names the version the service runs, its service is not reported
//! `updating` while it runs, a deferral neither holds it back nor is ended by it, and the feature
//! that announces it, `restart-v1`, is named only to a coordinator that advertised it.

use hostkeeper_link::testing::{FakeSink, START_UNIX, World};
use hostkeeper_link::{ANNOUNCED, Feature, Order, OrderResult, Outcome, RESTART, Reason, Verb};

use crate::{Rig, recorded, reply, restart, uninstall, version};

fn reason(text: &str) -> Option<Reason> {
    Some(Reason::new(text).expect("a reason"))
}

/// The answer of an executor that restarted the units: succeeded, `restarted`, naming the
/// version the loop gave.
fn restarted(order: &Order, target: &hostkeeper_config::names::Version) -> OrderResult {
    let mut result = hostkeeper_link::testing::verdict(order, target, Outcome::Succeeded);
    result.reason = reason("restarted");
    result
}

/// Proves a `restart` runs as an order of the loop on a worker, with the version the step
/// records list, that the heartbeat while it waits and the one after it lists the service with
/// nothing `updating`, and that its verdict is carried under its own id and try.
#[test]
fn a_restart_runs_as_an_order_and_its_service_is_never_updating() {
    let rig = Rig::with_world(
        "restart-verdict",
        World::with_orders(FakeSink::new(restarted)),
    );
    rig.install(vec![recorded("x", "1.3")]);
    let mut heartbeater = rig.heartbeater();
    let order = restart("restart-4", "x");
    rig.world.link.answer(Ok(reply(Some(order.clone()), &[])));
    heartbeater.beat_once();
    assert_eq!(rig.world.dispatch.pending(), 1);
    assert!(rig.world.orders.orders().is_empty());

    heartbeater.beat_once();
    let waiting = rig.world.link.beats()[1].services[0].clone();
    assert_eq!(waiting.updating, None);
    assert_eq!(waiting.last_update, None);

    assert!(rig.world.dispatch.run_next());
    assert_eq!(rig.world.orders.orders(), std::slice::from_ref(&order));
    assert_eq!(rig.world.orders.targets(), [version("1.3")]);
    heartbeater.beat_once();
    let reported = rig.world.link.beats()[2].services[0].clone();
    assert_eq!(reported.updating, None);
    assert_eq!(
        reported.last_update,
        Some(restarted(&order, &version("1.3")))
    );
    assert_eq!(rig.world.log.lines(), Vec::<String>::new());
}

/// Proves a deferral of the version the service runs neither holds a `restart` back nor is ended
/// by its verdict: with an uninstall of `x` deferred, a `restart` of `x` still runs at once, and
/// the uninstall sent again is still held back until the deferral's retry time.
#[test]
fn a_deferral_neither_holds_back_a_restart_nor_is_ended_by_its_verdict() {
    let world = World::with_orders(FakeSink::new(|order, target| match order.verb {
        Verb::Restart(_) => restarted(order, target),
        _ => {
            let deferred = Outcome::Deferred {
                retry_after_secs: 600,
            };
            let mut result = hostkeeper_link::testing::verdict(order, target, deferred);
            result.reason = reason("drain_bound");
            result
        }
    }));
    let rig = Rig::with_world("restart-deferral", world);
    rig.install(vec![recorded("x", "1.0")]);
    let mut heartbeater = rig.heartbeater();
    let first = uninstall("u-1", 1, "x");
    let again = restart("restart-2", "x");
    let deferred = [Feature::DeferredV1];
    rig.world
        .link
        .answer(Ok(reply(Some(first.clone()), &deferred)));
    heartbeater.beat_once();
    assert!(rig.world.dispatch.run_next());

    rig.world
        .link
        .answer(Ok(reply(Some(again.clone()), &deferred)));
    heartbeater.beat_once();
    assert!(rig.world.dispatch.run_next());
    assert_eq!(rig.world.orders.orders(), [first, again]);

    rig.world
        .link
        .answer(Ok(reply(Some(uninstall("u-1", 2, "x")), &deferred)));
    heartbeater.beat_once();
    assert_eq!(rig.world.dispatch.pending(), 0);
    assert_eq!(
        rig.world.log.lines(),
        [format!(
            "order u-1 try 2 of x is not run: deferred until unix second {}",
            START_UNIX + 600
        )]
    );
}

/// Proves `restart-v1` is named only once the coordinator's last reply advertised it, after the
/// features every heartbeat announces, and never in [`ANNOUNCED`]: a coordinator of a release
/// before it reads at most 16 names and drops a longer list whole, which a daemon with every
/// port already fills.
#[test]
fn restart_v1_is_announced_only_once_the_coordinator_advertised_it() {
    let rig = Rig::new("restart-feature");
    let mut heartbeater = rig.heartbeater();
    rig.world
        .link
        .answer(Ok(reply(None, &[Feature::RestartV1])));
    rig.world.link.answer(Ok(reply(None, &[])));
    for _ in 0..3 {
        heartbeater.beat_once();
    }
    let beats = rig.world.link.beats();
    let mut with = ANNOUNCED.to_vec();
    with.push(RESTART);
    assert_eq!(beats[0].features, ANNOUNCED.to_vec());
    assert_eq!(beats[1].features, with);
    assert_eq!(beats[2].features, ANNOUNCED.to_vec());
    assert!(!ANNOUNCED.contains(&Feature::RestartV1));
    assert_eq!(Feature::parse("restart-v1"), Some(Feature::RestartV1));
    assert_eq!(Feature::RestartV1.as_str(), "restart-v1");
}
