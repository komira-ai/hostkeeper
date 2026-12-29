# =============================================================================
# systemd.mojo -- the real `ServiceManager` on Linux: one `systemctl show` per unit, run through a `CommandRunner`, and its
# properties read.
# =============================================================================
#
# The port of crates/hostkeeper-observe/src/systemd.rs. `systemctl show` of `SHOW_PROPERTIES` (`ActiveState`, `SubState`,
# `MainPID`, `LoadState`, `NRestarts`, `Result`, `ExecMainCode`, `ExecMainStatus`) `-- <unit>` prints one `Key=Value` line per
# property it has. `LoadState=not-found` is `ActiveState.NOT_FOUND` whatever the other properties say; otherwise `ActiveState`
# decides (`active`, `reloading` and `refreshing` are running). `MainPID=0` is no main process. A failure to run, a deadline
# passed, an exit other than 0, output past the runner's cap, a missing one of the first four properties, an `ActiveState` this
# module does not know or a `MainPID` that is not a number is an error, never a state.
#
# The unit's restarts (`UnitRestarts`) are read from the other four: `NRestarts`, the count; `Result`, the last result (empty
# when it is not printed); and the exit code `ExecMainStatus` when `ExecMainCode=1` (the main process exited by itself; 2 and 3
# are a signal, 0 no exit yet). A unit with no `NRestarts` (a systemd before 235, a unit type that is not a service) or not
# found has no restarts. An `NRestarts`, or with `ExecMainCode=1` an `ExecMainStatus`, that is not a number is an error, like a
# `MainPID` that is not.
#
# This is the only module that knows systemd; launchd gets its own adapter of the same port.
#
# Deviations from the Rust: the deadline is milliseconds; the properties are a `Dict` (a later line of the same key wins, as in
# the `BTreeMap` collected from the lines); a number is read by `_parse_u32` and `_parse_i32`, which accept what Rust's `parse`
# does (an optional `+`, and `-` for `i32`, then digits, within the range).
# =============================================================================

from hostkeeper_config import debug_str

from hostkeeper_steps._text import is_utf8

from hostkeeper_observe.error import ObserveError
from hostkeeper_observe.ports import ActiveState, CommandOutput, CommandRunner, ServiceManager, UnitRestarts, UnitState

comptime SHOW_PROPERTIES = "--property=ActiveState,SubState,MainPID,LoadState,NRestarts,Result,ExecMainCode,ExecMainStatus"
"""The properties asked for."""


struct SystemdManager[R: CommandRunner](ServiceManager, Copyable, Movable):
    """The service manager over `systemctl`."""

    var runner: Self.R
    """What runs `systemctl`."""
    var deadline_ms: UInt64
    """How long to wait for each answer, in milliseconds."""

    def __init__(out self, var runner: Self.R, deadline_ms: UInt64):
        """Asks systemd through `runner`, waiting at most `deadline_ms` milliseconds for each answer."""
        self.runner = runner^
        self.deadline_ms = deadline_ms

    def unit_state(self, unit: String) raises ObserveError -> UnitState:
        """The state of `unit` from one `systemctl show`."""
        var argv = List[String]()
        argv.append("systemctl")
        argv.append("show")
        argv.append(String(SHOW_PROPERTIES))
        argv.append("--")
        argv.append(unit)
        var got = Optional[CommandOutput]()
        try:
            got = Optional[CommandOutput](self.runner.run(argv, self.deadline_ms))
        except e:
            raise ObserveError.manager(unit, String(e))
        var out = got.value().copy()
        if out.exit_code and out.exit_code.value() == 0:
            if out.truncated:
                raise ObserveError.manager(unit, "systemctl show printed more than its cap")
            return _parse_show(unit, out.stdout)
        var how = String("a signal")
        if out.exit_code:
            how = "code " + String(out.exit_code.value())
        raise ObserveError.manager(unit, "systemctl show exited with " + how)


def _parse_u32(text: String) -> Optional[UInt32]:
    """`text` as Rust's `u32::from_str` reads it: an optional `+`, then digits, within the range."""
    var bytes = text.as_bytes()
    var i = 0
    if i < len(bytes) and bytes[i] == UInt8(ord("+")):
        i += 1
    if i >= len(bytes):
        return None
    var value = UInt64(0)
    while i < len(bytes):
        var b = bytes[i]
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return None
        value = value * 10 + UInt64(b - UInt8(ord("0")))
        if value > UInt64(4294967295):
            return None
        i += 1
    return Optional[UInt32](UInt32(value))


