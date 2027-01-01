# =============================================================================
# repository_report.mojo -- what a daemon reported of the repositories it was sent.
# =============================================================================
#
# The port of the first half of crates/hostkeeper-coordinator/src/repository_push.rs (docs/design/packages-repositories.md,
# section 3.2): a daemon that announces `repositories-v1` (a Linux daemon) reports, in every heartbeat over gRPC, the set in force
# on the host and the last set it refused (`Report`). The coordinator keeps the last report it read of each host in memory, never
# durably (`Reports`): a report that breaks a rule is dropped, counted and logged as a dropped fact, and the one read before is
# kept. The set the registry makes for a host and what `Hosts.List` and `Hosts.Get` show are repository_push.mojo's.
#
# Differences from the Rust: the mutex of `Reports` is komira's `SpinMutex` behind an `ArcPointer`, so that the heartbeats that
# note a report through a `Coordinator` passed by reference change what it keeps; a host is its id's text.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_proto.agent import RepositoriesReport

from hostkeeper_release.grammar import is_sha256

from hostkeeper_coordinator_store.ordered import OrderedMap

comptime FEATURE: StaticString = "repositories-v1"
"""The feature a daemon announces to be sent the repositories its services name and to report them; the coordinator advertises
it."""

comptime PRIVATE_FEATURE: StaticString = "private-repository-v1"
"""The feature a daemon announces to be sent the private repositories of its group: it reads them from the coordinator into a
mirror. The coordinator reads it and does not advertise it."""

comptime MAX_REASON: Int = 256
"""The most bytes of the reason of a refusal a report keeps."""


struct Refused(Copyable, Equatable, Movable):
    """A set a daemon refused."""

    var digest: String
    """The set's digest."""
    var reason: String
    """Why, as the daemon worded it: at most `MAX_REASON` bytes."""

    def __init__(out self, digest: String, reason: String):
        self.digest = digest.copy()
        self.reason = reason.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.digest == other.digest and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Report(Copyable, Equatable, Movable):
    """What a daemon reported of the repositories: the generation and digest of the set in force (0 and empty while it holds none
    the coordinator sent), and the last set it refused."""

    var generation: UInt64
    var digest: String
    var refused: Optional[Refused]

    def __init__(out self):
        """The report of a host that has not reported yet: it holds no set."""
        self.generation = 0
        self.digest = String()
        self.refused = Optional[Refused]()

    def __init__(out self, generation: UInt64, digest: String, var refused: Optional[Refused]):
        self.generation = generation
        self.digest = digest.copy()
        self.refused = refused^

    def holds(self, digest: String) -> Bool:
        """Whether the set of `digest` is in force on the host or was refused by it: it is not sent again."""
        if self.digest == digest:
            return True
        return Bool(self.refused) and self.refused.value().digest == digest

    def __eq__(self, other: Self) -> Bool:
        return self.generation == other.generation and self.digest == other.digest and self.refused == other.refused

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def cut(text: String, max: Int) -> String:
    """`text` cut to at most `max` bytes, at a character boundary."""
    var bytes = text.as_bytes()
    var end = len(bytes)
    if end > max:
        end = max
        while end > 0 and (Int(bytes[end]) & 0xC0) == 0x80:
            end -= 1
    return String(text[byte=:end])


def report_of(said: RepositoriesReport) -> Optional[Report]:
    """The report `said` holds, or none when it breaks a rule: a digest that is neither empty nor 64 lower-case hex characters, a
    generation that is 0 with a digest or not 0 without one, or a refusal whose digest is no digest or whose reason is empty. A
    reason longer than `MAX_REASON` bytes is cut at a character boundary."""
    var digest_empty = said.digest.byte_length() == 0
    var digest_ok = digest_empty or is_sha256(said.digest)
    if not digest_ok or (said.generation == 0) != digest_empty:
        return Optional[Report]()
    var refused = Optional[Refused]()
    if said.refused:
        ref refusal = said.refused.value()
        if not is_sha256(refusal.digest) or refusal.reason.byte_length() == 0:
            return Optional[Report]()
        refused = Optional[Refused](Refused(refusal.digest, cut(refusal.reason, MAX_REASON)))
    return Optional[Report](Report(said.generation, said.digest, refused^))


struct _Cell(Movable):
    var mutex: SpinMutex
    var seen: OrderedMap[Report]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.seen = OrderedMap[Report]()


struct Reports(Copyable, Movable):
    """The last report of each host that announced `FEATURE`, in memory under a lock of its own, taken after the fleet's and
    holding nothing else. Copies share what they keep."""

    var _cell: ArcPointer[_Cell]

    def __init__(out self):
        self._cell = ArcPointer[_Cell](_Cell())

    def note(self, host: String, var report: Optional[Report]):
        """Notes `report` as the host `host`'s last, or, with none, that it announced the feature: a host that has not reported
        yet holds no set."""
        self._cell[].mutex.lock()
        if report:
            _ = self._cell[].seen.insert(host, report.take())
        elif not self._cell[].seen.contains(host):
            _ = self._cell[].seen.insert(host, Report())
        self._cell[].mutex.unlock()

    def of(self, host: String) -> Optional[Report]:
        """The last report of the host `host`; none for a host that never announced the feature."""
        self._cell[].mutex.lock()
        var found = self._cell[].seen.get(host)
        self._cell[].mutex.unlock()
        return found^
