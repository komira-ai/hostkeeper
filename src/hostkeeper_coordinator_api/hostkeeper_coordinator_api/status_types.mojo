# =============================================================================
# status_types.mojo -- what an operator reads of the coordinator: the types of `GET /v1/status` and of `Releases.Status`.
# =============================================================================
#
# The port of the types of crates/hostkeeper-coordinator/src/status.rs. The fields the Rust marks `serde(skip)` (`order`, `plan`,
# `unheard`, `groups`) are real fields here: `Releases.Status` reads them, and `status_json.mojo` never writes them.
#
# Differences from the Rust:
#   * A desired state is held twice: `desired` is the decision's `Desired` (what `Releases.Status` maps), and `desired_json` is the
#     text serde writes for the store's `Desired`, which `status_json.mojo` copies (the decision's `Desired` does not keep the order
#     of the roles, or the release index record, that the bytes of the status carry).
#   * `extras_dropped` is a map by the name of the fact, with the names the Rust holds as `&'static str`.
#   * `server_certificate` is not held: it is the enrollment's, which the programs of step H14 serve.
# =============================================================================

from hostkeeper_coordinator_fleet.converge_types import Convergence, RoleCounts
from hostkeeper_coordinator_fleet.membership import Member, Membership
from hostkeeper_coordinator_fleet.retries import Outstanding
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.ordered import SMap
from hostkeeper_proto.rollouts import RolloutPlan
from hostkeeper_wire import Heartbeat


struct AgentStatus(Copyable, Equatable, Movable):
    """The agent of a host: what its heartbeat's `agent` said, and, for an agent that predates the field, only the name it is
    counted under."""

    var name: String
    """The agent's name."""
    var version: Optional[String]
    """The agent's version; none when the heartbeat did not say."""

    def __init__(out self, var name: String, var version: Optional[String]):
        self.name = name^
        self.version = version^

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.version == other.version

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct HostStatus(Copyable, Movable):
    """One host in the status."""

    var node_id: String
    """The node id from its certificate."""
    var agent: AgentStatus
    var role: String
    """The host role from its certificate."""
    var live: Bool
    """Heartbeated within the down limit."""
    var up: Bool
    """Live, healthy and not updating."""
    var holds_slot: Bool
    """Holds an update slot for the service."""
    var silent_secs: UInt64
    """Whole seconds since its last heartbeat."""
    var beat: Heartbeat
    """What it last said, with no `agent` (the status says it as `agent`)."""

    def __init__(
        out self,
        var node_id: String,
        var agent: AgentStatus,
        var role: String,
        live: Bool,
        up: Bool,
        holds_slot: Bool,
        silent_secs: UInt64,
        var beat: Heartbeat,
    ):
        self.node_id = node_id^
        self.agent = agent^
        self.role = role^
        self.live = live
        self.up = up
        self.holds_slot = holds_slot
        self.silent_secs = silent_secs
        self.beat = beat^


struct ServiceHostStatus(Copyable, Movable):
    """One host in the status of a service: the host as that service sees it, and why it is not ordered."""

    var host: HostStatus
    var hold: Optional[String]
    """The rule that holds an order back (`up_to_date`, `no_slot`, ...); none when the host would be ordered at its next heartbeat."""
    var held_on_bad_version: Bool
    """An operator holds the pair and the host runs a version marked bad."""
    var order: Optional[Outstanding]
    """The order the host was given and has not answered; not written by the JSON status."""

    def __init__(out self, var host: HostStatus, var hold: Optional[String], held_on_bad_version: Bool, var order: Optional[Outstanding]):
        self.host = host^
        self.hold = hold^
        self.held_on_bad_version = held_on_bad_version
        self.order = order^


struct UnheardHost(Copyable, Movable):
    """A node a service places that it has no heartbeat of; `Releases.Status` shows it among the hosts of the service."""

    var node_id: String
    var role: String
    var live: Bool
    var membership: Membership
    var excluded_reason: Optional[String]
    """The operator's reason, when the host is excluded from the service."""
    var hold: Optional[String]

    def __init__(
        out self,
        var node_id: String,
        var role: String,
        live: Bool,
        membership: Membership,
        var excluded_reason: Optional[String],
        var hold: Optional[String],
    ):
        self.node_id = node_id^
        self.role = role^
        self.live = live
        self.membership = membership
        self.excluded_reason = excluded_reason^
        self.hold = hold^


struct ServiceStatus(Copyable, Movable):
    """One service in the status."""

    var desired: Optional[Desired]
    """Its desired state, if one was ever set."""
    var desired_json: Optional[String]
    """The text serde writes for that desired state (`status_json.mojo` copies it)."""
    var roles: List[RoleCounts]
    var hosts: List[ServiceHostStatus]
    var members: List[Member]
    """The nodes the service does not count; not written while there are none."""
    var up: Int
    var slots_held: Int
    var convergence: Convergence
    var plan: Optional[RolloutPlan]
    """Its update plan for the desired version; filled by `Releases.Status`, not written by the JSON status."""
    var unheard: List[UnheardHost]
    """The nodes the service places and has no heartbeat of; filled by `Releases.Status`, not written by the JSON status."""

    def __init__(out self, var convergence: Convergence):
        """A service with nothing in it but its convergence."""
        self.desired = Optional[Desired]()
        self.desired_json = Optional[String]()
        self.roles = List[RoleCounts]()
        self.hosts = List[ServiceHostStatus]()
        self.members = List[Member]()
        self.up = 0
        self.slots_held = 0
        self.convergence = convergence^
        self.plan = Optional[RolloutPlan]()
        self.unheard = List[UnheardHost]()


struct GroupStatus(Copyable, Movable):
    """The status of a package in a host group (a pair `Releases.Status` answers with a host group)."""

    var group: GroupName
    var package: String
    var status: ServiceStatus

    def __init__(out self, var group: GroupName, var package: String, var status: ServiceStatus):
        self.group = group^
        self.package = package^
        self.status = status^


struct Status(Copyable, Movable):
    """What an operator reads."""

    var desired: Optional[Desired]
    """The desired state of the legacy service, if there is one and one was ever set."""
    var desired_json: Optional[String]
    """The text serde writes for that desired state."""
    var services: SMap[Desired]
    """The desired state of every service, by name."""
    var services_json: SMap[String]
    """The text serde writes for each of `services`."""
    var quiet: Bool
    """Within the quiet period: the coordinator orders nothing."""
    var services_dropped: UInt64
    """Heartbeats since the start whose `services` list was bad and was dropped."""
    var extras_dropped: SMap[UInt64]
    """Heartbeats since the start whose optional fact was bad, by the fact's name; not written while empty."""
    var hosts: List[HostStatus]
    """Every host of the legacy service (none without one)."""
    var per_service: SMap[ServiceStatus]
    var groups: Optional[List[GroupStatus]]
    """With host groups, every pair of a group and a package it lists; not written by the JSON status."""
    var ops: OpsState
    """What operators changed, without its defaults; not written while empty."""
    var commit: String

    def __init__(out self, var commit: String):
        """A status of an empty coordinator."""
        self.desired = Optional[Desired]()
        self.desired_json = Optional[String]()
        self.services = SMap[Desired]()
        self.services_json = SMap[String]()
        self.quiet = False
        self.services_dropped = 0
        self.extras_dropped = SMap[UInt64]()
        self.hosts = List[HostStatus]()
        self.per_service = SMap[ServiceStatus]()
        self.groups = Optional[List[GroupStatus]]()
        self.ops = OpsState()
        self.commit = commit^