def _parse_i32(text: String) -> Optional[Int32]:
    """`text` as Rust's `i32::from_str` reads it: an optional sign, then digits, within the range."""
    var bytes = text.as_bytes()
    var i = 0
    var negative = False
    if i < len(bytes) and (bytes[i] == UInt8(ord("+")) or bytes[i] == UInt8(ord("-"))):
        negative = bytes[i] == UInt8(ord("-"))
        i += 1
    if i >= len(bytes):
        return None
    var value = Int64(0)
    while i < len(bytes):
        var b = bytes[i]
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return None
        value = value * 10 + Int64(b - UInt8(ord("0")))
        if value > Int64(2147483648):
            return None
        i += 1
    if negative:
        value = -value
    if value > Int64(2147483647) or value < Int64(-2147483648):
        return None
    return Optional[Int32](Int32(value))


def _properties(text: String) -> Dict[String, String]:
    """The `Key=Value` lines of `text`: a line with no `=` is skipped, a later line of the same key wins."""
    var out = Dict[String, String]()
    var start = 0
    var bytes = text.as_bytes()
    var n = len(bytes)
    while start <= n:
        var end = start
        while end < n and bytes[end] != UInt8(ord("\n")):
            end += 1
        var stop = end
        if stop > start and bytes[stop - 1] == UInt8(ord("\r")):
            stop -= 1
        var eq = start
        while eq < stop and bytes[eq] != UInt8(ord("=")):
            eq += 1
        if eq < stop:
            out[String(unsafe_from_utf8=bytes[start:eq])] = String(unsafe_from_utf8=bytes[eq + 1 : stop])
        start = end + 1
    return out^


def _exit_status(unit: String, properties: Dict[String, String]) raises ObserveError -> Optional[Int32]:
    """The main process's exit code: `ExecMainStatus` when `ExecMainCode` is 1 (`CLD_EXITED`), and none for any other code (a
    signal, or no exit yet) or none printed."""
    var code = properties.get("ExecMainCode")
    if not code or code.value() != "1":
        return None
    var status = properties.get("ExecMainStatus", String())
    var parsed = _parse_i32(status)
    if not parsed:
        raise ObserveError.manager(unit, "ExecMainStatus " + debug_str(status) + " is not a number")
    return parsed^


def _property(unit: String, properties: Dict[String, String], key: String) raises ObserveError -> String:
    """The value of `key`, or the error that systemctl printed none."""
    var value = properties.get(key)
    if not value:
        raise ObserveError.manager(unit, "systemctl show printed no " + key)
    return value.value().copy()


def _parse_show(unit: String, stdout: List[UInt8]) raises ObserveError -> UnitState:
    """The unit's state from the output of `systemctl show`."""
    if not is_utf8(Span(stdout)):
        raise ObserveError.manager(unit, "systemctl show printed something that is not UTF-8")
    var properties = _properties(String(unsafe_from_utf8=Span(stdout)))
    var load = _property(unit, properties, "LoadState")
    var active_text = _property(unit, properties, "ActiveState")
    var sub = _property(unit, properties, "SubState")
    var pid_text = _property(unit, properties, "MainPID")
    var main_pid = _parse_u32(pid_text)
    if not main_pid:
        raise ObserveError.manager(unit, "MainPID " + debug_str(pid_text) + " is not a number")
    var active = ActiveState.INACTIVE
    if load == "not-found":
        active = ActiveState.NOT_FOUND
    elif active_text == "active" or active_text == "reloading" or active_text == "refreshing":
        active = ActiveState.ACTIVE
    elif active_text == "inactive":
        active = ActiveState.INACTIVE
    elif active_text == "failed":
        active = ActiveState.FAILED
    elif active_text == "activating":
        active = ActiveState.ACTIVATING
    elif active_text == "deactivating":
        active = ActiveState.DEACTIVATING
    else:
        raise ObserveError.manager(unit, "ActiveState " + debug_str(active_text) + " is not one this daemon knows")
    var restarts = Optional[UnitRestarts]()
    var count_text = properties.get("NRestarts")
    if active != ActiveState.NOT_FOUND and count_text:
        var count = _parse_u32(count_text.value())
        if not count:
            raise ObserveError.manager(unit, "NRestarts " + debug_str(count_text.value()) + " is not a number")
        restarts = Optional[UnitRestarts](
            UnitRestarts(count.value(), properties.get("Result", String()), _exit_status(unit, properties))
        )
    var pid = Optional[UInt32]()
    if main_pid.value() != 0:
        pid = main_pid.copy()
    return UnitState(active, sub, pid, restarts)
