//! The order in which a host group's packages are installed, as the hosts and the operator see it.
//!
//! The group `web` lists `svc` and then its config package `cfg` (a manifest with a hook, no unit
//! to run and no health URL); the group `db` lists `other`. A host of `web` is offered the install
//! of `cfg` only once `svc` is installed on it, or cannot be, or the host declined the install of
//! `svc` at the version the group wants: a service that cannot start without the files of its
//! config package reports itself absent with a deferral until the package is there. The
//! coordinator runs with `--live-rollouts 1`, so one service at a time has a rollout that takes
//! the place. Everything here is read off the wire: the order in the reply to each heartbeat, and
//! the gate reason the operator is told for a package and a host.

use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use crate::support::{
    Api, Coordinator, Group, Host, LATER, Runs, Said, Spec, config_release, said, service_release,
};

/// The service that comes first in its group's list.
const SVC: &str = "svc";

/// The config package listed after [`SVC`].
const CFG: &str = "cfg";

/// The service of the other group.
const OTHER: &str = "other";

/// The version every package of a test wants.
const VERSION: &str = "2.0";

/// The reason a service that cannot start without its config package's files gives for declining
/// its install (a token).
const DECLINED_FOR: &str = "join_token_missing";

/// How long, in seconds, the host asks to be left alone after it declined.
const RETRY_AFTER: u64 = 300;

/// The second of the coordinator's clock the hosts beat at: after the desired versions were set,
/// one second apart, from [`LATER`].
const BEATS_AT: u64 = LATER + 3;

/// What the coordinator says an order is: the install of `package` at [`VERSION`].
fn install(package: &str) -> Option<Said> {
    Some(("install", package.to_owned(), VERSION.to_owned()))
}

/// What a host reports of [`SVC`] after it was ordered the install and declined it: absent at
/// [`VERSION`], with the deferral of that version.
fn declined() -> Runs {
    Runs::absent(SVC, VERSION).deferred(VERSION, DECLINED_FOR, RETRY_AFTER)
}

/// The coordinator as every test here runs it: one live rollout at a time.
fn spec() -> Spec {
    Spec::default().live_rollouts(1)
}

/// What a host reports of [`SVC`] that is absent at [`VERSION`] and has declined nothing.
fn not_declined() -> Runs {
    Runs::absent(SVC, VERSION)
}

/// A coordinator with the groups `web` (host `h1`) and `db` (host `h2`), and [`SVC`], [`CFG`] and
/// [`OTHER`] wanted at [`VERSION`], set in that order one second apart. No host has sent a
/// heartbeat; the clock stands at [`BEATS_AT`].
struct Rig {
    coordinator: Coordinator,
    operator: Api,
    h1: Host,
    h2: Host,
}

impl Rig {
    async fn start(name: &str) -> Self {
        let coordinator = Coordinator::start(name, spec()).await;
        let operator = coordinator.operator();
        operator.put_group(&Group::new("web", &[SVC, CFG])).await;
        operator.put_group(&Group::new("db", &[OTHER])).await;
        let h1 = coordinator.enroll_linux("h1", "web").await;
        let h2 = coordinator.enroll_linux("h2", "db").await;

        coordinator.at(LATER);
        operator
            .deploy(SVC, VERSION, service_release(SVC, 'a'), "web")
            .await;
        operator.status("").await;
        coordinator.at(LATER + 1);
        operator
            .deploy(CFG, VERSION, config_release(CFG, 'b'), "web")
            .await;
        operator.status("").await;
        coordinator.at(LATER + 2);
        operator
            .deploy(OTHER, VERSION, service_release(OTHER, 'c'), "db")
            .await;
        operator.status("").await;
        coordinator.at(BEATS_AT);
        Self {
            coordinator,
            operator,
            h1,
            h2,
        }
    }

