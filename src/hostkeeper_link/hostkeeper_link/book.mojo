# =============================================================================
# book.mojo -- the loop's deferrals in memory, and the sorted map the loop keeps
# its per-service state in.
# =============================================================================
#
# The port of `Book` and `deferral_of` of crates/hostkeeper-link/src/deferral.rs.
# `Book` is the loop's view: it reads a service's file once, keeps the deferral
# in memory from then on, caps it at `MAX_RETRY_SECS` from now at every read, and
# writes every change. A write that fails is kept in memory and tried again at
# every heartbeat, so a disk error never lets a target run before its retry time,
# nor holds it after; the failure is logged once, and again only when it fails
# another way or after a write that succeeded.
#
# `SortedMap` is the `BTreeMap<String, V>` of the Rust loop: Mojo has no ordered
# map, and the order of the keys is observable (the services listed absent, the
# acknowledgements passed on), so the keys are kept in the byte order of their
# text, in a list, with a linear search: a host lists a few services.
# =============================================================================

from hostkeeper_config import ServiceName, Version

from hostkeeper_link.deferral import Deferral, Deferrals
from hostkeeper_link.names import Reason
from hostkeeper_link.order import OrderResult
from hostkeeper_link.ports import Log


struct SortedMap[V: Copyable & Deinitable](Copyable, Movable, Deinitable):
    """A map from text to `V`, iterated in the byte order of its keys: the `BTreeMap<String, V>` of the Rust loop."""

    var keys: List[String]
    """The keys, sorted by their bytes."""
    var values: List[Self.V]
    """The value of each key, in the same order."""

    def __init__(out self):
        self.keys = List[String]()
        self.values = List[Self.V]()

    def size(self) -> Int:
        return len(self.keys)

    def replace_with(mut self, var other: Self):
        """Takes the entries of `other`, dropping its own."""
        var keys = other.keys.copy()
        var values = other.values.copy()
        self.keys.clear()
        self.values.clear()
        for i in range(len(keys)):
            self.keys.append(keys[i].copy())
            self.values.append(values[i].copy())

    def find(self, key: String) -> Int:
        """The index of `key`; -1 when it is not there."""
        for i in range(len(self.keys)):
            if self.keys[i] == key:
                return i
        return -1

    def contains(self, key: String) -> Bool:
        return self.find(key) >= 0

    def get(self, key: String) -> Optional[Self.V]:
        """A copy of the value of `key`; none when it is not there."""
        var at = self.find(key)
        if at < 0:
            return Optional[Self.V]()
        return Optional[Self.V](self.values[at].copy())

    def put(mut self, key: String, var value: Self.V):
        """Sets the value of `key`, in place or at its sorted place."""
        var at = self.find(key)
        if at >= 0:
            self.values[at] = value^
            return
        var place = len(self.keys)
        for i in range(len(self.keys)):
            if self.keys[i] > key:
                place = i
                break
        self.keys.insert(place, key.copy())
        self.values.insert(place, value^)

    def remove(mut self, key: String) -> Bool:
        """Removes `key`; whether it was there."""
        var at = self.find(key)
        if at < 0:
            return False
        _ = self.keys.pop(at)
        _ = self.values.pop(at)
        return True

    def clear(mut self):
        self.keys.clear()
        self.values.clear()


def same_deferral(a: Optional[Deferral], b: Optional[Deferral]) -> Bool:
    """Whether two optional deferrals are equal."""
    if not a and not b:
        return True
    if a.__bool__() and b.__bool__():
        return a.value() == b.value()
    return False


struct _Slot(Copyable, Movable):
    """One service's deferral as the loop knows it: none, or the active one."""

    var service: ServiceName
    var deferral: Optional[Deferral]

    def __init__(out self, var service: ServiceName, var deferral: Optional[Deferral]):
        self.service = service^
        self.deferral = deferral^


struct Book(Movable):
    """The loop's deferrals: each service's file read once, then kept in memory and written at every change."""

    var files: Deferrals
    """The files under the state directory."""
    var known: SortedMap[_Slot]
    """The services whose file was read, by name."""
    var unwritten: SortedMap[Bool]
    """The services whose file does not yet hold what memory holds."""
    var failed: SortedMap[String]
    """The failure of the last write of each service whose last write failed, as it was logged."""

    def __init__(out self, state_dir: String):
        self.files = Deferrals(state_dir)
        self.known = SortedMap[_Slot]()
        self.unwritten = SortedMap[Bool]()
        self.failed = SortedMap[String]()

    def get[G: Log](mut self, service: ServiceName, now: UInt64, log: G) -> Optional[Deferral]:
        """The deferral of `service` at `now`, capped at `MAX_RETRY_SECS` from now; a cap that lowers it is kept and written,
        so a far retry time cannot be read again as far. A file that cannot be used is logged, and removed by the next write."""
        var key = String(service.as_str())
        if not self.known.contains(key):
            var found = Optional[Deferral]()
            try:
                found = self.files.load(service)
            except e:
                log.line("error: the deferral of " + key + " is not used and is removed: " + String(e))
                self.unwritten.put(key, True)
            self.known.put(key, _Slot(service.copy(), found^))
        var at = self.known.find(key)
        var held = self.known.values[at].deferral.copy()
        var capped = Optional[Deferral]()
        if held:
            capped = Optional[Deferral](held.value().read_at(now))
        if not same_deferral(capped, held):
            self.known.values[at].deferral = capped.copy()
            self.unwritten.put(key, True)
        return capped^

    def set[G: Log](mut self, service: ServiceName, var deferral: Deferral, log: G):
        """Makes `deferral` the deferral of `service`, in place of any other."""
        self._put(service, Optional[Deferral](deferral^), log)

    def end[G: Log](mut self, service: ServiceName, target: Version, now: UInt64, log: G):
        """Ends the deferral of `service` when it is one of `target`: a verdict on another target leaves it as it is."""
        var active = self.get(service, now, log)
        if active and active.value().target == target:
            self._put(service, Optional[Deferral](), log)

    def _put[G: Log](mut self, service: ServiceName, var deferral: Optional[Deferral], log: G):
        var key = String(service.as_str())
        self.known.put(key, _Slot(service.copy(), deferral^))
        self.unwritten.put(key, True)
        self.flush(log)

    def flush[G: Log](mut self, log: G):
        """Writes what memory holds and the files do not; a write that fails stays to be tried again, and is logged unless the
        last try of the service failed the same way."""
        var written = List[String]()
        for i in range(self.known.size()):
            var key = self.known.keys[i].copy()
            if not self.unwritten.contains(key):
                continue
            var service = self.known.values[i].service.copy()
            var failure = Optional[String]()
            try:
                if self.known.values[i].deferral:
                    self.files.save(service, self.known.values[i].deferral.value())
                else:
                    self.files.clear(service)
            except e:
                failure = Optional[String](String(e))
            if not failure:
                written.append(key^)
                continue
            var line = "error: the deferral of " + String(service.as_str()) + " is not written: " + failure.value()
            var before = self.failed.get(key)
            if not before or before.value() != line:
                log.line(line)
                self.failed.put(key, line^)
        for key in written:
            _ = self.unwritten.remove(key)
            _ = self.failed.remove(key)


def deferral_of(result: OrderResult, now: UInt64, retry_after_secs: UInt64) -> Deferral:
    """The deferral a deferred verdict starts at `now`, under the verdict's reason, or `deferred` when it gave none."""
    var reason = Reason.deferred()
    if result.reason:
        reason = result.reason.value().copy()
    return Deferral.starting(result.target.copy(), reason^, now, retry_after_secs)
