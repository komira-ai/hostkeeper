# =============================================================================
# random.mojo -- the random bytes of the sessions, the API tokens and the temporary passwords, and the one a test drives.
# =============================================================================
#
# The Rust `Login` holds a `Random` (`Arc<dyn Fn(&mut [u8]) -> bool>`) that `Sessions` draws a session id and a CSRF token from,
# that `ApiTokens.Create` draws a token from and that a temporary password is drawn from; its tests drive all three with a counting
# source, a failing one, and one that fails from its Nth draw (`session_tests.rs`, `operator_accounts_tests.rs`). Mojo keeps no closure in
# a struct, so `ApiRandom` is one concrete struct over the enrollment package's `RandomSource` with three modes: the operating
# system's bytes (`os`, komira's `system_entropy`, the one a program uses), a counting source whose every draw differs (`counting`),
# and a source that fails from its Nth draw on (`failing_from`; `failing` is `failing_from(1)`). A copy shares the draw count, so the
# `Api` and a test that holds a copy of it see the same count. It implements `RandomSource`, so the enrollment package's functions take it.
# No random byte is made here: the bytes of the `os` mode are `OsRandom`'s of hostkeeper_coordinator_enrollment.random.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_coordinator_enrollment.random import OsRandom, RandomSource


struct RandomCell(Movable):
    """What the copies of an `ApiRandom` share."""

    var mutex: SpinMutex
    var system: Bool
    """Whether the bytes are the operating system's."""
    var draws: UInt64
    """How many draws were asked, failed ones included."""
    var fail_from: UInt64
    """The draw (counted from 1) that fails and every one after it; 0: none fails."""

    def __init__(out self, system: Bool, fail_from: UInt64):
        self.mutex = SpinMutex()
        self.system = system
        self.draws = 0
        self.fail_from = fail_from


struct ApiRandom(Copyable, Movable, RandomSource):
    """Random bytes for the login, the tokens and the temporary passwords. A copy shares what the original counts."""

    var _cell: ArcPointer[RandomCell]

    def __init__(out self, system: Bool, fail_from: UInt64):
        self._cell = ArcPointer[RandomCell](RandomCell(system, fail_from))

    @staticmethod
    def os() -> Self:
        """The operating system's random bytes: what a program starts with."""
        return Self(True, 0)

    @staticmethod
    def counting() -> Self:
        """A source for tests whose every draw differs from the one before (the draw's number is in its bytes) and never fails."""
        return Self(False, 0)

    @staticmethod
    def failing() -> Self:
        """A source for tests that gives nothing: every draw fails."""
        return Self(False, 1)

    @staticmethod
    def failing_from(draw: UInt64) -> Self:
        """A counting source whose `draw`th draw (from 1) and every later one fail, as the Rust tests have a source that fails on the
        second draw (the id is drawn, the CSRF token is not)."""
        return Self(False, draw)

    def fill(mut self, mut dst: List[UInt8]) -> Bool:
        """Fills `dst` (all of it); False when the draw failed, and then `dst` is as it was."""
        self._cell[].mutex.lock()
        self._cell[].draws += 1
        var n = self._cell[].draws
        var fails = self._cell[].fail_from != 0 and n >= self._cell[].fail_from
        var system = self._cell[].system
        self._cell[].mutex.unlock()
        if fails:
            return False
        if system:
            var os = OsRandom()
            return os.fill(dst)
        for i in range(len(dst)):
            dst[i] = UInt8((n >> UInt64(8 * (i % 8))) & UInt64(0xFF)) ^ UInt8((i * 29 + 7) % 256)
        return True

    def draws(self) -> UInt64:
        """How many draws were asked of this source and its copies."""
        self._cell[].mutex.lock()
        var out = self._cell[].draws
        self._cell[].mutex.unlock()
        return out
