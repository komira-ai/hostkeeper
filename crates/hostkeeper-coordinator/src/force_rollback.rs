//! The rollout gate's update to a version below the one a host runs, sent as the hooked
//! `force_rollback` of `hostkeeper.agent.v1` (design section 4.1) to a daemon that announced
//! [`FEATURE`].
//!
//! A daemon refuses an `update` below the version it runs (`below_running`), so a desired version
//! set back, by an operator's `Releases.SetDesired` or by an automatic rollback, never reaches a
//! host that already took the newer one: only the hookless force did. A `force_rollback` is the
//! same hooked update without that refusal. It goes through the update plan like any update (its
//! stages, `max_updating`, holds, deferral and bake), and the service's hook runs every step of it,
//! so a hook's own gate holds a rollback as it holds an update. Which version is below the
//! running one is the daemon's own order ([`host_order`]), so the coordinator sends a
//! `force_rollback` exactly where the daemon would refuse the `update`.
//!
//! A daemon announces [`FEATURE`] only to a coordinator that advertises it, which this one offers
//! to every agent that announces features ([`crate::features::OFFERED`]), so a daemon of this
//! release names it from its second heartbeat on. A host whose daemon did not announce it is
//! ordered no rollback ([`crate::decide::Skip::Unsupported`]): an `update` would be refused
//! `below_running`, and a host that failed the desired version is not ordered it again.

use hostkeeper_wire::HostId;
use hostkeeper_wire::version::{Version, host_order};
use hostkeeper_wire::wire::{Outcome, UpdateResult};

use crate::fleet::Fleet;
use crate::orders::Order;

/// The feature of a daemon that takes the `force_rollback` verb.
pub const FEATURE: &str = "force-rollback-v1";

/// The reason a daemon refuses an `update` below the version it runs with.
const BELOW_RUNNING: &str = "below_running";

/// Whether `report` is a daemon's refusal (`below_running`) of an `update` to a version below
/// `running`, the version it reports running: the answer to the `update` a coordinator sent for a
/// rollback before it sent `force_rollback`. It is no failure of the version (the host ran none of
/// it), so neither the decision nor the plan counts it as one, and the host is ordered the
/// rollback.
pub(crate) fn refused_as_update(report: &UpdateResult, running: &Version) -> bool {
    report.outcome == Outcome::Failed
        && host_order(report.target.as_str(), running.as_str()).is_lt()
        && report
            .reason
            .as_ref()
            .is_some_and(|reason| reason.as_str() == BELOW_RUNNING)
}

/// The typed order `order` as the host `id` is sent it: the gate's update of a service to a
/// version below the one the host last reported running it, to a daemon that announced
/// [`FEATURE`] (the gate orders no other one such an update), is a [`Order::ForceRollback`] with
/// the same terms; any other order is `order`.
pub(crate) fn hooked(order: Order, fleet: &Fleet, id: &HostId) -> Order {
    match order {
        Order::Update {
            service,
            version,
            digest,
            index_digest,
            order_id,
            order_try,
            target,
        } if fleet.announced(id, FEATURE)
            && below_running(fleet, &service, id, version.as_str()) =>
        {
            Order::ForceRollback {
                service,
                version,
                digest,
                index_digest,
                order_id,
                order_try,
                target,
            }
        }
        other => other,
    }
}

/// Whether `version` is below the version the host `id` last reported running `service`; not for
/// a host the fleet has not heard run it.
fn below_running(fleet: &Fleet, service: &str, id: &HostId, version: &str) -> bool {
    fleet
        .get_in(service, id)
        .is_some_and(|host| host_order(version, host.beat.version.as_str()).is_lt())
}
