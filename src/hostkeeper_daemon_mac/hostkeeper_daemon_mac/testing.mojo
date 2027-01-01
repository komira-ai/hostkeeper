# =============================================================================
# testing.mojo -- what the tests of this package, and of the daemon's Mac arms, stand on.
# =============================================================================
#
# Small helpers over `hostkeeper_launchd.testing`'s scripted `launchctl` and `say`'s `KeptSay`: a list of lines written as one text,
# an exit written with its standard error, and the daemon's config with `keep_awake` set either way.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_launchd.launchctl import LaunchctlOutput
from hostkeeper_steps._sys import IoError

from hostkeeper_daemon_mac.full_disk_access import TccDirectory, UnixClock


def joined(lines: List[String]) -> String:
    """The lines of `lines`, each followed by a line feed: one text to compare."""
    var out = String()
    for line in lines:
        out += line + "\n"
    return out^


def calls_text(calls: List[List[String]]) -> String:
    """The commands of `calls` as one text, each command a line of its words."""
    var out = String()
    for call in calls:
        out += " ".join(call) + "\n"
    return out^


def output(code: Optional[Int], stdout: String, stderr: String) -> LaunchctlOutput:
    """A run that ended with `code` (none: by a signal), having written `stdout` and `stderr`."""
    var out = List[UInt8]()
    for b in stdout.as_bytes():
        out.append(b)
    var err = List[UInt8]()
    for b in stderr.as_bytes():
        err.append(b)
    return LaunchctlOutput(code, out^, err^)


def daemon_config(keep_awake: Bool) raises -> DaemonConfig:
    """A daemon config with `keep_awake` as given."""
    var flag = String("true") if keep_awake else String("false")
    return DaemonConfig.parse(
        'coordinator = "https://coordinator.example:8443"\n'
        + 'ca_sha256 = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"\n'
        + "keep_awake = "
        + flag
        + "\n\n[trusted_signers]\n"
        + 'organisation = "komira-ai"\nworkflow = ".github/workflows/release.yml"\n'
        + 'refs = ["refs/tags/*"]\nhosted_runner = true\n'
    )


# ----------------------------------------------------------------------------------------------------------------------
# A listing and a clock that a test moves
# ----------------------------------------------------------------------------------------------------------------------


struct _TccState(Movable):
    var lock: SpinMutex
    var failing: Optional[IoError]
    var calls: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.failing = Optional[IoError]()
        self.calls = 0


struct FakeTcc(TccDirectory, Copyable, Movable):
    """A listing that works, or fails with the error a test sets, counting its calls. A handle."""

    var _state: ArcPointer[_TccState]

    def __init__(out self):
        self._state = ArcPointer[_TccState](_TccState())

    def fail_with(self, var error: IoError):
        """From now on the listing fails with `error`."""
        self._state[].lock.lock()
        self._state[].failing = Optional[IoError](error^)
        self._state[].lock.unlock()

    def work(self):
        """From now on the listing works."""
        self._state[].lock.lock()
        self._state[].failing = Optional[IoError]()
        self._state[].lock.unlock()

    def calls(self) -> Int:
        """How many times it was listed."""
        return self._state[].calls

    def list(self) raises IoError:
        self._state[].lock.lock()
        self._state[].calls += 1
        var failing = self._state[].failing.copy()
        self._state[].lock.unlock()
        if failing:
            raise failing.take()


struct _ClockCell(Movable):
    var lock: SpinMutex
    var secs: UInt64

    def __init__(out self, secs: UInt64):
        self.lock = SpinMutex()
        self.secs = secs


struct FakeUnixClock(UnixClock, Copyable, Movable):
    """A unix clock that moves only when a test moves it. A handle."""

    var _cell: ArcPointer[_ClockCell]

    def __init__(out self, secs: UInt64):
        self._cell = ArcPointer[_ClockCell](_ClockCell(secs))

    def advance(self, secs: UInt64):
        """Moves the clock on by `secs`."""
        self._cell[].lock.lock()
        self._cell[].secs += secs
        self._cell[].lock.unlock()

    def set_unix(self, secs: UInt64):
        """Sets the clock to `secs`."""
        self._cell[].lock.lock()
        self._cell[].secs = secs
        self._cell[].lock.unlock()

    def unix_secs(self) -> UInt64:
        return self._cell[].secs
