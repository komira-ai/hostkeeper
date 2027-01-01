# =============================================================================
# remote_login_probe.mojo -- the Remote Login probe a Mac's daemon runs at its start and reports in every heartbeat after it.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/remote_login_probe.rs: the commands a Mac's daemon ran as root under launchd to learn
# whether it can turn on Remote Login without Full Disk Access, each with its exit code and output
# (`HeartbeatRequest.remote_login_probe`).
#
# The coordinator keeps the last probe of each host that keeps the rules of `RemoteLoginProbe` (`keeps_rules`), in memory, and
# `Hosts.List` and `Hosts.Get` show it in the host's heartbeat (`show_remote_login_probe`). A probe that breaks a rule is counted and
# logged as a dropped fact, and the one read before is kept; a heartbeat with none leaves the one kept as it is (a daemon sends none
# until its probe is done). Nothing decides on it. After a restart the coordinator holds none until the host's next heartbeat, which
# carries it again.
#
# Differences from the Rust:
# - The probes are a struct the caller holds (`Probes`), where the Rust keeps them in its `Fleet`; the retirement of a host forgets
#   them through `forget_host` (host_reports.mojo). The assembly of `Hosts.List` and `Hosts.Get` is step H11's.
# =============================================================================

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_proto.agent import HeartbeatRequest, ProbeStep, RemoteLoginProbe
from hostkeeper_proto.operator import Host as ProtoHost
from hostkeeper_wire import HostId, Identity

from hostkeeper_coordinator_fleet.core import Core

from hostkeeper_coordinator_alerts.health_bounds import MAX_PROBE_ARGS, MAX_PROBE_STEPS, MAX_PROBE_TEXT
from hostkeeper_coordinator_alerts.host_map import HostMap
from hostkeeper_coordinator_alerts.host_show import ensure_heartbeat

comptime FACT: StaticString = "remote_login_probe"
"""The name the probe is counted under when it is dropped."""

comptime MAX_STEP_NAME: Int = 64
"""The most bytes of a step's name."""


struct Probes(Copyable, Movable):
    """The last Remote Login probe each host reported that kept the rules."""

    var probes: HostMap[RemoteLoginProbe]

    def __init__(out self):
        self.probes = HostMap[RemoteLoginProbe]()

    def of(self, id: HostId) -> Optional[RemoteLoginProbe]:
        """The last probe kept of `id`; none when none is."""
        return self.probes.get(id.as_str())

    def note(mut self, id: HostId, var probe: RemoteLoginProbe):
        """Keeps `probe` as the last of `id`."""
        self.probes.put(id.as_str(), probe^)

    def forget(mut self, id: HostId):
        """Forgets the probe of `id`."""
        _ = self.probes.forget(id.as_str())


def keeps_rules(probe: RemoteLoginProbe) -> Bool:
    """Whether `probe` keeps the rules: at most 24 steps, each of which keeps the rules of a step."""
    if len(probe.steps) > MAX_PROBE_STEPS:
        return False
    for i in range(len(probe.steps)):
        if not _step_keeps_rules(probe.steps[i]):
            return False
    return True


def _step_keeps_rules(step: ProbeStep) -> Bool:
    """Whether a step's name is 1 to 64 bytes of lower-case letters, digits and `_`, its argv at most 8 entries, and every entry
    of it and its stdout, stderr and error text at most 4096 bytes (bytes, not characters)."""
    var name = step.name.as_bytes()
    if len(name) < 1 or len(name) > MAX_STEP_NAME:
        return False
    for i in range(len(name)):
        var b = Int(name[i])
        if not ((b >= 97 and b <= 122) or (b >= 48 and b <= 57) or b == 95):
            return False
    if len(step.argv) > MAX_PROBE_ARGS:
        return False
    for i in range(len(step.argv)):
        if step.argv[i].byte_length() > MAX_PROBE_TEXT:
            return False
    return (
        step.stdout.byte_length() <= MAX_PROBE_TEXT
        and step.stderr.byte_length() <= MAX_PROBE_TEXT
        and step.error.byte_length() <= MAX_PROBE_TEXT
    )


def hear_remote_login_probe[
    B: Backend
](core: Core[B], mut probes: Probes, who: Identity, request: HeartbeatRequest):
    """Notes the probe a heartbeat over gRPC from `who` carries: none leaves the one kept as it is; one that breaks a rule is
    counted and logged as a dropped fact (`FACT`) and the one kept before stays; else it is kept in place of the one before."""
    if not request.remote_login_probe:
        return
    ref probe = request.remote_login_probe.value()
    if not keeps_rules(probe):
        _ = core.note_extras_dropped(who, "the remote login probe breaks a rule", [String(FACT)])
        return
    probes.note(who.host_id, probe.copy())


def show_remote_login_probe(probes: Probes, id: HostId, mut host: ProtoHost):
    """Fills in `host`, as `Hosts.List` and `Hosts.Get` make it for the host `id`, with the last probe kept of it, in its
    heartbeat (a heartbeat of nothing is made when it shows none); a host with no probe is left as it is."""
    var probe = probes.of(id)
    if probe:
        ensure_heartbeat(host)
        host.heartbeat.value().remote_login_probe = probe^
