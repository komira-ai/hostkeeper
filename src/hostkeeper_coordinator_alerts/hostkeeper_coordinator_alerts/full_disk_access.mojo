# =============================================================================
# full_disk_access.mojo -- what a Mac's last gRPC heartbeat said of its Full Disk Access grant.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/full_disk_access.rs: whether a Mac's daemon could list the directory only the grant
# allows (`HeartbeatRequest.full_disk_access`). Kept per host in memory, and shown by `Hosts.Get` and `Hosts.List` as
# `Host.full_disk_access` (`show_full_disk_access`).
#
# A host that reports `NOT_GRANTED` or `UNDETERMINED` is shown as that: nothing is hidden or turned into an alert. A heartbeat from
# a daemon that predates the field says `UNSPECIFIED`, and so does one that carries a state this coordinator does not know (a value
# a later daemon sends); both are shown as unknown, never as granted. The JSON route is frozen and carries none, so a host that
# beats only over it is unknown. Each gRPC heartbeat replaces what the one before said. Like the rest of a host's last heartbeat,
# the state is not stored: a restarted coordinator shows none until the host's next heartbeat.
#
# Differences from the Rust:
# - The states are a struct the caller holds (`Reported`), where the Rust keeps them in its `Fleet`; the retirement of a host forgets
#   them through `forget_host` (host_reports.mojo). The assembly of `Hosts.List` and `Hosts.Get` is step H11's.
# - A state is a number of the enum (`FullDiskAccess`); one this release does not know reads as `UNSPECIFIED`, as prost's accessor
#   reads it.
# =============================================================================

from hostkeeper_proto.agent import FullDiskAccess, HeartbeatRequest
from hostkeeper_proto.operator import Host as ProtoHost
from hostkeeper_wire import HostId, Identity

from hostkeeper_coordinator_alerts.host_map import HostMap


def known_state(state: FullDiskAccess) -> FullDiskAccess:
    """`state`, or `UNSPECIFIED` when its number is none this release knows (prost's `full_disk_access()`)."""
    var number = Int(state.value)
    if number < FullDiskAccess.FULL_DISK_ACCESS_GRANTED or number > FullDiskAccess.FULL_DISK_ACCESS_UNDETERMINED:
        return FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_UNSPECIFIED)
    return state


struct Reported(Copyable, Movable):
    """The Full Disk Access state each host last reported, for the hosts that reported one."""

    var states: HostMap[Int]

    def __init__(out self):
        self.states = HostMap[Int]()

    def of(self, id: HostId) -> FullDiskAccess:
        """The state `id` last reported; `UNSPECIFIED` for a host that reported none."""
        var held = self.states.get(id.as_str())
        if held:
            return FullDiskAccess(held.value())
        return FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_UNSPECIFIED)

    def note(mut self, id: HostId, state: FullDiskAccess):
        """Keeps `state` as what `id` last reported."""
        self.states.put(id.as_str(), Int(state.value))

    def forget(mut self, id: HostId):
        """Forgets the state of `id`."""
        _ = self.states.forget(id.as_str())


def hear_full_disk_access(mut reported: Reported, who: Identity, request: HeartbeatRequest):
    """Notes the state a heartbeat over gRPC from `who` carries: `UNSPECIFIED` (which includes a number this release does not know)
    forgets the host, any other state is kept in place of the one before."""
    var state = known_state(request.full_disk_access)
    if state == FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_UNSPECIFIED):
        reported.forget(who.host_id)
    else:
        reported.note(who.host_id, state)


def show_full_disk_access(reported: Reported, id: HostId, mut host: ProtoHost):
    """Fills in `host`, as `Hosts.List` and `Hosts.Get` make it for the host `id`, with the state `id` last reported, or
    `UNSPECIFIED`."""
    host.full_disk_access = reported.of(id)
