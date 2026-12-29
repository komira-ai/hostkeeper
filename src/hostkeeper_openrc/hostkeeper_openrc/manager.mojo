# =============================================================================
# manager.mojo -- the observer's service manager on an OpenRC host.
# =============================================================================
#
# The port of crates/hostkeeper-openrc/src/manager.rs. A unit is an OpenRC service, the name of an init script. Its state is
# read in two steps:
#
# 1. a service with no init script in the init directory (`/etc/init.d`) is `ActiveState.NOT_FOUND`, and nothing is run;
# 2. otherwise `rc-service <service> status` is run, and its exit status is the state, as OpenRC's `openrc-run` (and its
#    supervise-daemon module) sets it (`state_of`): 0 `started` is active, 3 `stopped` is inactive, 4 `stopping` is
#    deactivating, 8 `starting` is activating, 16 `inactive` is inactive, 32 `crashed` is failed and 64 `unsupervised` (its
#    supervise-daemon is gone) is failed.
#
# Any other exit, an end by a signal, or a command that could not run is an `ObserveError.manager`, never a state. The main
# process of a started service is the child supervise-daemon runs, whose pid OpenRC keeps in
# `<run dir>/options/<service>/child_pid` (`/run/openrc`); a service that supervise-daemon does not run has no such file and no
# main pid; a file that is there and does not hold a pid is an error.
#
# Deviations from the Rust: the manager is a handle over a runner type parameter and its deadline is in milliseconds; the state
# and words `state_of` gives are an `OpenrcState`, not a tuple; a failure is raised as an `ObserveError.manager` where it is
# found, not as a string that the caller wraps.
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_config._text import parse_u64, slice
from hostkeeper_observe.error import ObserveError
from hostkeeper_observe.ports import ActiveState, CommandOutput, CommandRunner, ServiceManager, UnitState
from hostkeeper_openrc.rc_service import RC_SERVICE, service_name
from hostkeeper_steps._sys import IoError, join, lstat, read_text

comptime OPENRC_RUN_DIR = "/run/openrc"
"""Where OpenRC keeps its state of the services."""
comptime INIT_DIR = "/etc/init.d"
"""Where OpenRC reads its init scripts."""
comptime CHILD_PID = "child_pid"
"""The file, in a service's options directory, that holds the pid of the child its supervise-daemon runs."""


struct OpenrcState(Copyable, Movable):
    """The state, and the words `rc-service` prints for it, of one exit of `rc-service <service> status`."""

    var active: ActiveState
    """The state."""
    var words: String
    """What OpenRC calls it."""

    def __init__(out self, active: ActiveState, words: String):
        self.active = active
        self.words = words.copy()


def state_of(code: Int32) -> Optional[OpenrcState]:
    """The state and the words `rc-service <service> status` exits with `code` for, nothing for a code OpenRC does not give."""
    if code == 0:
        return Optional[OpenrcState](OpenrcState(ActiveState.ACTIVE, "started"))
    if code == 3:
        return Optional[OpenrcState](OpenrcState(ActiveState.INACTIVE, "stopped"))
    if code == 4:
        return Optional[OpenrcState](OpenrcState(ActiveState.DEACTIVATING, "stopping"))
    if code == 8:
        return Optional[OpenrcState](OpenrcState(ActiveState.ACTIVATING, "starting"))
    if code == 16:
        return Optional[OpenrcState](OpenrcState(ActiveState.INACTIVE, "inactive"))
    if code == 32:
        return Optional[OpenrcState](OpenrcState(ActiveState.FAILED, "crashed"))
    if code == 64:
        return Optional[OpenrcState](OpenrcState(ActiveState.FAILED, "unsupervised"))
    return Optional[OpenrcState]()


def parse_child_pid(text: String) -> Optional[UInt32]:
    """The pid in the text of a `child_pid` file: digits, a line feed after them allowed, not 0, within 32 bits."""
    var digits = text.copy()
    if text.byte_length() > 0 and text.as_bytes()[text.byte_length() - 1] == UInt8(10):
        digits = slice(text, 0, text.byte_length() - 1)
    var number = parse_u64(digits)
    if not number or number.value() == 0 or number.value() > UInt64(UInt32.MAX):
        return Optional[UInt32]()
    return Optional[UInt32](UInt32(number.value()))


struct OpenrcServiceManager[R: CommandRunner](ServiceManager, Copyable, Movable):
    """The observer's `ServiceManager` over `rc-service`, through a `CommandRunner`."""

    var _runner: Self.R
    var _deadline_ms: UInt64
    var _init_dir: String
    var _run_dir: String

    def __init__(out self, runner: Self.R, deadline_ms: UInt64, init_dir: String, run_dir: String):
        """Runs `rc-service` through `runner`, each command for at most `deadline_ms`; init scripts are looked up in `init_dir`
        (`INIT_DIR` on a host), the child pids in `run_dir` (`OPENRC_RUN_DIR`)."""
        self._runner = runner.copy()
        self._deadline_ms = deadline_ms
        self._init_dir = init_dir.copy()
        self._run_dir = run_dir.copy()

    def _child_pid(self, unit: String) raises ObserveError -> Optional[UInt32]:
        """The pid of the child supervise-daemon runs for `unit`, if it runs one."""
        var path = join(join(join(self._run_dir, "options"), unit), CHILD_PID)
        var text: String
        try:
            text = read_text(path)
        except e:
            if e.kind == IoError.NOT_FOUND:
                return Optional[UInt32]()
            raise ObserveError.manager(unit, path + ": " + String(e))
        var pid = parse_child_pid(text)
        if not pid:
            raise ObserveError.manager(unit, path + " holds no pid: " + debug_str(text))
        return pid

    def _has_script(self, unit: String) -> Bool:
        """Whether anything, a link that leads nowhere included, is at the init script's place."""
        try:
            return Bool(lstat(join(self._init_dir, unit)))
        except:
            return False

    def unit_state(self, unit: String) raises ObserveError -> UnitState:
        try:
            _ = service_name(unit)
        except e:
            raise ObserveError.manager(unit, String(e))
        if not self._has_script(unit):
            return UnitState(ActiveState.NOT_FOUND, "no init script", Optional[UInt32](), None)
        var argv = List[String]()
        argv.append(String(RC_SERVICE))
        argv.append(unit.copy())
        argv.append("status")
        var words = String(RC_SERVICE) + " " + unit + " status"
        var output: CommandOutput
        try:
            output = self._runner.run(argv, self._deadline_ms)
        except e:
            raise ObserveError.manager(unit, String(e))
        if not output.exit_code:
            raise ObserveError.manager(unit, words + " ended by a signal")
        var code = output.exit_code.value()
        var found = state_of(code)
        if not found:
            raise ObserveError.manager(unit, words + " exited " + String(code) + ", which is no state")
        var state = found.take()
        var main_pid = Optional[UInt32]()
        if state.active == ActiveState.ACTIVE:
            main_pid = self._child_pid(unit)
        return UnitState(state.active, state.words, main_pid, None)
