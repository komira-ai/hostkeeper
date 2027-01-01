# =============================================================================
# running.mojo -- what each host runs, as its daemon said in its last heartbeat (packages-native.md, section 10.6).
# =============================================================================
#
# The port of `Kept`, `said` and `Coordinator::note_running` of crates/hostkeeper-coordinator/src/running.rs: the daemon's
# name and version, and each service that is not absent with its version, the installer it runs from and the version it is
# updating to, if any. The coordinator keeps the last record of each host it heard (`Kept`), replaced by every heartbeat,
# with the time of the heartbeat it was taken from by the coordinator's clock.
#
# A service's installer is `hostkeeper-archive` for a daemon that did not announce `target-v1`; for one that did, and whose
# installers the coordinator has read over gRPC since it started, the one it named for the service, else
# `hostkeeper-archive`; for one that did and whose installers were not read (it beats over the JSON route), the one the
# host's last record held for the service, else empty: not known.
#
# Not here, the gRPC report's: `services_of`, `unheard`, `show_running` and `page_hosts` make a `Host` message for `Hosts.List`
# and `Hosts.Get` out of these records and the host's enrollment (steps H10 and H11), and `enrolled_ids` reads the enrollment.
#
# Differences from the Rust: `HostRunning` and `RunningService` are the types of the enrollment store in the Rust
# (`hostkeeper_enrollment::enroll`); here they are defined in this file, and the enrollment package's `RunningReport` and
# `ServiceReport` (rows.mojo) are the ones its store keeps; `note_running` takes whether the coordinator has an enrollment
# (`enrolled`) where the Rust asks its own, and times are whole seconds.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_wire import Health, Heartbeat, HostId, ServiceBeat, Version

from hostkeeper_decide.consts import ARCHIVE_INSTALLER, TARGET_FEATURE
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap


struct RunningService(Copyable, Equatable, Movable, Writable):
    """One service a host runs."""

    var service: String
    """The service."""
    var version: String
    """The version it runs."""
    var installer: String
    """The installer it runs from; empty when not known."""
    var updating: Optional[String]
    """The version it is updating to, if it is."""

    def __init__(
        out self, var service: String, var version: String, var installer: String, var updating: Optional[String]
    ):
        self.service = service^
        self.version = version^
        self.installer = installer^
        self.updating = updating^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.service == other.service
            and self.version == other.version
            and self.installer == other.installer
            and self.updating == other.updating
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.service, " ", self.version, " ", self.installer)


struct HostRunning(Copyable, Equatable, Movable, Writable):
    """What a host runs: its daemon, and each service that is not absent."""

    var agent_name: String
    """The daemon's name; empty when its heartbeat named none."""
    var agent_version: String
    """The daemon's version; empty when its heartbeat named none."""
    var services: List[RunningService]
    """The services, by name."""

    def __init__(out self, var agent_name: String, var agent_version: String, var services: List[RunningService]):
        self.agent_name = agent_name^
        self.agent_version = agent_version^
        self.services = services^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.agent_name == other.agent_name
            and self.agent_version == other.agent_version
            and self.services == other.services
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.agent_name, " ", self.agent_version, ": ", len(self.services), " services")


struct Record(Copyable, Movable):
    """The record of a host and the time of the heartbeat it was taken from."""

    var running: HostRunning
    """What the host runs."""
    var at: Int
    """When the heartbeat came, by the coordinator's clock."""

    def __init__(out self, var running: HostRunning, at: Int):
        self.running = running^
        self.at = at


struct _Seen(Movable):
    var mutex: SpinMutex
    var records: SMap[Record]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.records = SMap[Record]()


struct Kept(Copyable, Movable):
    """The last record of what each host heard runs, and the time of the heartbeat it was taken from, by the coordinator's
    clock. The records are in memory under their own lock, which holds nothing else and is unlocked on every path; a copy
    is another handle to the same records."""

    var _seen: ArcPointer[_Seen]

    def __init__(out self):
        self._seen = ArcPointer[_Seen](_Seen())

    def note(self, id: HostId, var running: HostRunning, at: Int):
        """Replaces the record of `id`, taken from its heartbeat at `at`."""
        self._seen[].mutex.lock()
        self._seen[].records.put(id.as_str(), Record(running^, at))
        self._seen[].mutex.unlock()

    def of(self, id: HostId) -> Optional[Record]:
        """The record of `id` and the time of the heartbeat it was taken from, if the host was heard."""
        self._seen[].mutex.lock()
        var out = self._seen[].records.get(id.as_str())
        self._seen[].mutex.unlock()
        return out^

    def forget(self, id: HostId):
        """Forgets `id`: the host was released."""
        self._seen[].mutex.lock()
        _ = self._seen[].records.remove(id.as_str())
        self._seen[].mutex.unlock()


