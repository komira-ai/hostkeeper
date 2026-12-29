# =============================================================================
# builtin_wait.mojo -- the waits of the daemon's built-in steps and of a force: start the units of a run set and wait for it to be
# live, then (a force) watch the units seen active for a settle window.
# =============================================================================
#
# The port of the head of crates/hostkeeper-daemon/src/builtin.rs (lines 40 to 197): `start_and_wait`, `start_and_settle` and
# the three helpers they share. They stand in a module of their own, below `builtin` and below `verbs_force`, so that the force
# (which owns the poll interval in Rust, `verbs::force::FORCE_POLL_SECS`) and the built-in steps (which use it) do not import
# each other: `FORCE_POLL_SECS` is defined here, and `verbs_force` imports it from here.
#
# A run set is live when any one of its units is active, as the observer reads it (`hostkeeper_observe`): a standby unit kept
# inactive by design (one of tierstore's two instances) neither fails a cutover nor holds a verify (design 5.6 and 5.8).
#
# No wall-clock call is made: only `clock.mono_secs()` and `clock.sleep_secs()` (rule T10), so a fake clock that advances by the
# seconds it is asked to sleep decides every wait.
#
# Deviations from the Rust:
#   * The Rust `Result<(), String>` is `raises String` (the repository's typed raises need a Writable error type, and a `String`
#     is one); an error of the service manager is raised as the text of its `Display`.
#   * `wait_live` and `settle` are the private `_wait_live` and `_settle`.
#   * `restarted` is a list of unit names (the Rust `BTreeSet`); only its membership is read.
# =============================================================================

from hostkeeper_placed.unit_control import UnitControl
from hostkeeper_steps.clock import StepClock

comptime FORCE_POLL_SECS: UInt64 = 1
"""How often a unit is asked whether it is active, in seconds of the daemon's clock: a force's look, and the built-in steps'
(`verbs/force/mod.rs:87`)."""

comptime POLL_SECS: UInt64 = FORCE_POLL_SECS
"""The built-in steps' poll interval (`builtin.rs:48`)."""


def start_and_wait[
    U: UnitControl, C: StepClock
](units: U, clock: C, run: List[String], bound_secs: UInt64, bound_name: String) raises String:
    """Starts each of `run`, then asks after them until one has been seen active, every `POLL_SECS` on `clock`, within
    `bound_secs` of the start: the run set is live, as the observer reads it, and a unit kept inactive by design is a standby. An
    answer that is an error counts as not active; an empty `run` has nothing to wait for. The error names what failed to start,
    or every unit when none was active in time."""
    _ = _wait_live(units, clock, run, bound_secs, bound_name)


def start_and_settle[
    U: UnitControl, C: StepClock
](
    units: U,
    clock: C,
    run: List[String],
    start_secs: UInt64,
    start_name: String,
    settle_secs: UInt64,
) raises String:
    """`start_and_wait`, then the force's settle: the units seen active when the run set was live are watched for `settle_secs`
    more, every `POLL_SECS` on `clock`. A watched unit that is not active at a look (not loaded, or loaded and not running, or
    not answering) is started once more, each unit once, and the window begins again at that start; a watched unit that was
    started again and is not active at a later look, or whose start fails, is an error naming it. A unit not active at the look
    that found the set live is not watched, whether a standby or a sibling slow to start: the run set is live as the observer
    reads it, one unit active. The last look of the window is the last thing asked of the units."""
    var watched = _wait_live(units, clock, run, start_secs, start_name)
    _settle(units, clock, watched, settle_secs)


def _spent[C: StepClock](clock: C, began: UInt64) -> UInt64:
    """The seconds of `clock` since `began`, never below zero."""
    var now = clock.mono_secs()
    if now > began:
        return now - began
    return 0


def _wait_live[
    U: UnitControl, C: StepClock
](units: U, clock: C, run: List[String], bound_secs: UInt64, bound_name: String) raises String -> List[String]:
    """Starts each of `run` and waits for the run set to be live as `start_and_wait` does; the units found active at the look that
    ended the wait, in the order of `run`."""
    for unit in run:
        try:
            units.start_unit(unit)
        except e:
            raise String(e)
    # The wait is of this process, so of this boot: the monotonic clock alone measures it, and an unreadable boot id never makes
    # it endless.
    var began = clock.mono_secs()
    while True:
        var active = active_units(units, run)
        if len(run) == 0 or len(active) > 0:
            return active^
        var spent = _spent(clock, began)
        if spent >= bound_secs:
            raise String("not active within ", bound_name, " (", bound_secs, "): ", ", ".join(run))
        clock.sleep_secs(min(POLL_SECS, bound_secs - spent))


def _settle[
    U: UnitControl, C: StepClock
](units: U, clock: C, watched: List[String], settle_secs: UInt64) raises String:
    """Watches `watched` for `settle_secs` of `clock`, as `start_and_settle` says."""
    var restarted = List[String]()
    var began = clock.mono_secs()
    while True:
        var down = List[String]()
        for unit in watched:
            if not _is_active(units, unit):
                down.append(unit)
        var again = List[String]()
        for unit in down:
            if unit in restarted:
                again.append(unit)
        if len(again) > 0:
            raise String(
                ", ".join(again),
                ": was active, stopped, and was not active again after one more start, within force_settle_secs (",
                settle_secs,
                ")",
            )
        if len(down) > 0:
            for unit in down:
                try:
                    units.start_unit(unit)
                except e:
                    raise String(unit, ": was active, stopped, and starting it again failed: ", String(e))
                restarted.append(unit)
            began = clock.mono_secs()
            # The next look is a poll later: a unit started a moment ago is not asked at once.
            clock.sleep_secs(min(POLL_SECS, settle_secs))
            continue
        var spent = _spent(clock, began)
        if spent >= settle_secs:
            return
        clock.sleep_secs(min(POLL_SECS, settle_secs - spent))


def _is_active[U: UnitControl](units: U, unit: String) -> Bool:
    """Whether `unit` is active now; an answer that is an error is not active."""
    try:
        return units.is_active(unit)
    except:
        return False


def active_units[U: UnitControl](units: U, run: List[String]) -> List[String]:
    """The units of `run` that are active now, in order: an answer that is an error is not active."""
    var out = List[String]()
    for unit in run:
        if _is_active(units, unit):
            out.append(unit)
    return out^


def is_live[U: UnitControl](units: U, run: List[String]) -> Bool:
    """Whether the run set `run` is live: one of its units is active (an answer that is an error is not), or it has none."""
    if len(run) == 0:
        return True
    for unit in run:
        if _is_active(units, unit):
            return True
    return False
