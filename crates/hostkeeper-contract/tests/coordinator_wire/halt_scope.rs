//! How far a halt reaches: the package, the host group, the host.
//!
//! A group of three Macs runs `js` 1.0 and wants 2.0. `h1` reports, in a heartbeat, that its
//! update to 2.0 ended in the `halt` phase. While 2.0 is the desired version no host of the group
//! is ordered it; once 3.0 is desired the halt holds `h1` alone, and the other hosts are ordered
//! 3.0, until one of them halts at 3.0 too. An operator's halt holds every host whatever is
//! desired. Everything here is read off the wire: the heartbeat replies the hosts get, and the
//! gate reasons and alerts the operator reads.
//!
//! The coordinator heals a hook's halt itself once a newer version is desired (the repair force
//! of a host that halted at an older version), unless the group's policy pauses self-healing. The
//! scope of a halt is read in a group that pauses it; what the coordinator does to the halted host
//! when it does not is the last test.

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use crate::support::{
    Api, Coordinator, Group, Host, LATER, Runs, Said, Spec, said, service_release,
};

/// The host group of the three Macs.
const GROUP: &str = "macs";

/// The package that halts.
const PACKAGE: &str = "js";

/// The check a halted update names as its reason.
const CHECK: &str = "tainted";

/// What the coordinator says an order is: `verb` of [`PACKAGE`] at `version`.
fn order(verb: &'static str, version: &str) -> Option<Said> {
    Some((verb, PACKAGE.to_owned(), version.to_owned()))
}

/// A coordinator with a group of three Macs, `h1`, `h2` and `h3`, each enrolled over the wire,
/// that wants [`PACKAGE`] 2.0 in one stage with every host updating at once.
struct Macs {
    coordinator: Coordinator,
    operator: Api,
    h1: Host,
    h2: Host,
    h3: Host,
}

impl Macs {
    /// The coordinator `name`, its group (which pauses self-healing when `paused`), its hosts and
    /// the desired version 2.0, set past the quiet start. No host has sent a heartbeat.
    async fn start(name: &str, paused: bool) -> Self {
        let coordinator = Coordinator::start(name, Spec::default()).await;
        let operator = coordinator.operator();
        let mut group = Group::new(GROUP, &[PACKAGE]).max_updating(3);
        if paused {
            group = group.self_heal_paused();
        }
        operator.put_group(&group).await;
        let h1 = coordinator.enroll_mac("h1", GROUP).await;
        let h2 = coordinator.enroll_mac("h2", GROUP).await;
        let h3 = coordinator.enroll_mac("h3", GROUP).await;
        coordinator.at(LATER);
        operator
            .deploy(PACKAGE, "2.0", service_release(PACKAGE, 'a'), GROUP)
            .await;
        Self {
            coordinator,
            operator,
            h1,
            h2,
            h3,
        }
    }

    /// [`Macs::start`], and `h1` ordered the update to 2.0 and then reporting that the update
    /// halted: it runs 1.0 again and its last update is a failure of the `halt` phase at 2.0.
    async fn halted(name: &str, paused: bool) -> Self {
        let rig = Self::start(name, paused).await;
        assert_eq!(
            rig.behind(&rig.h1).await,
            order("update", "2.0"),
            "h1 is ordered the update to 2.0 before its hook halts it"
        );
        let reply = rig.reports_halt(&rig.h1, "2.0").await;
        assert_eq!(
            said(&reply),
            None,
            "h1 is ordered nothing in the reply to its halt report"
        );
        rig
    }

    /// Sets the desired version of [`PACKAGE`] to `version`.
    async fn want(&self, version: &str) {
        self.operator
            .deploy(PACKAGE, version, service_release(PACKAGE, 'b'), GROUP)
            .await;
    }