    /// The order in the reply to a heartbeat of `h1` that lists `hostkeeper` and `runs`.
    async fn h1_reports(&self, runs: &[Runs]) -> Option<Said> {
        let mut daemon = self.h1.daemon();
        for one in runs {
            daemon = daemon.running(one.clone());
        }
        said(&self.h1.report(&self.coordinator, &daemon).await)
    }

    /// The order in the reply to a heartbeat of `h2` that lists `hostkeeper` and `runs`.
    async fn h2_reports(&self, runs: &[Runs]) -> Option<Said> {
        let mut daemon = self.h2.daemon();
        for one in runs {
            daemon = daemon.running(one.clone());
        }
        said(&self.h2.report(&self.coordinator, &daemon).await)
    }

    /// The gate reason the operator is told for `package` and `host`.
    async fn reason(&self, package: &str, host: &Host) -> proto::GateReason {
        self.operator.reason(package, &host.id).await
    }

    /// Asserts that `h1` is not told [`CFG`] waits for the order of installs, `when` being what
    /// `h1` has just reported.
    async fn assert_cfg_not_held(&self, when: &str) {
        assert_ne!(
            self.reason(CFG, &self.h1).await,
            proto::GateReason::InstallOrder,
            "the gate reason the operator reads for h1 and {CFG} {when}"
        );
    }

    /// `h1`, which runs nothing but `hostkeeper`, is ordered the install of [`SVC`], the package
    /// listed first.
    async fn h1_is_ordered_svc(&self) {
        assert_eq!(
            self.h1_reports(&[]).await,
            install(SVC),
            "h1 is ordered the install of {SVC}, listed first, before it declines it"
        );
    }

    /// `h1` declines the install of [`SVC`] it was ordered: the heartbeat that says so is answered
    /// with the install of [`CFG`].
    async fn h1_declines_svc(&self) {
        assert_eq!(
            self.h1_reports(&[declined()]).await,
            install(CFG),
            "h1 reports {SVC} absent with a deferral of {VERSION}: it is ordered {CFG}"
        );
        self.assert_cfg_not_held("after it declined the install of svc")
            .await;
    }

    /// `h1` reports [`CFG`] installed and [`SVC`] still within its wait: nothing is ordered, and
    /// the operator is told `svc` is deferred.
    async fn h1_has_cfg_and_svc_waits(&self) {
        let configured = [declined(), Runs::new(CFG, VERSION)];
        assert_eq!(
            self.h1_reports(&configured).await,
            None,
            "h1 runs {CFG} and waits out its deferral of {SVC}: it is ordered nothing"
        );
        assert_eq!(
            self.reason(SVC, &self.h1).await,
            proto::GateReason::Deferred,
            "the gate reason the operator reads for h1 and {SVC} within its wait"
        );
    }
}

/// Proves: in a group that lists a service and then its config package, a host that was ordered
/// the install of the service and declined it (absent, with a deferral of the version wanted) is
/// ordered the install of the config package, and is ordered it again by each heartbeat that
/// arrives before the config package is reported: the gate reason of the config package is never
/// `install_order`. Once the config package runs, the host is ordered nothing and the service is
/// told `deferred`.
///
/// Catches: a service whose install the host declined, because it cannot start without the
/// files of its config package, holding that config package back at `install_order` for good,
/// so that neither is ever installed.
#[tokio::test]
async fn a_config_package_is_ordered_each_time_while_its_service_waits_out_a_declined_install() {
    let rig = Rig::start("install-order-config-after-declined").await;

    rig.h1_is_ordered_svc().await;
    rig.h1_declines_svc().await;
    for beat in 2..=3 {
        assert_eq!(
            rig.h1_reports(&[declined()]).await,
            install(CFG),
            "h1 keeps the deferral open and has not reported {CFG}: it is told the install of \
             {CFG} again (beat {beat} after the first deferral)"
        );
        rig.assert_cfg_not_held("while its deferral of svc stays open")
            .await;
    }
    rig.h1_has_cfg_and_svc_waits().await;
}

