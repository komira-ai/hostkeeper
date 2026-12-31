# =============================================================================
# testing_probe.mojo -- what the tests of the Remote Login probe stand on: `pmset -g log` as a test scripts it, and the probe's
# programs, places and expected steps.
# =============================================================================
#
# Test support of the library, as `testing` is: the `LineTool` that plays the lines a test gives it (`FakeLines`, a handle: its
# copies share the script and the calls), the six scripted programs of a probe (`Fakes`), and the step a probe is expected to
# report before its outcome is known.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_launchd.testing import FakeLaunchctl

from hostkeeper_daemon_mac.remote_login_probe import LineTool, Places, Tools


struct _LinesState(Movable):
    var lock: SpinMutex
    var lines: List[String]
    var end_code: Optional[Int]
    var error: Optional[String]
    var scripted: Bool
    var calls: List[List[String]]

    def __init__(out self):
        self.lock = SpinMutex()
        self.lines = List[String]()
        self.end_code = None
        self.error = None
        self.scripted = False
        self.calls = List[List[String]]()


struct FakeLines(LineTool, Copyable, Movable):
    """`pmset -g log` as a test scripts it: the lines it writes and how it ends; with no script, it cannot be started. Copies share
    the script and the calls."""

    var _state: ArcPointer[_LinesState]

    def __init__(out self):
        self._state = ArcPointer[_LinesState](_LinesState())

    def answer(self, lines: List[String], code: Optional[Int]):
        """The next and every call writes `lines` and ends with `code` (none: by a signal)."""
        self._state[].lock.lock()
        self._state[].lines = lines.copy()
        self._state[].end_code = code
        self._state[].error = None
        self._state[].scripted = True
        self._state[].lock.unlock()

    def fail(self, error: String):
        """The next and every call fails with `error`."""
        self._state[].lock.lock()
        self._state[].error = Optional[String](error.copy())
        self._state[].scripted = True
        self._state[].lock.unlock()

    def calls(self) -> List[List[String]]:
        """The arguments of every call, in order."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def run_lines(self, args: List[String], mut lines: List[String]) raises String -> Optional[Int]:
        self._state[].lock.lock()
        self._state[].calls.append(args.copy())
        var scripted = self._state[].scripted
        var error = self._state[].error.copy()
        var script = self._state[].lines.copy()
        var code = self._state[].end_code
        self._state[].lock.unlock()
        if not scripted:
            raise String("the fake has no answer")
        if error:
            raise error.value()
        for i in range(len(script)):
            lines.append(script[i].copy())
        return code


struct Fakes(Copyable, Movable):
    """The programs of a probe, none with an answer yet; each handle shares its script with the fake inside `tools()`."""

    var systemsetup: FakeLaunchctl
    var launchctl: FakeLaunchctl
    var dscl: FakeLaunchctl
    var sqlite3: FakeLaunchctl
    var codesign: FakeLaunchctl
    var pmset: FakeLaunchctl
    var pmset_log: FakeLines

    def __init__(out self):
        self.systemsetup = FakeLaunchctl()
        self.launchctl = FakeLaunchctl()
        self.dscl = FakeLaunchctl()
        self.sqlite3 = FakeLaunchctl()
        self.codesign = FakeLaunchctl()
        self.pmset = FakeLaunchctl()
        self.pmset_log = FakeLines()

    def tools(self) -> Tools[FakeLaunchctl, FakeLines]:
        return Tools[FakeLaunchctl, FakeLines](
            self.systemsetup.copy(),
            self.launchctl.copy(),
            self.dscl.copy(),
            self.sqlite3.copy(),
            self.codesign.copy(),
            self.pmset.copy(),
            self.pmset_log.copy(),
        )


def places_under(dir: String, port: UInt16) -> Places:
    """The places of a probe under `dir`, sshd at `port`, each wait 2 seconds."""
    return Places(
        port,
        2000,
        dir + "/sshd_config",
        dir + "/TCC.db",
        dir + "/running-hostkeeper",
        dir + "/installed-hostkeeper",
        dir + "/daemon.err.log",
    )
