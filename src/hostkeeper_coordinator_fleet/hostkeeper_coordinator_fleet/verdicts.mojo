# =============================================================================
# verdicts.mojo -- the verdicts the coordinator has counted toward an automatic rollback.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/verdicts.rs (design section 5.4, "Replayed verdicts"): a host resends its
# `last_update` until it is acknowledged, so a verdict is counted once per host, order id and try, however often it is
# resent; a new try of the same order is a new verdict. The set is kept per service and per version the verdicts are
# about, in memory and in the file of verdicts, from which a restart reloads it: a verdict acknowledged to a host that
# then stops sending it still counts, and a host that resends one already counted is counted once. Only release failures
# are kept (`is_release_failure_beat`): nothing else counts. A verdict from an updater that names no order (one that
# predates `order_id`) is keyed by its host alone, so such a host counts once, its latest report standing for it. The
# coordinator keeps, per service, only the verdicts about the desired version, and forgets a verdict an override
# acknowledged: it never counts again, even once the host reports something else and its ack is dropped (`keep_only`, on
# every heartbeat). The same report made again after that is a new failure, and counts.
#
# Differences from the Rust:
# - the three nested maps (service, version, verdict) are one `SMap` keyed by `service`, NUL, `version`, NUL and the
#   verdict's key (host id, the order id if any, the try if any, each marked present or absent and the try padded to 20
#   digits), which iterates in the order of the nested `BTreeMap`s;
# - `keep_only_of` takes the hosts it covers as a value of the trait `HostMember` where the Rust takes a closure;
# - an iterator over verdicts is the list it would yield.
# =============================================================================

from hostkeeper_wire import HostId, Heartbeat, UpdateResult, Version

from hostkeeper_coordinator_store.halts import FailureAck

from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_fleet.release_beat import is_release_failure_beat


struct Counted(Copyable, Movable):
    """A verdict counted: the service and version it is about, the host that made it and its report."""

    var service: String
    var version: String
    var host: HostId
    var report: UpdateResult

    def __init__(out self, var service: String, var version: String, var host: HostId, var report: UpdateResult):
        self.service = service^
        self.version = version^
        self.host = host^
        self.report = report^


trait HostMember:
    """Which hosts a call covers."""

    def covers(self, id: HostId) -> Bool:
        """Whether the host `id` is covered."""
        ...


struct AllHosts(HostMember, Copyable, Movable):
    """Every host."""

    def __init__(out self):
        pass

    def covers(self, id: HostId) -> Bool:
        return True


def _padded(order_try: UInt64) -> String:
    """`order_try` in 20 digits, so that text order is number order."""
    var digits = String(order_try)
    var pad = 20 - len(digits.as_bytes())
    return String("0") * pad + digits


def _key(service: String, version: String, id: HostId, report: UpdateResult) -> String:
    """The key of the verdict `report` of the host `id`: its service, version, host, order id and try, absent ones first."""
    var key = service + chr(0) + version + chr(0) + id.as_str() + chr(0)
    if report.order_id:
        key += String("1") + report.order_id.value().as_str()
    else:
        key += String("0")
    key += chr(0)
    if report.order_try:
        key += String("1") + _padded(report.order_try.value())
    else:
        key += String("0")
    return key^


struct Verdicts(Copyable, Movable):
    """The verdicts counted, by service and version."""

    var _seen: SMap[Counted]

    def __init__(out self):
        self._seen = SMap[Counted]()

    def observe(mut self, service: String, id: HostId, beat: Heartbeat):
        """Notes the verdict that `beat`, a heartbeat of `service` from the host `id`, reports, if it is a release
        failure. The same verdict again changes nothing."""
        if not beat.last_update:
            return
        var last = beat.last_update.value().copy()
        if not is_release_failure_beat(beat, last.target):
            return
        self.restore(service, id, last^)

    def restore(mut self, service: String, id: HostId, var report: UpdateResult):
        """Counts `report`, a verdict about `service` from the host `id` that was counted before a restart."""
        var version = report.target.as_str()
        var key = _key(service, version, id, report)
        self._seen.put(key, Counted(service.copy(), version^, id.copy(), report^))

    def all_of(self, service: String) -> List[Counted]:
        """Every verdict of `service` counted, about any version: the host of each and its report."""
        var out = List[Counted]()
        for i in range(len(self._seen)):
            var held = self._seen.value_at(i)
            if held.service == service:
                out.append(held^)
        return out^

    def keep_only(mut self, service: String, version: Version, acked: List[FailureAck]):
        """Forgets the verdicts of `service` about every version but `version`, and those `acked` acknowledges (the same
        host and the whole report)."""
        self.keep_only_of(service, version, acked, AllHosts())

    def keep_only_of[M: HostMember](mut self, service: String, version: Version, acked: List[FailureAck], member: M):
        """`keep_only` for the hosts `member` covers: the verdicts of any other host stay as they are."""
        var keys = self._seen.keys()
        for i in range(len(keys)):
            var held = self._seen.get(keys[i]).value().copy()
            if held.service != service:
                continue
            var keep = not member.covers(held.host)
            if not keep and held.version == version.as_str():
                keep = True
                var node = held.host.as_str()
                for j in range(len(acked)):
                    if acked[j].node_id == node and acked[j].report == held.report:
                        keep = False
                        break
            if not keep:
                _ = self._seen.remove(keys[i])

    def of(self, service: String, version: Version) -> List[Counted]:
        """The verdicts of `service` about `version`: the host of each and its report."""
        var out = List[Counted]()
        for i in range(len(self._seen)):
            var held = self._seen.value_at(i)
            if held.service == service and held.version == version.as_str():
                out.append(held^)
        return out^