    /// The order in the reply to a heartbeat of `host` that runs [`PACKAGE`] 1.0 and reports no
    /// update.
    async fn behind(&self, host: &Host) -> Option<Said> {
        let daemon = host.daemon().running(Runs::new(PACKAGE, "1.0"));
        said(&host.report(&self.coordinator, &daemon).await)
    }

    /// The reply to a heartbeat of `host` that runs [`PACKAGE`] 1.0 and reports that its last
    /// update, to `target`, ended in a halt of the check [`CHECK`].
    async fn reports_halt(&self, host: &Host, target: &str) -> agent::HeartbeatResponse {
        let daemon = host
            .daemon()
            .running(Runs::new(PACKAGE, "1.0").halted_at(target, CHECK));
        host.report(&self.coordinator, &daemon).await
    }

    /// The reason the operator is told for the pair of `host` and [`PACKAGE`].
    async fn reason(&self, host: &Host) -> proto::GateReason {
        self.operator.reason(PACKAGE, &host.id).await
    }

    /// Asserts that the operator is told `host` is held by a halt.
    async fn assert_halted(&self, host: &Host) {
        assert_eq!(
            self.reason(host).await,
            proto::GateReason::Halted,
            "the gate reason the operator reads for {} and {PACKAGE}",
            host.id
        );
    }

    /// The halt alerts the operator lists, each as its host, service and version.
    async fn halt_alerts(&self) -> Vec<(String, String, String)> {
        self.operator
            .alerts()
            .await
            .into_iter()
            .filter(|alert| alert.kind() == proto::AlertKind::Halt)
            .map(|alert| (alert.host_id, alert.service, alert.version))
            .collect()
    }
}

/// Proves: while the group wants 2.0, which `h1` halted at, `h2` and `h3` are each ordered
/// nothing and the operator is told each is held `halted`; once 3.0 is desired, `h2` and `h3` are
/// each ordered the update to 3.0, `h1` is ordered nothing in the reply to its halt report and is
/// still told `halted`, and the one halt alert still names `h1`, `js` and 2.0.
///
/// Catches: one host's halt holding the whole group across a new desired version, so that no other
/// host takes the release that would mend it; and a fix that frees the group by dropping the halt,
/// ordering the halted host as well, or silencing the alert.
#[tokio::test]
async fn a_new_version_is_ordered_to_the_hosts_that_did_not_halt_and_not_to_the_one_that_did() {
    let rig = Macs::halted("halt-scope-new-version", true).await;
    for host in [&rig.h2, &rig.h3] {
        assert_eq!(
            rig.behind(host).await,
            None,
            "{} is ordered nothing while the version h1 halted at is desired",
            host.id
        );
        rig.assert_halted(host).await;
    }

    rig.want("3.0").await;
    for host in [&rig.h2, &rig.h3] {
        assert_eq!(
            rig.behind(host).await,
            order("update", "3.0"),
            "{} is ordered the new version while only h1 is halted",
            host.id
        );
    }
    let reply = rig.reports_halt(&rig.h1, "2.0").await;
    assert_eq!(
        said(&reply),
        None,
        "h1 is ordered nothing of the new version while it is halted"
    );
    rig.assert_halted(&rig.h1).await;
    assert_eq!(
        rig.halt_alerts().await,
        vec![("h1".to_owned(), PACKAGE.to_owned(), "2.0".to_owned())],
        "the halt of h1 at 2.0 still stands, and is the only halt alert"
    );
}