/// Proves: a service of another group is ordered under `--live-rollouts 1` once the service whose
/// install a host declined waits out its deferral: while the install of `svc` is ordered and
/// outstanding it holds the one place (`other`'s host is ordered nothing and told
/// `rollout_elsewhere`), and after the host declined it, installed `cfg` and reported it, the
/// host of `other` is ordered the install of `other`, which it then takes.
///
/// Catches: a declined service that keeps a place of the cluster's live rollouts, or whose
/// config package never installs, so that the services of the other groups wait behind it.
#[tokio::test]
async fn another_groups_service_is_ordered_once_the_declined_service_waits_out_its_deferral() {
    let rig = Rig::start("install-order-live-place").await;

    rig.h1_is_ordered_svc().await;
    assert_eq!(
        rig.h2_reports(&[]).await,
        None,
        "h2 is ordered nothing while the install of {SVC} ordered to h1 holds the one live place"
    );
    assert_eq!(
        rig.reason(OTHER, &rig.h2).await,
        proto::GateReason::RolloutElsewhere,
        "the gate reason the operator reads for h2 and {OTHER} while {SVC} holds the live place"
    );

    rig.h1_declines_svc().await;
    rig.h1_has_cfg_and_svc_waits().await;

    assert_eq!(
        rig.h2_reports(&[]).await,
        install(OTHER),
        "h2 is ordered the install of {OTHER} once {SVC} waits out its deferral and {CFG} is in"
    );
    assert_eq!(
        rig.h2_reports(&[Runs::new(OTHER, VERSION)]).await,
        None,
        "h2 runs {OTHER} and is ordered nothing"
    );
}

/// Proves: the service whose install a host declined is ordered again once its wait is over and
/// its config package is installed, and the group is converged when the host reports both
/// running: the install of `svc` is ordered to `h1` (the live place is free: `other` is
/// installed), and the heartbeat that reports both packages healthy is ordered nothing.
///
/// Catches: a config package that is never installed, so that the service's install is ordered
/// again and again, declined each time.
#[tokio::test]
async fn the_declined_service_is_ordered_again_after_its_wait_and_the_group_converges() {
    let rig = Rig::start("install-order-converges").await;

    rig.h1_is_ordered_svc().await;
    rig.h1_declines_svc().await;
    rig.h1_has_cfg_and_svc_waits().await;
    assert_eq!(
        rig.h2_reports(&[]).await,
        install(OTHER),
        "h2 is ordered the install of {OTHER} while {SVC} waits out its deferral"
    );
    assert_eq!(
        rig.h2_reports(&[Runs::new(OTHER, VERSION)]).await,
        None,
        "h2 runs {OTHER} and is ordered nothing"
    );

    rig.coordinator.at(BEATS_AT + RETRY_AFTER + 1);
    let waited = [not_declined(), Runs::new(CFG, VERSION)];
    assert_eq!(
        rig.h1_reports(&waited).await,
        install(SVC),
        "the wait of h1's deferral of {SVC} is over and {CFG} is installed: {SVC} is ordered again"
    );
    let converged = [Runs::new(SVC, VERSION), Runs::new(CFG, VERSION)];
    assert_eq!(
        rig.h1_reports(&converged).await,
        None,
        "h1 runs {SVC} and {CFG} at {VERSION}: it is ordered nothing"
    );
}

