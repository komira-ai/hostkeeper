# =============================================================================
# manager.mojo -- the observer's service manager on a Mac: the state of a launchd job, read from `launchctl print`.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/src/manager.rs. A unit is a launchd label; its state is that of `launchctl print
# system/<label>` (`print_job`):
#
# - a label launchd does not hold is `ActiveState.NOT_FOUND` with the words `not loaded`;
# - `running` is active, with the job's pid; a job being started (`spawn scheduled`, `xpcproxy`) is activating, with no pid;
# - `waiting` and `not running` are failed when a signal ended the job or its last exit was not 0, inactive otherwise;
# - any other word is an error naming it, never a state.
#
# The restarts are launchd's count of runs less the first, with the result of the last run in words (`signal`, `success`,
# `exit-code`) and its exit code; a print with no `runs` line has none. Anything that cannot be read is an `ObserveError.manager`.
#
# Deviations from the Rust: the manager is a handle over a `Launchctl` type parameter.
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_launchd.label import Label
from hostkeeper_launchd.launchctl import JobInfo, JobState, JobStatus, Launchctl, print_job
from hostkeeper_observe.error import ObserveError
from hostkeeper_observe.ports import ActiveState, ServiceManager, UnitRestarts, UnitState


struct LaunchdServiceManager[L: Launchctl](ServiceManager, Copyable, Movable):
    """The observer's `ServiceManager` over `launchctl print`."""

    var _launchctl: Self.L

    def __init__(out self, launchctl: Self.L):
        self._launchctl = launchctl.copy()

    def unit_state(self, unit: String) raises ObserveError -> UnitState:
        var label: Label
        try:
            label = Label.parse(unit)
        except e:
            raise ObserveError.manager(unit, String(e))
        var status: JobStatus
        try:
            status = print_job(self._launchctl, label)
        except e:
            raise ObserveError.manager(unit, String(e))
        if not status.is_loaded:
            return UnitState(ActiveState.NOT_FOUND, "not loaded", Optional[UInt32](), None)
        return _state_of(unit, status.info)


def _failed(info: JobInfo) -> Bool:
    """Whether the job's last run ended in failure: a signal, or an exit that is not 0."""
    if info.last_terminating_signal:
        return True
    return Bool(info.last_exit_status) and info.last_exit_status.value() != 0


def _restarts(info: JobInfo) -> Optional[UnitRestarts]:
    if not info.runs:
        return Optional[UnitRestarts]()
    var runs = info.runs.value()
    var result = String()
    if info.last_terminating_signal:
        result = "signal"
    elif info.last_exit_status:
        result = "success" if info.last_exit_status.value() == 0 else "exit-code"
    var exit = Optional[Int32]()
    if info.last_exit_status:
        exit = info.last_exit_status
    return Optional[UnitRestarts](UnitRestarts(runs - 1 if runs > 0 else 0, result, exit))


def _state_of(unit: String, info: JobInfo) raises ObserveError -> UnitState:
    var active: ActiveState
    var pid = Optional[UInt32]()
    if info.state == JobState.RUNNING:
        active = ActiveState.ACTIVE
        pid = info.pid
    elif info.state == JobState.SPAWN_SCHEDULED or info.state == JobState.SPAWNING:
        active = ActiveState.ACTIVATING
    elif info.state == JobState.WAITING or info.state == JobState.NOT_RUNNING:
        active = ActiveState.FAILED if _failed(info) else ActiveState.INACTIVE
    else:
        raise ObserveError.manager(unit, "the job state " + debug_str(info.word()) + " is not known")
    return UnitState(active, info.word(), pid, _restarts(info))
