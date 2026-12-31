# =============================================================================
# clear_record.mojo -- the `clear_record` orders an operator queued, and the verdicts of the ones sent.
# =============================================================================
#
# The port of the types of crates/hostkeeper-coordinator/src/clear_record.rs (docs/design/two-programs.md, section 3.2):
# the feature a daemon announces to be sent a `clear_record`, the audit action and the order id of an accepted call, and
# the `Queue`: the orders waiting for the host's next heartbeat that can carry them, sent once, as an `abort` is; and the
# verdict of the last order each host reported, per service, which `Hosts.Get` shows until the host reports a verdict of
# another order of the service. The call itself (`Hosts.ClearRecord`) is clear_record_call.mojo's.
#
# A verdict of a `clear_record` is no word on any release: it is taken out of the heartbeat before any rule reads it
# (`ClearQueue.take_verdicts`), so the gate's `failed_here`, the update slot, the bake, the halt and the counting read the
# host's standing verdict instead, and it never becomes the standing verdict itself.
#
# Differences from the Rust:
# - the queue is `ClearQueue`, its maps `SMap`s keyed by `pair_key(host id, service)`;
# - `take_verdicts` answers the verdicts as `ClearVerdict`s (a service and its report), where the Rust answers the
#   `(String, Option<UpdateResult>)` pairs of verdict_file's `Heard`.
# =============================================================================

from hostkeeper_wire import Heartbeat, HostId, UpdateResult

from hostkeeper_decide.ordered import SMap, pair_first, pair_key, pair_second

comptime FEATURE: StaticString = "clear-record-v1"
"""The feature a daemon announces to be sent a `clear_record`."""

comptime ACTION: StaticString = "record_cleared"
"""The audit action of an accepted `Hosts.ClearRecord`."""

comptime ORDER_ID_PREFIX: StaticString = "clear-record-"
"""The prefix of every order id `order_id` makes."""


def order_id(seq: UInt64) -> String:
    """The order id of the `clear_record` audited as the entry `seq`."""
    return String(ORDER_ID_PREFIX, seq)


def is_verdict(report: UpdateResult) -> Bool:
    """Whether `report` is the verdict of a `clear_record` order: its order id is one `order_id` makes, `clear-record-` and
    a number."""
    if not report.order_id:
        return False
    var text = report.order_id.value().as_str()
    var prefix = String(ORDER_ID_PREFIX)
    if not text.startswith(prefix):
        return False
    var bytes = text.as_bytes()
    var start = len(prefix.as_bytes())
    if len(bytes) == start:
        return False
    for i in range(start, len(bytes)):
        if Int(bytes[i]) < 48 or Int(bytes[i]) > 57:
            return False
    return True


struct ClearVerdict(Copyable, Movable):
    """A verdict taken out of a heartbeat: the service and the report."""

    var service: String
    var report: UpdateResult

    def __init__(out self, var service: String, var report: UpdateResult):
        self.service = service^
        self.report = report^


struct ClearTaken(Copyable, Movable):
    """A queued order taken for sending: the service and its order id."""

    var service: String
    var order_id: String

    def __init__(out self, var service: String, var order_id: String):
        self.service = service^
        self.order_id = order_id^


struct ClearQueue(Copyable, Movable):
    """The `clear_record` orders queued per host and service, each with its order id, and the verdict of the last one each
    host reported, per service."""

    var _queued: SMap[String]
    var _shown: SMap[UpdateResult]

    def __init__(out self):
        self._queued = SMap[String]()
        self._shown = SMap[UpdateResult]()

    def queued(self, id: HostId, service: String) -> Optional[String]:
        """The order id queued for the host `id` and `service`, if one waits."""
        return self._queued.get(pair_key(id.as_str(), service))

    def queue(mut self, id: HostId, service: String, order_id: String):
        """Queues a `clear_record` of `service` for the host `id` as the order `order_id`, unless one waits for them
        already: the first stands."""
        var key = pair_key(id.as_str(), service)
        if not self._queued.contains(key):
            self._queued.put(key, order_id)

    def shown(self, id: HostId, service: String) -> Optional[UpdateResult]:
        """The verdict of a `clear_record` of `service` that `Hosts.Get` shows for the host `id`."""
        return self._shown.get(pair_key(id.as_str(), service))

    def _take_one(mut self, id: HostId, name: String, mut last: Optional[UpdateResult], mut taken: List[ClearVerdict]):
        var key = pair_key(id.as_str(), name)
        if last and is_verdict(last.value()):
            var report = last.take()
            self._shown.put(key, report.copy())
            taken.append(ClearVerdict(name.copy(), report^))
        elif last:
            _ = self._shown.remove(key)

    def take_verdicts(mut self, id: HostId, legacy: Optional[String], mut beat: Heartbeat) -> List[ClearVerdict]:
        """Takes the verdict of a `clear_record` out of each service entry of `beat` of the host `id` (and out of its top
        level, the service `legacy`), so that no rule reads it, and returns them, each with its service, to be
        acknowledged. Each is the one shown for its service from now on; an entry that carries a verdict of another order
        ends the one shown."""
        var taken = List[ClearVerdict]()
        if legacy:
            self._take_one(id, legacy.value(), beat.last_update, taken)
        if beat.services:
            for i in range(len(beat.services.value())):
                var name = beat.services.value()[i].name.copy()
                self._take_one(id, name, beat.services.value()[i].last_update, taken)
        return taken^

    def take(mut self, id: HostId) -> Optional[ClearTaken]:
        """Takes a `clear_record` queued for the host `id`, the first by service name: the service and its order id. Taken,
        it is not sent again."""
        var host = id.as_str()
        for i in range(len(self._queued)):
            var key = self._queued.key_at(i)
            if pair_first(key) == host:
                var order = self._queued.value_at(i)
                _ = self._queued.remove(key)
                return Optional[ClearTaken](ClearTaken(pair_second(key), order^))
        return Optional[ClearTaken]()
