# =============================================================================
# mac_run.mojo -- what one of a Mac's programs printed: the run every Mac source shares.
# =============================================================================
#
# The port of `run_bytes` and `run_text` of crates/hostkeeper-daemon/src/mac_health.rs, which every Mac source runs its programs by.
# They are here, not in `mac_health`, because the disk and thermal sources call them and `mac_health` makes those sources.
#
# Deviations from the Rust:
#   * The program runs through `hostkeeper_observe`'s `CommandRunner`, the program first in the argv, where the Rust has a
#     `Launchctl` over one program; its deadline is `boot_time.TOOL_DEADLINE_MS`. The reason of a program that did not run is the
#     runner's error text (`cannot run <program>: <why>`).
#   * An error is a `raise` of the reason, where the Rust returns `Err(reason)`.
#   * Output the runner says it cut (`truncated`) is the bytes it kept, as the Rust runner's capped output is.
# =============================================================================

from hostkeeper_observe.ports import CommandRunner
from hostkeeper_steps._text import utf8_lossy

from hostkeeper_daemon_health.boot_time import TOOL_DEADLINE_MS


def run_bytes[R: CommandRunner](runner: R, argv: List[String], name: String) raises -> List[UInt8]:
    """What the program `argv` printed, when it ran and exited 0; raises why not otherwise, the program named `name`."""
    var output: List[UInt8]
    var code: Optional[Int32]
    try:
        var done = runner.run(argv, TOOL_DEADLINE_MS)
        code = done.exit_code.copy()
        output = done.stdout.copy()
    except e:
        raise Error(name + " did not run: " + String(e))
    if not code:
        raise Error(name + " was ended by a signal")
    if code.value() != 0:
        raise Error(name + " exited " + String(code.value()))
    return output^


def run_text[R: CommandRunner](runner: R, argv: List[String], name: String) raises -> String:
    """What the program `argv` printed, as text, when it ran and exited 0; raises why not otherwise (`run_bytes`)."""
    return utf8_lossy(Span(run_bytes(runner, argv, name)))
