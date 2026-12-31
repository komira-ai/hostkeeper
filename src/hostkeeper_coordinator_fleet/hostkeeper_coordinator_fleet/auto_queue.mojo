# =============================================================================
# auto_queue.mojo -- the forces the coordinator orders by itself: their order ids, their queue and their verdicts.
# =============================================================================
#
# The port of `Kind`, `kind_of`, `is_verdict`, `Queued` and `Queue` of crates/hostkeeper-coordinator/src/auto_force.rs
# (docs/design/host-updates.md, section 3.9): the readiness restart, a force of the version the host runs
# (readiness_restart.mojo), and the repair update, a force of the desired version to a host that halted at an older one
# (halt_heal.mojo). Each is audited before it is queued, and is sent once, on the next reply of a transport that carries typed
# orders to a daemon that announced `forced-v1`, after an `abort` and a `clear_record` and before an operator's standing force.
# The order id names the kind and the number of the audit entry: `readiness-restart-<n>` and `repair-<n>`. The id is never
# `force-<generation>`, the id of an operator's force, so a daemon that holds a pin tells the two apart.
#
# The verdict of such an order, the service's `last_update` under its order id, is taken out of the heartbeat before any rule
# reads it (`AutoQueue.take_verdicts`), so it never lifts `failed_here` of a host that failed the desired version, never counts
# toward a rollback, never raises a halt and never becomes the standing verdict. The queue is kept in memory only.
#
# Differences from the Rust:
# - `Queue` is `AutoQueue`, its maps `SMap`s keyed by `pair_key(host id, service)`; `Queued.into_order`, which makes the typed
#   `Order::Force`, is `forced` of orders.mojo, and the audited verdict's map, `audited`, is read and written through
#   `audited_of` and `note_audited`;
# - the audit action of a restart that was not done (`readiness_restart_failed`) is restart_tracker.mojo's.
# =============================================================================

from hostkeeper_wire import Heartbeat, HostId, Outcome, UpdateResult, Version

from hostkeeper_decide.ordered import SMap, pair_first, pair_key, pair_second
from hostkeeper_decide.picks import Ordered

from hostkeeper_coordinator_fleet.restart_tracker import ACTION_FAILED as ACTION_RESTART_FAILED

comptime ACTION_REPAIR_FAILED: StaticString = "repair_force_failed"
"""The audit action of a repair force the host did not do."""

comptime RESTART_PREFIX: StaticString = "readiness-restart-"
"""The prefix of the order id of a readiness restart."""

comptime REPAIR_PREFIX: StaticString = "repair-"
"""The prefix of the order id of a repair force."""


