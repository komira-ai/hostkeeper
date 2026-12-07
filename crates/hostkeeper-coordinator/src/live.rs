//! Which services' rollouts are live, and so take the farm's `--live-rollouts` (default 1): a
//! service whose own rollout is not live is told `rollout_elsewhere` while that many others are, or
//! while services set before it queue for the places ([`crate::stages`]'s `elsewhere`,
//! [`crate::queue`]). In a coordinator with host groups the count is over every group, a service
//! being a package name, and a group's `live_rollouts` can only lower it.
//!
//! Only a service that is moving takes a place: one of its hosts runs an update (updating, or its
//! promotion pending, and silent for less than [`crate::silent::SILENT_UPDATE_AFTER`]), an order
//! the coordinator sent it is outstanding (to a host the operator does not hold for it, and given
//! less than [`crate::silent::SILENT_UPDATE_AFTER`] ago: [`crate::fleet::Fleet::order_is_live`]),
//! one of its plan's hosts bakes the desired version after an update the coordinator saw, or its
//! plan is under way and nothing stops it, and it has a host left that the decision can order now
//! ([`crate::orderable`]: not one held by its own halt, by the order of installs, or by a move). A
//! failed host does not make its service live. Where its plan stops at it (`failed_hosts = stop`, a
//! canary, or as many failed hosts as the ceiling, [`crate::failed_hosts`]) it is the operator's to
//! resolve, and it keeps holding a slot of its own service while it is not healthy, against its
//! role's `max_updating`, so the service piles no more failures on; where the plan goes on past it,
//! it holds no slot and the plan stays live while it has other hosts to order. A service a halt
//! holds at its desired version, a service at a version marked bad, and a plan held by its failed
//! hosts order nothing until an operator acts, so they never hold another service's rollout.
//!
//! A bake counts only for a host of the plan: an excluded or held host, a host that stopped
//! heartbeating and a host the release picks no package for bake nothing that holds the others.
//! Nor does a host the coordinator first heard, after it started, already settled at the version
//! ([`crate::bake::Found`]): a restart does not make a converged service live. So a service whose
//! every host runs its desired version, with nothing updating or ordered, is live only while a
//! host it saw update bakes.
//!
//! A maintenance run is no service and takes no place. A host in its turn of a run is ordered
//! nothing and bakes nothing that holds the place, and a plan counts it only for a place it took
//! already ([`crate::stages`]): a plan whose hosts left to order are all in their turn is not under
//! way, so a long drain does not hold the place from another service's rollout. The host's update
//! comes once its turn is over, when its plan has the place again.

use std::collections::BTreeMap;
use std::time::Duration;

use hostkeeper_wire::HostId;
use hostkeeper_wire::wire::Outcome;

use crate::desired::Desired;
use crate::fleet::{Fleet, Host};
use crate::services::{ServiceDef, Services};
use crate::stages::current;

/// What makes a service's rollout live: the first of these found, in this order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Why {
    /// A host's last word is an update of the service running ([`Host::is_updating`]).
    Updating,
    /// A host's last word is that it waits for the promotion of its update
    /// ([`Host::is_promoting`]).
    PromotionPending,
    /// An order the coordinator sent a host is outstanding (it ages out after
    /// [`crate::fleet::ORDER_AGE`] while the host still heartbeats), the operator does not hold
    /// the service on the host, and it is younger than [`crate::silent::SILENT_UPDATE_AFTER`]
    /// ([`crate::fleet::Fleet::order_is_live`]).
    Ordered,
    /// A host of the plan bakes the desired version after an update.
    Baking,
    /// The plan has started a host and has one left to order.
    PlanUnderWay,
    /// Not live: the service waits for its turn in the queue ([`crate::queue`]) and was set
    /// before the one it holds.
    Queued,
}

/// Why a service's rollout is live, and the host that makes it so (none for
/// [`Why::PlanUnderWay`]).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Live {
    /// What it does.
    pub(crate) why: Why,
    /// The host, by node id.
    pub(crate) host: Option<HostId>,
}

impl Live {
    fn of(why: Why, host: &HostId) -> Self {
        Self {
            why,
            host: Some(host.clone()),
        }
    }
}

/// Whether the rollout of `def` is live, and so takes one of the farm's `--live-rollouts`
/// ([`why_live`]).
#[must_use]
pub fn is_live(def: &ServiceDef, want: Option<&Desired>, fleet: &Fleet, now: Duration) -> bool {
    why_live(def, want, fleet, now).is_some()
}

