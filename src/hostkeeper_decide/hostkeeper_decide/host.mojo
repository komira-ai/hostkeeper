# =============================================================================
# host.mojo -- what the fleet keeps of a host: the last heartbeat of one service, and the node.
# =============================================================================
#
# The port of `Host` and `Node` of crates/hostkeeper-coordinator/src/fleet.rs, the methods
# `Host` has in silent.rs (`is_lost`, `is_updating`, `is_promoting`, `holds_slot_at`,
# `failed_unhealthy`), `runs_itself` of agent_service.rs and `refused_as_update` of
# force_rollback.rs. A time is a count of seconds since the coordinator started.
# =============================================================================

from hostkeeper_wire import (
    Agent,
    Health,
    Heartbeat,
    ORDER_FEATURE,
    Outcome,
    Platform,
    UpdateResult,
    Version,
    host_order,
)

from hostkeeper_decide.consts import BELOW_RUNNING, DOWN_AFTER, SILENT_UPDATE_AFTER, sat_sub
from hostkeeper_decide.ordered import SMap


struct Host(Copyable, Movable):
    """The last heartbeat of one service from one host, and when it came (coordinator time)."""

    var role: String
    """The role the host was recorded under (fleet.rs `Host.role`, read by `role_name`)."""
    var beat: Heartbeat
    """The heartbeat."""
    var seen: Int
    """When it came."""

    def __init__(out self, var role: String, var beat: Heartbeat, seen: Int):
        self.role = role^
        self.beat = beat^
        self.seen = seen

    def role_name(self) -> String:
        """The role the host was recorded under."""
        return self.role.copy()

    def is_live(self, now: Int) -> Bool:
        """Whether the host has been heard from within `DOWN_AFTER` at `now`."""
        return sat_sub(now, self.seen) < DOWN_AFTER

    def is_up(self, now: Int) -> Bool:
        """Whether the host is live, healthy, not updating and not waiting for a promotion."""
        return (
            self.is_live(now)
            and self.beat.health == Health.HEALTHY
            and not self.beat.updating
            and not self.beat.promotion_pending
        )

    def holds_slot(self) -> Bool:
        """Whether the host holds an update slot as of the beat itself (silence of zero)."""
        return self.holds_slot_at(self.seen)

    def is_lost(self, now: Int) -> Bool:
        """Whether the host has been silent for `SILENT_UPDATE_AFTER` or more at `now`: its last word of an update
        running holds nothing."""
        return sat_sub(now, self.seen) >= SILENT_UPDATE_AFTER

    def is_updating(self, now: Int) -> Bool:
        """Whether the host's last word is an update of the service running, and still holds at `now`."""
        return Bool(self.beat.updating) and not self.is_lost(now)

    def is_promoting(self, now: Int) -> Bool:
        """Whether the host's last word is that it waits for the promotion of its update, and still holds at `now`."""
        return self.beat.promotion_pending and not self.is_lost(now)

    def holds_slot_at(self, now: Int) -> Bool:
        """Whether an update running, its promotion pending, or a failure while not healthy holds the host's slot at
        `now`; the first two only while the host is not lost."""
        return self.is_updating(now) or self.is_promoting(now) or self.failed_unhealthy()

    def failed_unhealthy(self) -> Bool:
        """Whether the host's last update failed and it is neither healthy nor absent."""
        if not self.beat.last_update:
            return False
        if self.beat.last_update.value().outcome != Outcome.FAILED:
            return False
        return self.beat.health != Health.HEALTHY and self.beat.health != Health.ABSENT


struct Node(Copyable, Movable):
    """A host as heard on any heartbeat: one per host, for every service together (fleet.rs `Node`). The fields of
    the Rust node that no decision reads (`trusted_root`, `sent_unix`, `cert_not_after_unix`, `last_renew_error`,
    `skewed_beats` and `maintenance`) are not here."""

    var role: String
    """The role of the host."""
    var features: List[String]
    """The features its agent announced."""
    var agent: Optional[Agent]
    """The agent that sent the last beat."""
    var platform: Platform
    """The host's platform."""
    var seen: Int
    """When its last beat came."""
    var announced: SMap[Health]
    """Per service name, the health the last beat listed (the legacy service is the top level)."""

    def __init__(out self, var role: String, platform: Platform, seen: Int):
        """A node of `role` with no features, no agent and nothing announced."""
        self.role = role^
        self.features = List[String]()
        self.agent = Optional[Agent]()
        self.platform = platform
        self.seen = seen
        self.announced = SMap[Health]()

    def is_live(self, now: Int) -> Bool:
        """Whether the node has been heard from within `DOWN_AFTER` at `now`."""
        return sat_sub(now, self.seen) < DOWN_AFTER

    def has_feature(self, feature: String) -> Bool:
        """Whether the agent announced `feature`."""
        for i in range(len(self.features)):
            if self.features[i] == feature:
                return True
        return False


def runs_itself(node: Node, service: String) -> Bool:
    """Whether the node runs `service` as its agent: its agent announced `ORDER_FEATURE` and names itself `service`
    (agent_service.rs)."""
    if not node.has_feature(String(ORDER_FEATURE)):
        return False
    if not node.agent:
        return False
    return node.agent.value().name.as_str() == service


def refused_as_update(report: UpdateResult, running: Version) -> Bool:
    """Whether the failed `report` is a daemon's refusal (`below_running`) of an `update` to a version below
    `running`: no failure of the version (force_rollback.rs)."""
    if host_order(report.target.as_str(), running.as_str()) >= 0:
        return False
    if not report.reason:
        return False
    return report.reason.value().as_str() == String(BELOW_RUNNING)