def _before_installer(before: Optional[HostRunning], name: String) -> String:
    """The installer the host's last record held for `name`; empty when it held none."""
    if not before:
        return String()
    var held = before.value().services.copy()
    for i in range(len(held)):
        if held[i].service == name:
            return held[i].installer.copy()
    return String()


def _installer(fleet: Fleet, id: HostId, target: Bool, name: String, before: Optional[HostRunning]) -> String:
    """The installer the host `id` runs `name` with: a daemon that names none runs it from archives."""
    if not target:
        return String(ARCHIVE_INSTALLER)
    if fleet.picks.listed(id.as_str()):
        var named = fleet.picks.running(id.as_str(), name)
        if named:
            return named.take()
        return String(ARCHIVE_INSTALLER)
    return _before_installer(before, name)


def _running_of(
    name: String, version: Version, health: Health, updating: Optional[Version], installer: String
) -> Optional[RunningService]:
    if health == Health.ABSENT:
        return Optional[RunningService]()
    var to = Optional[String]()
    if updating:
        to = Optional[String](updating.value().as_str())
    return Optional[RunningService](RunningService(name.copy(), version.as_str(), installer.copy(), to^))


def said(
    fleet: Fleet,
    id: HostId,
    beat: Heartbeat,
    announced: List[ServiceBeat],
    legacy: Optional[String],
    before: Optional[HostRunning],
) -> HostRunning:
    """What `beat` of `id` says the host runs: its daemon, and the legacy service (when `legacy` names one) and each of
    `announced` that is not absent, by name. `before` is the record the host had."""
    var target = False
    for i in range(len(beat.agent_features)):
        if beat.agent_features[i] == String(TARGET_FEATURE):
            target = True
    var services = List[RunningService]()
    if legacy:
        var top = _running_of(
            legacy.value(), beat.version, beat.health, beat.updating, _installer(fleet, id, target, legacy.value(), before)
        )
        if top:
            services.append(top.take())
    for i in range(len(announced)):
        var one = _running_of(
            announced[i].name,
            announced[i].version,
            announced[i].health,
            announced[i].updating,
            _installer(fleet, id, target, announced[i].name, before),
        )
        if one:
            services.append(one.take())
    # A stable sort by name, as `sort_by` is.
    for i in range(1, len(services)):
        var j = i
        while j > 0 and services[j].service < services[j - 1].service:
            var held = services[j].copy()
            services[j] = services[j - 1].copy()
            services[j - 1] = held^
            j -= 1
    var agent_name = String()
    var agent_version = String()
    if beat.agent:
        agent_name = beat.agent.value().name.as_str()
        agent_version = beat.agent.value().version.as_str()
    return HostRunning(agent_name^, agent_version^, services^)


def note_running(
    fleet: Fleet,
    kept: Kept,
    id: HostId,
    beat: Heartbeat,
    announced: List[ServiceBeat],
    legacy: Optional[String],
    keep: Bool,
    enrolled: Bool,
    now: Int,
) -> Optional[HostRunning]:
    """Notes what the heartbeat `beat` of `id` (`announced` its services, `legacy` the legacy service its top level is)
    says the host runs: it replaces the record kept for the host, and with enrollment, when `keep` is set (the host is
    ordered), it is the record to keep with the host's enrollment, which the caller writes once the heartbeat's decision is
    over: a duplicate host's heartbeats come from two daemons, and a retiring host's enrollment is not written for. `fleet`
    is the one the caller reads, for the installers the host's daemon said over gRPC; `now` is the heartbeat's time by the
    coordinator's clock."""
    var before = Optional[HostRunning]()
    var record = kept.of(id)
    if record:
        before = Optional[HostRunning](record.value().running.copy())
    var running = said(fleet, id, beat, announced, legacy, before)
    var out = Optional[HostRunning]()
    if keep and enrolled:
        out = Optional[HostRunning](running.copy())
    kept.note(id, running^, now)
    return out^