/// Why the rollout of `def` is live, for its desired state `want`, at `now`; none when it is not.
/// In order, the first host by node id within each: a host whose last word is an update running
/// or its promotion pending (a host taken off the service, or silent, mid-update included: the
/// update may still run; but not one silent for [`crate::silent::SILENT_UPDATE_AFTER`] or more,
/// which holds nothing by that word), a host with an order outstanding (one the fleet has no word
/// of, or one it has; an order ages out after [`crate::fleet::ORDER_AGE`] while its host still
/// heartbeats; one whose host the operator holds for the service, or given
/// [`crate::silent::SILENT_UPDATE_AFTER`] or more before `now`, makes nothing live:
/// [`crate::fleet::Fleet::order_is_live`]), a host of the plan that bakes `want`'s version after
/// an update the coordinator saw ([`is_baking`]), and a plan under way
/// ([`crate::stages::View::under_way`]) that is neither halted nor at a version marked bad, nor
/// held by its failed hosts ([`crate::stages::View::failed_holds`]), and has a host left that a rule before the plan's gate does not hold
/// ([`crate::orderable::can_order`]). The pairs a standing force orders are left out; a held
/// host's promotion counts only while it is not held.
pub(crate) fn why_live(
    def: &ServiceDef,
    want: Option<&Desired>,
    fleet: &Fleet,
    now: Duration,
) -> Option<Live> {
    let service = def.name.as_str();
    let counted = |id: &HostId| !fleet.is_forced_in(def, id);
    let occupants = || fleet.occupants_in(def).filter(|(id, _)| counted(id));
    if let Some((id, _)) = occupants().find(|(_, h)| h.is_updating(now)) {
        return Some(Live::of(Why::Updating, id));
    }
    let pending = |id: &HostId, h: &Host| h.is_promoting(now) && !fleet.is_held(service, id);
    if let Some((id, _)) = occupants().find(|(id, h)| pending(id, h)) {
        return Some(Live::of(Why::PromotionPending, id));
    }
    let placed = |id: &HostId| counted(id) && fleet.order_is_live(service, id, now);
    let unseen = fleet.ordered_unseen_in(def, now).filter(|id| placed(id));
    let ordered = occupants()
        .map(|(id, _)| id)
        .filter(|id| fleet.order_is_live(service, id, now));
    if let Some(id) = unseen.chain(ordered).min() {
        return Some(Live::of(Why::Ordered, id));
    }
    let want = want?;
    if fleet.is_stopped_in(def, &want.version) {
        return None;
    }
    let view = current(def, want, fleet, now);
    let baking = view
        .members
        .iter()
        .filter(|m| !fleet.in_maintenance(&m.id) && is_baking(def, want, fleet, &m.id, now))
        .map(|m| &m.id)
        .min();
    if let Some(id) = baking {
        return Some(Live::of(Why::Baking, id));
    }
    // A plan under way whose every host left to order is held by a rule before the plan's gate
    // (a host's own halt, the order of installs, a move) orders nobody: it is not live.
    let under_way = view.under_way() && crate::orderable::can_order(def, want, &view, fleet, now);
    (under_way && !view.failed_holds()).then_some(Live {
        why: Why::PlanUnderWay,
        host: None,
    })
}

/// Whether the host `id`, a host of the plan of `def` (eligible: live, assigned, neither excluded
/// nor held, picked a package of the version) with a word of the service its last heartbeat still
/// lists, bakes the desired version `want` for [`why_live`]:
/// it runs `want`'s version and has not yet beaten healthy as often as the bake needs (an
/// unhealthy beat starts the count again), its update to that version did not fail, and the
/// coordinator saw it move there. A host that failed its update or install to the version and
/// reports it all the same (unhealthy, or never started) bakes nothing: it waits for an operator.
/// One the coordinator first heard, after it started, already settled at the version
/// ([`crate::bake::Found`]) proves no update by its bake: a restart does not make a converged
/// service live.
fn is_baking(def: &ServiceDef, want: &Desired, fleet: &Fleet, id: &HostId, now: Duration) -> bool {
    let service = def.name.as_str();
    let Some(host) = crate::decide::heard(fleet, service, id) else {
        return false;
    };
    let failed = host
        .beat
        .last_update
        .as_ref()
        .is_some_and(|r| r.outcome == Outcome::Failed && r.target == want.version);
    !failed
        && !fleet.found.at(service, id, &want.version)
        && fleet.is_baking(service, id, host, &want.version, def.bake_beats, now)
}

/// When `service` may not start a rollout now, the services that hold it, by name, each with why
/// it is live ([`why_live`]) or [`Why::Queued`]: its own rollout is not live, and as many other
/// services' rollouts are live as the cluster lets be (`--live-rollouts`, which a group's
/// `live_rollouts` can only lower), or the places left are the services set before it
/// ([`crate::queue`]). A service is a package, in every group that lists it. None when it may
/// start one. What `Releases.Status` names for a plan that waits `rollout_elsewhere`.
#[must_use]
pub(crate) fn live_elsewhere(
    services: &Services,
    all: &BTreeMap<String, Desired>,
    service: &str,
    fleet: &Fleet,
    now: Duration,
) -> Option<Vec<(String, Live)>> {
    let own = services.get(service);
    let limit = own.map_or(fleet.live_rollouts(), |def| fleet.live_limit(def));
    let cluster = fleet.cluster();
    if cluster.is_empty() {
        let live = |def: &ServiceDef| why_live(def, all.get(&def.name), fleet, now);
        if own.and_then(live).is_some() {
            return None;
        }
        let others: Vec<(String, Live)> = services
            .defs()
            .filter(|def| def.name != service)
            .filter_map(|def| live(def).map(|why| (def.name.clone(), why)))
            .collect();
        return (others.len() >= limit).then_some(others);
    }
    if cluster.is_live(service, fleet, now) {
        return None;
    }
    let mut holding = cluster.live_others(service, fleet, now);
    let free = limit.saturating_sub(holding.len());
    let ahead = cluster.ahead_of(service, fleet, now);
    if free > ahead.len() {
        return None;
    }
    holding.extend(ahead.into_iter().map(|name| {
        let queued = Live {
            why: Why::Queued,
            host: None,
        };
        (name, queued)
    }));
    Some(holding)
}
