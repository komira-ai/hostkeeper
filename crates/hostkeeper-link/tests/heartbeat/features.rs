//! The features: what every heartbeat announces, and what the loop uses only while the last
//! reply advertised it.

use hostkeeper_hook::Phase;
use hostkeeper_link::testing::{FakeSink, World};
use hostkeeper_link::{
    ANNOUNCED, DeferredReport, FORCE_ROLLBACK, Feature, Features, Order, Outcome, Reason, Reply,
    ServiceFacts, Verb,
};

use crate::verdict;
use crate::{Rig, forced, recorded, reply, service, update, version};

fn only_service(rig: &Rig, beat: usize) -> ServiceFacts {
    rig.world.link.beats()[beat].services[0].clone()
}

/// Catches an announced list that is not the eleven names in their order (`install-v1`,
/// `abort-v1`, `clear-record-v1` and `target-v1` last, the features of the orders the loop now runs), a list the wire's reader
/// would drop for being too long, and a loop that uses a feature its last reply did not
/// advertise: with none advertised a deferral is reported as a failure before the commit point
/// with no deferral report, a halt generation is not kept and a forced order is not run; once
/// `deferred-v1` is advertised the deferral is reported as one; once it is no longer advertised
/// the old shape is back.
#[test]
fn features_announced_are_the_eleven_names_and_a_behaviour_needs_the_reply_to_advertise_it() {
    let names: Vec<&str> = ANNOUNCED.iter().map(|f| f.as_str()).collect();
    assert_eq!(
        names,
        [
            "deferred-v1",
            "halt-v1",
            "heartbeat-v2",
            "forced-v1",
            "order-v1",
            "verdict-acks-v1",
            "grpc-v1",
            "install-v1",
            "abort-v1",
            "clear-record-v1",
            "target-v1"
        ]
    );
    assert!(ANNOUNCED.len() <= hostkeeper_wire::wire::MAX_FEATURES);

    let world = World::with_orders(FakeSink::new(|order, _| {
        let mut result = verdict(
            order,
            Outcome::Deferred {
                retry_after_secs: 600,
            },
        );
        result.reason = Some(Reason::new("drain_bound").expect("a reason"));
        result
    }));
    let rig = Rig::with_world("features-advertised", world);
    rig.install(vec![recorded("x", "1.0")]);
    let mut heartbeater = rig.heartbeater();
    let order = update("o-1", 1, "x", "2.0");

    // Beat 0: the coordinator advertises nothing and orders an update, which is deferred.
    rig.world.link.answer(Ok(reply(Some(order.clone()), &[])));
    heartbeater.beat_once();
    assert!(rig.world.dispatch.run_next());
    // Beat 1: the old shapes. The reply holds a halt generation and a forced order.
    rig.world.link.answer(Ok(Reply {
        order: Some(forced("o-2", 1, "x", "2.0")),
        halt_generations: vec![(service("x"), 3)],
        ..Reply::default()
    }));
    heartbeater.beat_once();
    let old = only_service(&rig, 1);
    let shown = old.last_update.expect("the verdict");
    assert_eq!(shown.outcome, Outcome::Failed);
    assert_eq!(shown.phase, Some(Phase::BeforeCommit));
    assert_eq!(old.deferred, None);
    assert!(rig.world.halts.heard().is_empty());
    assert_eq!(rig.world.dispatch.pending(), 0);
    assert_eq!(rig.world.orders.orders(), [order]);

    // Beat 2's reply advertises `deferred-v1`: beat 3 reports the deferral as one.
    rig.world
        .link
        .answer(Ok(reply(None, &[Feature::DeferredV1])));
    heartbeater.beat_once();
    heartbeater.beat_once();
    let new = only_service(&rig, 3);
    assert_eq!(
        new.last_update.expect("the verdict").outcome,
        Outcome::Deferred {
            retry_after_secs: 600
        }
    );
    assert_eq!(
        new.deferred,
        Some(DeferredReport {
            target: version("2.0"),
            reason: Reason::new("drain_bound").expect("a reason"),
            retry_after_secs: 600,
        })
    );

    // Beat 3's reply advertises nothing again: beat 4 is in the old shape.
    heartbeater.beat_once();
    let again = only_service(&rig, 4);
    assert_eq!(again.deferred, None);
    assert_eq!(
        again.last_update.expect("the verdict").outcome,
        Outcome::Failed
    );
    for beat in rig.world.link.beats() {
        assert_eq!(beat.features, ANNOUNCED.to_vec());
    }
    assert_eq!(
        rig.world.log.lines(),
        [
            "order o-2 try 1 of x is not run: it is forced and the coordinator does not \
             advertise forced-v1"
        ]
    );
}

/// Catches a feature read from a name it does not have, or a name the daemon does not know
/// read as a feature.
#[test]
fn feature_names_read_back_and_an_unknown_name_is_no_feature() {
    for feature in ANNOUNCED {
        assert_eq!(Feature::parse(feature.as_str()), Some(feature));
    }
    assert_eq!(Feature::parse("deferred-v2"), None);
    assert_eq!(Feature::parse(""), None);
}

