//! What the coordinator does about a host that stops heartbeating in the middle of an update.
//!
//! The host's last word is an update running (or an update it was ordered and never reported):
//! while that word is less than `SILENT_UPDATE_AFTER` (3600 s) old on the coordinator's clock it
//! holds the farm's one live rollout and the update slot of its own service, so another package
//! waits `rollout_elsewhere` and another host of the same package waits `no_slot`; from the bound
//! on it holds neither, the other host is ordered, and `Alerts.List` names the host
//! (`silent_while_updating`). An order the host never reported is held past the 120 s an order
//! ages in (`ORDER_AGE`) while the host is silent, and to the same bound.
//!
//! The hosts are stand-ins that heartbeat over mutual TLS; the operator reads the gate reasons
//! and the alerts through the generated clients. The coordinator decides by its own clock, set by
//! the test (enrollment alone dates certificates by the system clock): a host that "keeps
//! beating" beats at each step the test sets the clock to.

use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use crate::support::{
    Api, Coordinator, DOWN_AFTER, Group, Host, LATER, ORDER_AGE, Runs, SILENT_UPDATE_AFTER, Said,
    Spec, said, service_release,
};

/// The package the silent host updates in the two-package scenarios.
const ALPHA: &str = "alpha";

/// The package the other host asks for in the two-package scenarios.
const BETA: &str = "beta";

/// The one package of the single-package scenario.
const POOL_PACKAGE: &str = "svc";

/// The version every host runs.
const RUNNING: &str = "1.0";

/// The version the packages are set to.
const TARGET: &str = "2.0";

/// What `Releases.Status` says of a package that waits for the farm's live rollout.
const ELSEWHERE: proto::GateReason = proto::GateReason::RolloutElsewhere;

/// What `Releases.Status` says of a host whose package has no update slot free.
const NO_SLOT: proto::GateReason = proto::GateReason::NoSlot;

/// The second of the coordinator's clock at which the silent host last says it updates.
const LAST: u64 = LATER + 10;

/// How far apart the live host's heartbeats are set on the clock: inside the 45 s a host may be
/// silent before it is called down.
const STEP: u64 = DOWN_AFTER - 5;

/// The host the alert names, the package and the version, as `Alerts.List` gives them.
type Named<'a> = (&'a str, &'a str, &'a str);

/// A coordinator with two stand-in hosts, `h1` ordered `own` at [`LATER`] and `h2` asking for
/// `other`.
struct Rig {
    c: Coordinator,
    op: Api,
    h1: Host,
    h2: Host,
    /// The package `h1` is ordered the update of.
    own: &'static str,
    /// The package `h2` runs behind its desired version.
    other: &'static str,
}

impl Rig {
    /// `--live-rollouts 1`; `h1` in the group `grp-a` listing `alpha`, `h2` in `grp-b` listing
    /// `beta`. `alpha` is set first and `h1`'s first heartbeat is answered with its update; then
    /// `beta` is set. Nothing has `h2` heartbeated yet.
    async fn place(name: &str) -> Rig {
        let c = Coordinator::start(name, Spec::default().live_rollouts(1)).await;
        c.put_group(Group::new("grp-a", &[ALPHA])).await;
        c.put_group(Group::new("grp-b", &[BETA])).await;
        let h1 = c.enroll_linux("h1", "grp-a").await;
        let h2 = c.enroll_linux("h2", "grp-b").await;
        let op = c.operator();
        c.at(LATER);
        op.deploy(ALPHA, TARGET, service_release(ALPHA, 'a'), "grp-a")
            .await;
        let rig = Rig {
            c,
            op,
            h1,
            h2,
            own: ALPHA,
            other: BETA,
        };
        rig.h1_is_ordered().await;
        rig.c.at(LATER + 1);
        rig.op
            .deploy(BETA, TARGET, service_release(BETA, 'b'), "grp-b")
            .await;
        rig
    }

