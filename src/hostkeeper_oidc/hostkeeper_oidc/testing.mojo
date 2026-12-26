# =============================================================================
# testing.mojo -- the fakes of a caller's tests: scripted keys, an in-memory record of spent ids, a clock to set.
# =============================================================================
#
# Shipped, tiny and secret-free: the port of the `testkit` module of crates/hostkeeper-oidc (the part that is not a
# fake TLS issuer). `FakeKeys` is a `KeySource` that answers the JWKS text it is given, or fails, and counts its fetches;
# `SpentInMemory` is a `SpentJtis` in memory with a switch to fail records; `SettableClock` is a `Clock` a test sets.
# A copy of `SettableClock` and of `SpentInMemory` shares the value or the record of the one it is a copy of, so a test
# keeps one while a verifier holds the other.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_oidc.fetch_error import FetchCause, FetchError
from hostkeeper_oidc.keys import KeySource
from hostkeeper_oidc.spent import Clock, SpentEntry, SpentError, SpentJtis


struct _Time(Movable):
    var now: UInt64

    def __init__(out self, now: UInt64):
        self.now = now


struct SettableClock(Clock, Copyable, Movable, Deinitable):
    """A clock a test sets. A copy shares its time."""

    var _time: ArcPointer[_Time]

    def __init__(out self, now: UInt64):
        """A clock that reads `now`."""
        self._time = ArcPointer[_Time](_Time(now))

    def set(mut self, now: UInt64):
        """Makes the clock (and every copy of it) read `now`."""
        self._time[].now = now

    def now_unix(self) -> UInt64:
        """The time the clock was last set to."""
        return self._time[].now


struct FakeKeys(KeySource, Movable, Deinitable):
    """A key source that answers the JWKS text it is given, or fails, and counts its fetches."""

    var jwks_text: String
    """What a fetch answers."""
    var fetches: Int
    """How many fetches were made, the failed ones included."""
    var _failing: Bool
    var _clock: SettableClock
    var _advance_to: Optional[UInt64]

    def __init__(out self, jwks_text: String):
        """A source that answers `jwks_text`."""
        self.jwks_text = jwks_text
        self.fetches = 0
        self._failing = False
        self._clock = SettableClock(0)
        self._advance_to = None

    @staticmethod
    def always(jwks_text: String) -> Self:
        """A source that always answers `jwks_text`."""
        return Self(jwks_text)

    def serve(mut self, jwks_text: String):
        """From now on answers `jwks_text`."""
        self.jwks_text = jwks_text

    def fail(mut self, failing: Bool):
        """Whether fetches fail (a refused connection) from now on."""
        self._failing = failing

    def advance_clock_on_fetch(mut self, var clock: SettableClock, until: UInt64):
        """Sets `clock` to `until` as each fetch begins: a fetch that takes that long."""
        self._clock = clock^
        self._advance_to = Optional[UInt64](until)

    def jwks(mut self) raises FetchError -> String:
        """Counts the fetch, moves the clock if told to, and answers the text or fails."""
        self.fetches += 1
        if self._advance_to:
            self._clock.set(self._advance_to.value())
        if self._failing:
            raise FetchError.failed("https://keys.test/jwks", FetchCause(FetchCause.CONNECT, "connection refused"))
        return self.jwks_text


struct _Record(Movable):
    var jtis: List[String]
    var untils: List[UInt64]
    var failing: Bool

    def __init__(out self):
        self.jtis = List[String]()
        self.untils = List[UInt64]()
        self.failing = False


struct SpentInMemory(SpentJtis, Copyable, Movable, Deinitable):
    """Spent ids kept in memory, with a switch to fail records. A copy shares the record: two verifiers given a copy each
    stand for a caller before and after a restart, or for two callers sharing one record."""

    var _record: ArcPointer[_Record]

    def __init__(out self):
        """An empty record."""
        self._record = ArcPointer[_Record](_Record())

    @staticmethod
    def holding(var entries: List[SpentEntry]) -> Self:
        """A record that holds `entries`."""
        var out = Self()
        for i in range(len(entries)):
            out._record[].jtis.append(entries[i].jti)
            out._record[].untils.append(entries[i].until)
        return out^

    def fail(mut self, failing: Bool):
        """Whether recording fails (the records are down) from now on."""
        self._record[].failing = failing

    def entries(self) -> List[SpentEntry]:
        """What the record holds, in the order it was recorded."""
        var out = List[SpentEntry]()
        for i in range(len(self._record[].jtis)):
            out.append(SpentEntry(self._record[].jtis[i], self._record[].untils[i]))
        return out^

    def load(self) -> List[SpentEntry]:
        """Every id recorded, each with the second until which it is refused."""
        return self.entries()

    def record(mut self, jti: String, until: UInt64) raises SpentError:
        """Records `jti`, or raises `SpentError.ALREADY_EXISTS` when it is held, or `SpentError.UNAVAILABLE` while the
        record is made to fail."""
        if self._record[].failing:
            raise SpentError(SpentError.UNAVAILABLE)
        if jti in self._record[].jtis:
            raise SpentError(SpentError.ALREADY_EXISTS)
        self._record[].jtis.append(jti)
        self._record[].untils.append(until)