/// Proves: a package the host runs but an operator excluded the host from counts as installed for
/// the order of installs: with `svc` wanted at 2.0 and each of three hosts excluded from it, the
/// host that runs `svc` 1.0 is ordered the install of `cfg` and is not told `install_order`; a
/// host that reports `svc` absent, and one that does not list `svc` at all, are ordered nothing
/// and told `install_order`.
///
/// Catches: the beat of a package a host is excluded from read as no word of it, which holds
/// every package listed after it at `install_order` for as long as the exclusion stands.
#[tokio::test]
async fn a_package_the_host_runs_and_is_excluded_from_does_not_hold_the_later_ones_back() {
    let coordinator = Coordinator::start("install-order-excluded-runs", spec()).await;
    let operator = coordinator.operator();
    operator.put_group(&Group::new("web", &[SVC, CFG])).await;
    let runs = coordinator.enroll_linux("h1", "web").await;
    let absent = coordinator.enroll_linux("h2", "web").await;
    let unlisted = coordinator.enroll_linux("h3", "web").await;
    coordinator.at(LATER);
    operator
        .deploy(SVC, VERSION, service_release(SVC, 'a'), "web")
        .await;
    operator
        .deploy(CFG, VERSION, config_release(CFG, 'b'), "web")
        .await;
    for host in [&runs, &absent, &unlisted] {
        operator.exclude(SVC, &host.id).await;
    }

    let running = runs.daemon().running(Runs::new(SVC, "1.0"));
    assert_eq!(
        said(&runs.report(&coordinator, &running).await),
        install(CFG),
        "h1 runs {SVC} 1.0 and is excluded from it: it is ordered the install of {CFG}"
    );
    assert_ne!(
        operator.reason(CFG, &runs.id).await,
        proto::GateReason::InstallOrder,
        "the gate reason the operator reads for h1 and {CFG}"
    );

    let not_run = absent.daemon().running(Runs::absent(SVC, VERSION));
    assert_eq!(
        said(&absent.report(&coordinator, &not_run).await),
        None,
        "h2 reports {SVC} absent and is excluded from it: it is ordered nothing"
    );
    assert_eq!(
        operator.reason(CFG, &absent.id).await,
        proto::GateReason::InstallOrder,
        "the gate reason the operator reads for h2 and {CFG}"
    );

    assert_eq!(
        said(&unlisted.report(&coordinator, &unlisted.daemon()).await),
        None,
        "h3 does not list {SVC} and is excluded from it: it is ordered nothing"
    );
    assert_eq!(
        operator.reason(CFG, &unlisted.id).await,
        proto::GateReason::InstallOrder,
        "the gate reason the operator reads for h3 and {CFG}"
    );
}

/// Proves: the order of installs still holds where it should: with the one live place taken by
/// `other` (so `svc` is not ordered), a host that reports `svc` absent and has declined nothing is
/// ordered nothing and `cfg` is told `install_order`; the same host reporting a deferral of
/// `svc` at the version wanted is told something else for `cfg` (`rollout_elsewhere`: the order
/// of installs no longer holds it, the live place does).
///
/// Catches: the exception for a declined install applied to a package no deferral was reported
/// for, which would offer a config package before its service's install was ever tried; and a
/// deferral that does not lift the hold.
#[tokio::test]
async fn a_package_is_held_at_install_order_until_the_earlier_one_is_installed_or_declined() {
    let rig = Rig::start("install-order-not-declined").await;

    assert_eq!(
        rig.h2_reports(&[]).await,
        install(OTHER),
        "h2 is ordered the install of {OTHER}, which takes the one live place"
    );
    assert_eq!(
        rig.h1_reports(&[not_declined()]).await,
        None,
        "h1 reports {SVC} absent and declined nothing: it is ordered nothing"
    );
    assert_eq!(
        rig.reason(SVC, &rig.h1).await,
        proto::GateReason::RolloutElsewhere,
        "the gate reason the operator reads for h1 and {SVC} while {OTHER} holds the live place"
    );
    assert_eq!(
        rig.reason(CFG, &rig.h1).await,
        proto::GateReason::InstallOrder,
        "the gate reason the operator reads for h1 and {CFG} while {SVC} is neither installed \
         nor declined"
    );

    assert_eq!(
        rig.h1_reports(&[declined()]).await,
        None,
        "h1 reports a deferral of {SVC}: it is still ordered nothing, {OTHER} holds the place"
    );
    assert_eq!(
        rig.reason(CFG, &rig.h1).await,
        proto::GateReason::RolloutElsewhere,
        "the gate reason the operator reads for h1 and {CFG} once {SVC} is declined"
    );
}
