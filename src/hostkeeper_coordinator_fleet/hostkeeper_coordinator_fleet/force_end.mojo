# =============================================================================
# force_end.mojo -- the end of a force: another version set by CI or an operator.
# =============================================================================
#
# The port of `end`, `end_by_setter` and `end_by_ci` of crates/hostkeeper-coordinator/src/force.rs. A force stands until CI
# or an operator sets another version of the service, or another force replaces it. The end is written first and audited as
# the setter's `force_ended`, its reason naming the version set and the one forced; a set of the version forced ends nothing.
# A force of a service made for a host group stands in the group.
#
# Differences from the Rust: `OpsStore.decide_change` is the open and land pair, the entry's refusal to end anything
# `abandon`; a force that is not of another version answers false.
# =============================================================================

from hostkeeper_wire import Version

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry, Named
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.force import ForceRecord
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import MarksEdit, OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import OpsStore, Write

from hostkeeper_coordinator_fleet.consts import CI


struct _Ends(MarksEdit):
    """The edit that takes the force of `version`'s service unless it is of `version`."""

    var version: Version
    var ended: Optional[ForceRecord]

    def __init__(out self, var version: Version):
        self.version = version^
        self.ended = Optional[ForceRecord]()

    def edit(mut self, mut marks: ServiceOps):
        if marks.force and marks.force.value().version != self.version:
            self.ended = marks.force.take()


def end[
    A: AuditBy
](
    mut state: OpsState,
    group: Optional[GroupName],
    service: String,
    version: Version,
    actor: A,
    set_by: String,
) -> Optional[AuditEntry]:
    """Ends the standing force of `service` in `state` as `end_by_setter` does, and answers the audit entry of the end; none
    when no force of another version stands. A force of a service made for a host group stands in the group."""
    var ends = _Ends(version.copy())
    if not group:
        var found = state.services.get(service)
        if found:
            var marks = found.take()
            ends.edit(marks)
            _ = state.services.insert(service, marks^)
    else:
        state.edit_marks_in(group, service, ends)
    if not ends.ended:
        return Optional[AuditEntry]()
    var entry = AuditEntry.of(actor, String("force_ended"))
    entry.service = Optional[String](service.copy())
    if group:
        entry.host_group = Optional[String](group.value().as_str())
    entry.reason = Optional[String](
        String(version, " set by ", set_by, "; the force to ", ends.ended.value().version, " ends")
    )
    return Optional[AuditEntry](entry^)


def end_by_setter[
    B: Backend, A: AuditBy
](ops: OpsStore[B], service: String, version: Version, actor: A, set_by: String) raises OpsError -> Bool:
    """`end_by_ci` for any setter of the desired version: the audit entry `force_ended` is by `actor`, and its reason says
    the version was set by `set_by`. Written first; answers whether a force ended. Raises `OpsError` when the ops state could
    not be written: the force stands."""
    var open = ops.open_change(Write.BEFORE_MEMORY)
    var entry = end(open.state, Optional[GroupName](), service, version, actor, set_by)
    if not entry:
        ops.abandon(open^)
        return False
    _ = ops.land(open^, entry.take())
    return True


def end_by_ci[B: Backend](ops: OpsStore[B], service: String, version: Version, workflow: String) raises OpsError -> Bool:
    """Ends the force of `service` when CI has set a version other than the one forced, `version`, in the run of `workflow`:
    written first, audited as CI's (`force_ended`). Answers whether a force ended. Raises `OpsError`: the ops state could not
    be written; the force stands."""
    return end_by_setter(ops, service, version, Named(String(CI)), workflow)