    /// `--live-rollouts 1`; `h1` and `h2` in the group `pool` listing `svc`, which lets one host
    /// update it at a time (`max_updating 1`). `svc` is set and `h1`'s first heartbeat is
    /// answered with its update. Nothing has `h2` heartbeated yet.
    async fn pool(name: &str) -> Rig {
        let c = Coordinator::start(name, Spec::default().live_rollouts(1)).await;
        c.put_group(Group::new("pool", &[POOL_PACKAGE]).max_updating(1))
            .await;
        let h1 = c.enroll_linux("h1", "pool").await;
        let h2 = c.enroll_linux("h2", "pool").await;
        let op = c.operator();
        c.at(LATER);
        op.deploy(
            POOL_PACKAGE,
            TARGET,
            service_release(POOL_PACKAGE, 'a'),
            "pool",
        )
        .await;
        let rig = Rig {
            c,
            op,
            h1,
            h2,
            own: POOL_PACKAGE,
            other: POOL_PACKAGE,
        };
        rig.h1_is_ordered().await;
        rig
    }

    /// `h1`, running `own` at the old version, heartbeats at [`LATER`] and is ordered the update.
    async fn h1_is_ordered(&self) {
        let reply = self.h1_beats(LATER, Runs::new(self.own, RUNNING)).await;
        assert_eq!(
            reply,
            Some(("update", self.own.to_owned(), TARGET.to_owned())),
            "what h1 was told by its first heartbeat, at {LATER} s"
        );
    }

    /// What `h1`'s `own` entry says when it says it is updating.
    fn updating(&self) -> Runs {
        Runs::new(self.own, RUNNING).updating(TARGET)
    }

    /// `h1` heartbeats at `at` seconds saying `runs` of `own`; the order it is answered with.
    async fn h1_beats(&self, at: u64, runs: Runs) -> Option<Said> {
        self.c.at(at);
        let daemon = self.h1.daemon().running(runs);
        said(&self.h1.report(&self.c, &daemon).await)
    }

    /// `h2` heartbeats at `at` seconds running `other` at the old version; the order it is
    /// answered with.
    async fn h2_beats(&self, at: u64) -> Option<Said> {
        self.c.at(at);
        let daemon = self.h2.daemon().running(Runs::new(self.other, RUNNING));
        said(&self.h2.report(&self.c, &daemon).await)
    }

    /// `h2` heartbeats every [`STEP`] seconds after `from` and before `until` and is ordered
    /// nothing at any of them.
    async fn h2_beats_until(&self, from: u64, until: u64) {
        let mut at = from + STEP;
        while at < until {
            assert_eq!(
                self.h2_beats(at).await,
                None,
                "h2 was ordered at {at} s, while h1's update still holds the place"
            );
            at += STEP;
        }
    }

    /// `h2` heartbeats at `at` seconds and is ordered nothing, and the operator is told `why`.
    async fn h2_held(&self, at: u64, why: proto::GateReason) {
        assert_eq!(
            self.h2_beats(at).await,
            None,
            "h2 was ordered at {at} s, while h1's update still holds the place"
        );
        assert_eq!(
            self.op.reason(self.other, "h2").await,
            why,
            "the gate reason Releases.Status gives h2 for {} at {at} s",
            self.other
        );
    }

    /// `h2` heartbeats at `at` seconds and is ordered the update of `other`.
    async fn h2_ordered(&self, at: u64) {
        assert_eq!(
            self.h2_beats(at).await,
            Some(("update", self.other.to_owned(), TARGET.to_owned())),
            "what h2 was told at {at} s"
        );
    }

    /// The `silent_while_updating` alerts `Alerts.List` gives at the coordinator's clock.
    async fn silent_alerts(&self) -> Vec<proto::Alert> {
        self.op
            .alerts()
            .await
            .into_iter()
            .filter(|alert| alert.kind() == proto::AlertKind::SilentWhileUpdating)
            .collect()
    }
}

/// The host, package and version each of `alerts` names.
fn named(alerts: &[proto::Alert]) -> Vec<Named<'_>> {
    alerts
        .iter()
        .map(|a| (a.host_id.as_str(), a.service.as_str(), a.version.as_str()))
        .collect()
}

