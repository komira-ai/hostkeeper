# =============================================================================
# hook_log.mojo -- the hook's log. The host's step launcher runs a step with `systemd-run --pipe`, so what the hook writes reaches
# the daemon and not the journal of the step's unit; the launcher keeps the last `RING_BYTES` of each stream and hands them here
# after every run. The standard error of the hook is its log: each line that is not blank goes to the daemon's standard error (the
# daemon's journal) under the name of the step's unit. Standard output is not logged: its last line is the step's report, which the
# step record keeps.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/hook_log.rs.
#
# Deviations from the Rust: the `&mut dyn Write` of `write_hook_log` is the trait `LogOut` (a test passes a recording writer);
# `StderrOut` is the real one and writes through `_sys.write_stderr` (no `dup2`, no FFI), whose errors are dropped, so it never
# raises. `log_hook_output` is the `log` of `StderrLog`, the `StepLog` of the host's launcher.
# =============================================================================

from hostkeeper_steps._sys import IoError
from hostkeeper_steps._text import utf8_lossy
from hostkeeper_steps.step_log import Captured, StepLog

from hostkeeper_daemon._sys import write_stderr

comptime DROPPED = "(the beginning of the hook's standard error was dropped)"
"""The line put before a hook's log when the launcher dropped the beginning of it."""


def hook_log_lines(unit: String, captured: Captured) -> List[String]:
    """The lines of the daemon's log for one run of a step in `unit`: each line of the kept standard error that is not blank, as
    `hostkeeper daemon: <unit>: <line>` (a carriage return before the line feed dropped, bytes that are not UTF-8 replaced), after
    a `DROPPED` line when the launcher kept only the end of it. No lines when the hook wrote nothing but blank lines."""
    var bytes = captured.stderr.bytes()
    var text = utf8_lossy(Span(bytes))
    var lines = List[String]()
    for part in text.split("\n"):
        var line = String(part)
        if line.endswith("\r"):
            var kept = String(line[byte=0 : line.byte_length() - 1])
            line = kept^
        var stripped = String(line.strip())
        if stripped.byte_length() == 0:
            continue
        lines.append("hostkeeper daemon: " + unit + ": " + line)
    if captured.stderr.cut() and len(lines) > 0:
        lines.insert(0, "hostkeeper daemon: " + unit + ": " + String(DROPPED))
    return lines^


trait LogOut(Movable, Deinitable):
    """Where the hook's log is written: the Rust `&mut dyn Write`."""

    def write_all(mut self, text: String) raises IoError:
        """Writes `text` whole."""
        ...


struct StderrOut(LogOut, Copyable, Movable):
    """The daemon's standard error."""

    def __init__(out self):
        pass

    def write_all(mut self, text: String) raises IoError:
        """Writes `text` to standard error; a write that fails is dropped, as the step is not affected."""
        write_stderr(text)


def write_hook_log[W: LogOut](mut out: W, unit: String, captured: Captured) raises IoError:
    """Writes `hook_log_lines` to `out`, one line each, ending in a line feed."""
    var lines = hook_log_lines(unit, captured)
    for i in range(len(lines)):
        out.write_all(lines[i] + "\n")


struct StderrLog(StepLog, Copyable, Movable):
    """The `StepLog` of the host's launcher: `hook_log_lines` to the daemon's standard error. A standard error that cannot be
    written loses the lines; the step is not affected."""

    def __init__(out self):
        pass

    def log(self, unit: String, captured: Captured):
        """Writes the hook's log of the run of `unit`."""
        var out = StderrOut()
        try:
            write_hook_log(out, unit, captured)
        except:
            pass