struct Kind(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which of the coordinator's own forces an order is."""

    comptime RESTART: Int = 0
    """A force of the version the host runs."""
    comptime REPAIR: Int = 1
    """A force of the desired version to a host that halted at an older one."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def prefix(self) -> String:
        """The prefix of the order ids of this kind."""
        if self.kind == Self.RESTART:
            return String(RESTART_PREFIX)
        return String(REPAIR_PREFIX)

    def failed(self) -> String:
        """The audit action of a force of this kind the host did not do."""
        if self.kind == Self.RESTART:
            return String(ACTION_RESTART_FAILED)
        return String(ACTION_REPAIR_FAILED)

    def order_id(self, seq: UInt64) -> String:
        """The order id of the force of this kind audited as the entry `seq`."""
        return String(self.prefix(), seq)

    @staticmethod
    def of(text: String) -> Optional[Kind]:
        """The kind the order id `text` is of, when it is `<prefix><digits>`."""
        var kinds = List[Kind]()
        kinds.append(Kind(Self.RESTART))
        kinds.append(Kind(Self.REPAIR))
        for i in range(len(kinds)):
            var prefix = kinds[i].prefix()
            if not text.startswith(prefix):
                continue
            var bytes = text.as_bytes()
            var start = len(prefix.as_bytes())
            if len(bytes) == start:
                continue
            var digits = True
            for j in range(start, len(bytes)):
                if Int(bytes[j]) < 48 or Int(bytes[j]) > 57:
                    digits = False
            if digits:
                return Optional[Kind](kinds[i])
        return Optional[Kind]()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.RESTART:
            writer.write("Restart")
        else:
            writer.write("Repair")


def kind_of(report: UpdateResult) -> Optional[Kind]:
    """The kind of force `report` is the verdict of, if it is of one."""
    if not report.order_id:
        return Optional[Kind]()
    return Kind.of(report.order_id.value().as_str())


def is_verdict(report: UpdateResult) -> Bool:
    """Whether `report` is the verdict of a force the coordinator ordered by itself."""
    return Bool(kind_of(report))


struct Queued(Copyable, Movable):
    """A force queued for a host and a service."""

    var version: Version
    """The version forced."""
    var ordered: Ordered
    """What the pick found for the host at that version."""
    var halt_generation: UInt64
    """The halt generation the order carries."""
    var order_id: String
    """The order id."""

    def __init__(out self, var version: Version, var ordered: Ordered, halt_generation: UInt64, var order_id: String):
        self.version = version^
        self.ordered = ordered^
        self.halt_generation = halt_generation
        self.order_id = order_id^


struct Taken(Copyable, Movable):
    """A queued force taken for sending: the service and the force."""

    var service: String
    var force: Queued

    def __init__(out self, var service: String, var force: Queued):
        self.service = service^
        self.force = force^


struct AutoVerdict(Copyable, Movable):
    """A verdict taken out of a heartbeat: the service, the report and the kind of force."""

    var service: String
    var report: UpdateResult
    var kind: Kind

    def __init__(out self, var service: String, var report: UpdateResult, kind: Kind):
        self.service = service^
        self.report = report^
        self.kind = kind


struct AutoQueue(Copyable, Movable):
    """The forces of the coordinator's own that wait to be sent, and the order id of the last verdict audited as failed for
    each host and service. Kept in memory only."""

    var _queued: SMap[Queued]
    var _audited: SMap[String]

    def __init__(out self):
        self._queued = SMap[Queued]()
        self._audited = SMap[String]()

    def is_queued(self, id: HostId, service: String) -> Bool:
        """Whether a force waits for the host `id` and `service`."""
        return self._queued.contains(pair_key(id.as_str(), service))

    def push(mut self, id: HostId, service: String, var force: Queued):
        """Queues `force` for the host `id` and `service`, in place of one that waits."""
        self._queued.put(pair_key(id.as_str(), service), force^)

    def drop_queued(mut self, id: HostId):
        """Drops every force queued for the host `id`: its last heartbeat cannot carry one."""
        var host = id.as_str()
        for key in self._queued.keys():
            if pair_first(key) == host:
                _ = self._queued.remove(key)

    def take(mut self, id: HostId) -> Optional[Taken]:
        """Takes the force queued for the host `id`, the first by service name: the service and the force. Taken, it is not
        sent again."""
        var host = id.as_str()
        for i in range(len(self._queued)):
            var key = self._queued.key_at(i)
            if pair_first(key) == host:
                var force = self._queued.value_at(i)
                _ = self._queued.remove(key)
                return Optional[Taken](Taken(pair_second(key), force^))
        return Optional[Taken]()

    def audited_of(self, id: HostId, service: String) -> Optional[String]:
        """The order id of the last verdict audited as failed for the host `id` and `service`."""
        return self._audited.get(pair_key(id.as_str(), service))

    def note_audited(mut self, id: HostId, service: String, var order_id: String):
        """Notes that the verdict of the order `order_id` of `service` on the host `id` was audited as failed."""
        self._audited.put(pair_key(id.as_str(), service), order_id^)

    @staticmethod
    def take_verdicts(mut beat: Heartbeat) -> List[AutoVerdict]:
        """Takes the verdict of a force of the coordinator's own out of each service entry of `beat`, so that no rule reads
        it, and answers each, with its service and the kind of the force."""
        var out = List[AutoVerdict]()
        if not beat.services:
            return out^
        for i in range(len(beat.services.value())):
            var last = beat.services.value()[i].last_update.copy()
            if not last or not is_verdict(last.value()):
                continue
            var report = last.take()
            beat.services.value()[i].last_update = Optional[UpdateResult]()
            var kind = kind_of(report).value()
            out.append(AutoVerdict(beat.services.value()[i].name.copy(), report^, kind))
        return out^