/// Proves: after the group wants 3.0, a second host that halts at 3.0 holds the group again:
/// `h2`, ordered the update to 3.0, reports that it halted, and `h3`, which was not ordered yet,
/// is then ordered nothing, and the operator is told each of `h1`, `h2` and `h3` is held `halted`.
///
/// Catches: a halt narrowed to its hosts for good, so that a new version that halts host after
/// host is rolled to the whole group.
#[tokio::test]
async fn a_second_host_halting_at_the_new_version_holds_the_group_again() {
    let rig = Macs::halted("halt-scope-second-halt", true).await;
    rig.want("3.0").await;
    assert_eq!(
        rig.behind(&rig.h2).await,
        order("update", "3.0"),
        "h2 is ordered the new version while only h1 is halted"
    );
    let reply = rig.reports_halt(&rig.h2, "3.0").await;
    assert_eq!(
        said(&reply),
        None,
        "h2 is ordered nothing in the reply to its halt report"
    );

    assert_eq!(
        rig.behind(&rig.h3).await,
        None,
        "h3 is ordered nothing once a host halted at the new version"
    );
    for host in [&rig.h1, &rig.h2, &rig.h3] {
        rig.assert_halted(host).await;
    }
}

/// Proves: an operator's halt (`Releases.Halt`, which names no host) holds every host of the group
/// whatever is desired: with the halt standing and 3.0 desired, each of `h1`, `h2` and `h3` is
/// ordered nothing and told `halted`; once the operator clears it, `h2` is ordered the update to
/// 3.0.
///
/// Catches: the narrowing of a host's halt applied to an operator's, which has no host to hold;
/// and a hold of the group that outlives the operator's clear.
#[tokio::test]
async fn an_operators_halt_holds_every_host_across_a_new_version() {
    let rig = Macs::start("halt-scope-operator", false).await;
    rig.operator.halt(PACKAGE).await;
    rig.want("3.0").await;

    for host in [&rig.h1, &rig.h2, &rig.h3] {
        assert_eq!(
            rig.behind(host).await,
            None,
            "{} is ordered nothing while an operator's halt stands",
            host.id
        );
        rig.assert_halted(host).await;
    }

    rig.operator.clear_halt(PACKAGE).await;
    assert_eq!(
        rig.behind(&rig.h2).await,
        order("update", "3.0"),
        "h2 is ordered the new version once the operator cleared the halt"
    );
}

/// Proves: in a group that does not pause self-healing, `h2` and `h3` are ordered the update to
/// 3.0 while `h1`'s halt at 2.0 stands, and `h1`, on its next heartbeat after 3.0 is desired, is
/// not held: the reply orders it a `force` of [`PACKAGE`] 3.0 whose id starts `repair-`, under the
/// first halt generation, the operator is no longer told `h1` is `halted`, and no halt alert
/// stands.
///
/// Catches: a halted host that is ordered nothing for good once a newer version is desired, which
/// leaves the host that needs the fix without it; and a halt of `h1` that holds `h2` or `h3` back.
#[tokio::test]
async fn a_halted_host_is_forced_to_the_newer_version_when_the_group_heals_itself() {
    let rig = Macs::halted("halt-scope-self-heal", false).await;
    rig.want("3.0").await;
    for host in [&rig.h2, &rig.h3] {
        assert_eq!(
            rig.behind(host).await,
            order("update", "3.0"),
            "{} is ordered the new version while only h1 is halted",
            host.id
        );
    }

    let reply = rig.reports_halt(&rig.h1, "2.0").await;
    assert_eq!(
        said(&reply),
        order("force", "3.0"),
        "h1 is ordered the repair force of the new version, past its halt"
    );
    let order_id = reply.order.as_ref().map(|one| one.order_id.as_str());
    assert!(
        order_id.is_some_and(|id| id.starts_with("repair-")),
        "the order id of the repair force: {order_id:?}"
    );
    let generation = match reply.order.and_then(|one| one.verb) {
        Some(agent::order::Verb::Force(force)) => Some(force.halt_generation),
        _ => None,
    };
    assert_eq!(
        generation,
        Some(1),
        "the halt generation the repair force carries"
    );
    assert_ne!(
        rig.reason(&rig.h1).await,
        proto::GateReason::Halted,
        "h1 is no longer held by the halt the coordinator cleared"
    );
    assert_eq!(
        rig.halt_alerts().await,
        Vec::new(),
        "no halt stands after the clear"
    );
}