/// Proves: `h1`, ordered an update of `alpha`, says it is updating and is not heard again; `h2`,
/// which runs `beta` behind its desired version, heartbeats every 40 s of the coordinator's
/// clock and is ordered nothing, and `Releases.Status` gives it `rollout_elsewhere`, up to one
/// second before `h1` has been silent for 3600 s, when `Alerts.List` names no host; at 3600 s
/// `h2` is ordered the update of `beta`, and `Alerts.List` names `h1`, `alpha` and `2.0` as
/// `silent_while_updating`, critical, with the 3600 s in the message.
///
/// Catches: a host's last word of an update that holds the farm's one live rollout for ever, so
/// every other package waits behind a dead host and the release that fixes it with them; a bound
/// off by a second either way; and a place freed with no alert to tell an operator.
#[tokio::test]
async fn a_host_silent_mid_update_holds_the_rollout_place_to_the_bound_and_frees_it_there() {
    let rig = Rig::place("silent-host-place").await;
    rig.h1_beats(LAST, rig.updating()).await;
    let edge = LAST + SILENT_UPDATE_AFTER;

    rig.h2_beats_until(LAST, edge - 1).await;
    rig.h2_held(edge - 1, ELSEWHERE).await;
    assert_eq!(
        named(&rig.silent_alerts().await),
        Vec::<Named<'_>>::new(),
        "the silent_while_updating alerts one second inside the bound"
    );

    rig.h2_ordered(edge).await;
    let alerts = rig.silent_alerts().await;
    assert_eq!(
        named(&alerts),
        [("h1", ALPHA, TARGET)],
        "the silent_while_updating alerts at the bound"
    );
    assert_eq!(
        alerts[0].severity(),
        proto::AlertSeverity::Critical,
        "the severity of the alert"
    );
    let expected = format!(
        "h1 has not heartbeated for {SILENT_UPDATE_AFTER} s and its last word was an update of \
         {ALPHA} to {TARGET}: after {SILENT_UPDATE_AFTER} s of silence"
    );
    assert!(
        alerts[0].message.starts_with(&expected),
        "the message of the alert was {:?}",
        alerts[0].message
    );
}

/// Proves: in one package whose group lets one host update at a time, `h1` says it is updating
/// and goes silent; `h2`, which heartbeats every 40 s, is ordered nothing and `Releases.Status`
/// gives it `no_slot` up to one second inside the bound; at the bound it is ordered the update,
/// and `Alerts.List` names `h1`.
///
/// Catches: the rollout place freed at the bound while the update slot of the host's own package
/// is kept, which holds the package's own fix behind the silent host.
#[tokio::test]
async fn a_host_silent_mid_update_holds_its_packages_slot_to_the_bound_and_frees_it_there() {
    let rig = Rig::pool("silent-host-slot").await;
    rig.h1_beats(LAST, rig.updating()).await;
    let edge = LAST + SILENT_UPDATE_AFTER;

    rig.h2_beats_until(LAST, edge - 1).await;
    rig.h2_held(edge - 1, NO_SLOT).await;

    rig.h2_ordered(edge).await;
    assert_eq!(
        named(&rig.silent_alerts().await),
        [("h1", POOL_PACKAGE, TARGET)],
        "the silent_while_updating alerts at the bound"
    );
}

/// Proves: `h1` is ordered an update of `alpha` and never heartbeats again, so it never says it
/// is updating; `h2` heartbeats every 40 s and is ordered nothing, `rollout_elsewhere`, one second
/// before the order is 120 s old, at 120 s (the second the order ages out of a host that still
/// beats) and on to one second before `h1` has been silent for 3600 s, when no alert names a
/// host; at 3600 s `h2` is ordered the update of `beta` and `Alerts.List` names `h1` as having
/// been ordered the update and never reported it.
///
/// Catches: an order that holds its slot only until it is 120 s old whether or not its host is
/// still heard, so a second update is ordered in the farm while the host may be running the
/// first; an order that holds for ever; and a silent host left unnamed.
#[tokio::test]
async fn a_host_ordered_and_never_heard_again_holds_the_place_past_the_order_age_to_the_bound() {
    let rig = Rig::place("silent-host-ordered").await;
    let edge = LATER + SILENT_UPDATE_AFTER;

    rig.h2_beats_until(LATER + 1, LATER + ORDER_AGE - 1).await;
    rig.h2_held(LATER + ORDER_AGE - 1, ELSEWHERE).await;
    rig.h2_held(LATER + ORDER_AGE, ELSEWHERE).await;
    rig.h2_beats_until(LATER + ORDER_AGE, edge - 1).await;
    rig.h2_held(edge - 1, ELSEWHERE).await;
    assert_eq!(
        named(&rig.silent_alerts().await),
        Vec::<Named<'_>>::new(),
        "the silent_while_updating alerts one second inside the bound"
    );

    rig.h2_ordered(edge).await;
    let alerts = rig.silent_alerts().await;
    assert_eq!(
        named(&alerts),
        [("h1", ALPHA, TARGET)],
        "the silent_while_updating alerts at the bound"
    );
    let expected = format!(
        "h1 has not heartbeated for {SILENT_UPDATE_AFTER} s and it was ordered an update of \
         {ALPHA} to {TARGET} and never reported it"
    );
    assert!(
        alerts[0].message.starts_with(&expected),
        "the message of the alert was {:?}",
        alerts[0].message
    );
}