/// Catches a feature a daemon may announce that is not read from its name, or announced lists
/// that together are longer than the wire's reader keeps: the feature of a world that keeps
/// operator keys is not one of [`ANNOUNCED`], and with every optional feature the list still fits.
#[test]
fn the_optional_features_read_back_and_fit_the_wire_limit() {
    for feature in [
        Feature::RepositoriesV1,
        Feature::FactsV1,
        Feature::PrivateRepositoryV1,
        Feature::OperatorKeysV1,
        Feature::PrerequisitesV1,
    ] {
        assert_eq!(Feature::parse(feature.as_str()), Some(feature));
        assert!(!ANNOUNCED.contains(&feature));
    }
    assert!(ANNOUNCED.len() + 5 <= hostkeeper_wire::wire::MAX_FEATURES);
    let rig = Rig::with_world(
        "features-keeping-keys",
        World::default().keeping_operator_keys(),
    );
    rig.heartbeater().beat_once();
    let mut features = ANNOUNCED.to_vec();
    features.push(Feature::OperatorKeysV1);
    assert_eq!(rig.world.link.beats()[0].features, features);
}

/// Catches a halt shown to a coordinator that did not advertise `halt-v1` as a halt (kbf's
/// coordinator reads it as a plain failure), or hidden from one that did; and a phase other
/// than the halt changed.
#[test]
fn a_halt_is_shown_as_one_only_with_halt_v1() {
    let mut halted = verdict(&update("o-1", 1, "x", "2.0"), Outcome::Failed);
    halted.phase = Some(Phase::Halt);
    assert_eq!(halted.shaped(&Features::default()).phase, None);
    assert_eq!(
        halted.shaped(&Features::of(&[Feature::HaltV1])).phase,
        Some(Phase::Halt)
    );
    let mut failed = halted;
    failed.phase = Some(Phase::AfterCommit);
    assert_eq!(failed.shaped(&Features::default()), failed);
    let succeeded = verdict(&update("o-1", 1, "x", "2.0"), Outcome::Succeeded);
    assert_eq!(succeeded.shaped(&Features::default()), succeeded);
}

/// Catches `force-rollback-v1` named to a coordinator that did not advertise it (a coordinator of
/// a release before `ssh-v1` drops a list of more than 16 names whole, and a daemon with every
/// port names 16 already), or not named once one did (that coordinator then orders the host no
/// rollback): the first heartbeat names exactly [`ANNOUNCED`]; after a reply that advertises the
/// feature the next names [`ANNOUNCED`] and `force-rollback-v1`; after a reply that no longer
/// advertises it, [`ANNOUNCED`] again.
#[test]
fn force_rollback_v1_is_announced_only_after_a_reply_advertised_it() {
    let rig = Rig::new("features-force-rollback");
    let mut heartbeater = rig.heartbeater();
    rig.world
        .link
        .answer(Ok(reply(None, &[Feature::ForceRollbackV1])));
    heartbeater.beat_once();
    heartbeater.beat_once();
    heartbeater.beat_once();
    let mut with = ANNOUNCED.to_vec();
    with.push(FORCE_ROLLBACK);
    let sent: Vec<Vec<Feature>> = rig
        .world
        .link
        .beats()
        .into_iter()
        .map(|beat| beat.features)
        .collect();
    assert_eq!(sent, [ANNOUNCED.to_vec(), with, ANNOUNCED.to_vec()]);
    assert_eq!(Feature::parse("force-rollback-v1"), Some(FORCE_ROLLBACK));
    assert!(!ANNOUNCED.contains(&FORCE_ROLLBACK));
}

/// Catches a `force_rollback` the loop does not hand to the executor, or reports as a forced
/// order: the order of a reply goes to the executor as it came, and its verdict is reported in
/// the next heartbeat as an update's is, with its id, try and target, not forced.
#[test]
fn a_force_rollback_goes_to_the_executor_and_its_verdict_is_not_forced() {
    let rig = Rig::new("features-force-rollback-order");
    rig.install(vec![recorded("x", "2.0")]);
    let mut heartbeater = rig.heartbeater();
    let order = Order {
        verb: Verb::ForceRollback(
            update("o-1", 1, "x", "1.0")
                .target()
                .expect("a target")
                .clone(),
        ),
        ..update("o-1", 1, "x", "1.0")
    };
    rig.world
        .link
        .answer(Ok(reply(Some(order.clone()), &[Feature::ForceRollbackV1])));
    heartbeater.beat_once();
    assert!(rig.world.dispatch.run_next());
    heartbeater.beat_once();
    assert_eq!(rig.world.orders.orders(), std::slice::from_ref(&order));
    let shown = only_service(&rig, 1).last_update.expect("the verdict");
    assert_eq!(shown, verdict(&order, Outcome::Succeeded));
    assert!(!shown.forced);
}
