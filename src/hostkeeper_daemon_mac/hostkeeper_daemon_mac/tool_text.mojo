# =============================================================================
# tool_text.mojo -- how the Mac's modules write down how a tool ended.
# =============================================================================
#
# The `failure` and `not_run` functions that crates/hostkeeper-daemon/src/{auto_install,keep_awake}.rs each hold, and the
# `Debug` text of an exit code, written once.
#
# Deviations from the Rust: they are one function each here, taking the module's own prefix (`level=error auto_install: defaults`).
# Not ported: nothing.
# =============================================================================

from hostkeeper_install._text import trim
from hostkeeper_launchd.launchctl import LaunchctlError, LaunchctlOutput


def debug_code(code: Optional[Int]) -> String:
    """An exit code as Rust's `Debug` writes it: `Some(1)` or `None`."""
    if code:
        return "Some(" + String(code.value()) + ")"
    return "None"


def why_not_run(error: LaunchctlError, deadline_secs: UInt64) -> String:
    """Why a tool did not run to an end: the words of its spawn failure, or its deadline."""
    if error.kind == LaunchctlError.SPAWN:
        return error.why.copy()
    return "killed at its deadline of " + String(deadline_secs) + " seconds"


def ended_with(prefix: String, what: String, output: LaunchctlOutput) -> String:
    """`<prefix> <what> ended with <code>: <its error output, trimmed>`."""
    return prefix + " " + what + " ended with " + debug_code(output.code) + ": " + trim(output.stderr_text())


def did_not_run(prefix: String, what: String, error: LaunchctlError, deadline_secs: UInt64) -> String:
    """`<prefix> <what> did not run: <why>`."""
    return prefix + " " + what + " did not run: " + why_not_run(error, deadline_secs)
