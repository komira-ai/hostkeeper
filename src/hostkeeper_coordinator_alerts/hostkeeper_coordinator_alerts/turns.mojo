# =============================================================================
# turns.mojo -- whether a host is in its turn of a maintenance run.
# =============================================================================
#
# Ports `in_turn` of crates/hostkeeper-coordinator/src/alerts_maintenance.rs, which the alerts of host health read: an alert that a
# planned reboot would raise is not raised while the host's turn stands. The step is `step_in_turn` of the fleet's bridge, so this
# package does not import the maintenance package.
#
# Not here: the alerts of maintenance (`silent_host`, `maintenance_halted`, `maintenance_not_back`), which read the runs too
# (maintenance_alerts.mojo and the derivations of derive.mojo).
# =============================================================================

from hostkeeper_coordinator_fleet.bridge import step_in_turn
from hostkeeper_coordinator_store.ops_state import OpsState


def in_turn(ops: OpsState, host: String) -> Bool:
    """Whether the host `host` is in its turn of a run: a turn of it is stored at a step that has started and not ended, as
    `Hosts.Move` reads it."""
    for i in range(len(ops.maintenance_runs)):
        ref run = ops.maintenance_runs[i]
        for j in range(len(run.hosts)):
            if run.hosts[j].host_id == host and step_in_turn(run.hosts[j].step):
                return True
    return False
