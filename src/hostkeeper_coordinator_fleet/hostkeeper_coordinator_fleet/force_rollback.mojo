# =============================================================================
# force_rollback.mojo -- the rollout gate's update to a version below the one a host runs.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/force_rollback.rs (docs/design/hostkeeper-design.md, section 4.1). A daemon
# refuses an `update` below the version it runs (`below_running`), so a desired version set back, by an operator's
# `Releases.SetDesired` or by an automatic rollback, never reaches a host that already took the newer one: only the hookless
# force did. A `force_rollback` is the same hooked update without that refusal. It goes through the update plan like any
# update (its stages, `max_updating`, holds, deferral and bake), and the service's hook runs every step of it, so a hook's own
# gate holds a rollback as it holds an update. Which version is below the running one is the daemon's own order (`host_order`),
# so the coordinator sends a `force_rollback` exactly where the daemon would refuse the `update`. A host whose daemon did not
# announce the feature (`force-rollback-v1`) is ordered no rollback: an `update` would be refused `below_running`, and a host
# that failed the desired version is not ordered it again.
#
# Already ported: the feature (`FORCE_ROLLBACK_FEATURE`) and `refused_as_update` (a failed report that is a daemon's refusal of
# an `update` below the version it runs: no failure of the version, so the decision and the plan do not count it) are
# hostkeeper_decide's (consts.mojo, host.mojo), which the decision reads.
#
# Differences from the Rust: `hooked`, which turns the typed `Update` order into a `ForceRollback` one, is in orders.mojo, which owns the typed
# `Order`; `rolls_back` is the test it makes, over the fleet and the order's service, host and
# version.
# =============================================================================

from hostkeeper_wire import HostId, host_order

from hostkeeper_decide.consts import FORCE_ROLLBACK_FEATURE
from hostkeeper_decide.fleet import Fleet


def below_running(fleet: Fleet, service: String, id: HostId, version: String) -> Bool:
    """Whether `version` is below the version the host `id` last reported running `service`, by the daemon's order of
    versions; not for a host the fleet has not heard run it."""
    var host = fleet.get_in(service, id)
    if not host:
        return False
    return host_order(version, host.value().beat.version.as_str()) < 0


def rolls_back(fleet: Fleet, service: String, id: HostId, version: String) -> Bool:
    """Whether an `update` of `service` to `version` for the host `id` is sent as a `force_rollback`: its daemon announced
    `force-rollback-v1` and `version` is below the one the host last reported running."""
    return fleet.announced(id, String(FORCE_ROLLBACK_FEATURE)) and below_running(fleet, service, id, version)
