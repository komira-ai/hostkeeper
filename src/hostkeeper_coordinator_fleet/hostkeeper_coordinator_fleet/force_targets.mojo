# =============================================================================
# force_targets.mojo -- the refusal of `Releases.Force` and the targets of a force request, checked.
# =============================================================================
#
# The port of `targets_of` of crates/hostkeeper-coordinator/src/force.rs, and of the `From<UnknownTarget>` and
# `From<WriteError>` of the `ReleasesRefusal` that force.rs and group_force.rs write. A fleet target must confirm the
# service by name, a role must be a role name, a host list must name one host at least, each a node id; the hosts are
# kept sorted and once each.
#
# Differences from the Rust: a refusal is raised as a `ForceRefused`, which holds the number of the proto enum's value
# (`ReleasesRefusal`), where the Rust returns the enum; the request is the proto message, its `targets` oneof read through
# the case the generated struct keeps.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_proto.operator import ForceRequest, ReleasesRefusal
from hostkeeper_wire import HostId, RoleName

from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.force import ForceTargets
from hostkeeper_coordinator_store.write_record import WriteError

from hostkeeper_decide.ordered import SSet


struct ForceRefused(Copyable, Movable, Writable):
    """Why `Releases.Force` refused a call: the number of the `ReleasesRefusal` it answers."""

    var number: Int

    def __init__(out self, number: Int):
        self.number = number

    def refusal(self) -> ReleasesRefusal:
        """The refusal as the proto enum."""
        return ReleasesRefusal(self.number)

    def token(self) -> String:
        """The refusal as the operator reads it: the name of the enum without its prefix, in lower case
        (`audit_unavailable`)."""
        var name = String(self.refusal().json_name())
        var prefix = String("RELEASES_REFUSAL_")
        var cut = 0
        if name.startswith(prefix):
            cut = prefix.byte_length()
        var rest = name[byte=cut : name.byte_length()]
        return String(rest).lower()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.token())


def refused(number: Int) -> ForceRefused:
    """The refusal `number` of `ReleasesRefusal`."""
    return ForceRefused(number)


def refusal_of_write(why: WriteError) -> ForceRefused:
    """The refusal a write that was not made is answered with (`From<WriteError>` of group_force.rs): `generation_conflict`
    for a generation that was not the one asked, `store_failed` for a store that keeps no record and for one that failed."""
    if why.kind == WriteError.CONFLICT:
        return refused(ReleasesRefusal.RELEASES_REFUSAL_GENERATION_CONFLICT)
    return refused(ReleasesRefusal.RELEASES_REFUSAL_STORE_FAILED)


def refusal_of_ops(why: OpsError) -> ForceRefused:
    """The refusal of a change that could not be written (`From<OpsError> for ReleasesRefusal`): `audit_unavailable` when its
    audit line could not be appended, `store_failed` for any other failure."""
    error["an operator's change could not be written: nothing changed", "hostkeeper_coordinator_fleet.force_targets"](
        Field("why", ArgStr(String(why)))
    )
    if why.kind == OpsError.AUDIT_UNAVAILABLE:
        return refused(ReleasesRefusal.RELEASES_REFUSAL_AUDIT_UNAVAILABLE)
    return refused(ReleasesRefusal.RELEASES_REFUSAL_STORE_FAILED)


def targets_of(service: String, request: ForceRequest) raises ForceRefused -> ForceTargets:
    """The targets of a force request, checked: a fleet target must confirm the service by name (`confirm_mismatch`), a
    role must be a role name, a host list must name one host at least, each a node id (`invalid_request`), as must a
    request that names no targets."""
    if request._oneof0_case == 1:
        if request.fleet.value().confirm_service == service:
            return ForceTargets.fleet()
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_CONFIRM_MISMATCH)
    if request._oneof0_case == 2:
        try:
            return ForceTargets.of_role(RoleName.parse(request.role.value()).name())
        except _:
            raise refused(ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
    if request._oneof0_case == 3:
        var ids = SSet()
        var named = request.hosts.value().node_ids.copy()
        for i in range(len(named)):
            try:
                _ = ids.add(HostId.parse(named[i]).as_str())
            except _:
                raise refused(ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
        if ids.is_empty():
            raise refused(ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
        return ForceTargets.of_hosts(ids.keys())
    raise refused(ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