/// Proves: `h1` says it is updating, is silent for one second less than the bound and then says
/// it is updating again; `h2` is ordered nothing at the old bound, and nothing up to one second
/// before the new one, which is 3600 s after `h1`'s latest word, and `Alerts.List` names no host;
/// at the new bound `h2` is ordered and `Alerts.List` names `h1`.
///
/// Catches: a bound counted from the first word of the update and not the last, which frees the
/// place of a host that is still heard; and a host that is heard again and still named silent.
#[tokio::test]
async fn a_host_that_comes_back_before_the_bound_keeps_its_place_for_a_new_bound() {
    let rig = Rig::place("silent-host-back-before").await;
    rig.h1_beats(LAST, rig.updating()).await;
    let edge = LAST + SILENT_UPDATE_AFTER;
    rig.h2_beats_until(LAST, edge - 1).await;

    rig.h1_beats(edge - 1, rig.updating()).await;
    rig.h2_held(edge, ELSEWHERE).await;
    assert_eq!(
        named(&rig.silent_alerts().await),
        Vec::<Named<'_>>::new(),
        "the silent_while_updating alerts at the old bound, after h1 was heard again"
    );

    let renewed = edge - 1 + SILENT_UPDATE_AFTER;
    rig.h2_beats_until(edge, renewed - 1).await;
    rig.h2_held(renewed - 1, ELSEWHERE).await;
    rig.h2_ordered(renewed).await;
    assert_eq!(
        named(&rig.silent_alerts().await),
        [("h1", ALPHA, TARGET)],
        "the silent_while_updating alerts at the new bound"
    );
}

/// Proves: `h1`, silent past the bound, is named by `Alerts.List`; when it heartbeats again still
/// saying it updates, no alert names it and `h2` is ordered nothing, `rollout_elsewhere`.
///
/// Catches: a place freed for good by the bound, so a host that is heard again, still updating,
/// holds nothing while it runs; and an alert that stands after the host is heard again.
#[tokio::test]
async fn a_host_that_comes_back_after_the_bound_still_updating_holds_the_place_again() {
    let rig = Rig::place("silent-host-back-after").await;
    rig.h1_beats(LAST, rig.updating()).await;
    let edge = LAST + SILENT_UPDATE_AFTER;

    rig.c.at(edge);
    assert_eq!(
        named(&rig.silent_alerts().await),
        [("h1", ALPHA, TARGET)],
        "the silent_while_updating alerts at the bound"
    );

    rig.h1_beats(edge + 5, rig.updating()).await;
    assert_eq!(
        named(&rig.silent_alerts().await),
        Vec::<Named<'_>>::new(),
        "the silent_while_updating alerts after h1 was heard again"
    );
    rig.h2_held(edge + 10, ELSEWHERE).await;
}

/// Proves: `h1` says it is updating and is heard again 1000 s later still updating; `h2` is
/// ordered nothing, `rollout_elsewhere`; when `h1` then reports `alpha` at the new version with
/// its update succeeded, `h2` is ordered the update of `beta` at once, with no alert named.
///
/// Catches: a returning host whose finished update does not free the place, so the farm waits
/// out a bound for a host that reported it is done.
#[tokio::test]
async fn a_host_that_comes_back_and_finishes_frees_the_place_without_the_bound() {
    let rig = Rig::place("silent-host-back-done").await;
    rig.h1_beats(LAST, rig.updating()).await;

    rig.h1_beats(LAST + 1_000, rig.updating()).await;
    rig.h2_held(LAST + 1_010, ELSEWHERE).await;

    rig.h1_beats(LAST + 1_020, Runs::new(ALPHA, TARGET).updated_to(TARGET))
        .await;
    rig.h2_ordered(LAST + 1_025).await;
    assert_eq!(
        named(&rig.silent_alerts().await),
        Vec::<Named<'_>>::new(),
        "the silent_while_updating alerts after h1 finished"
    );
}
