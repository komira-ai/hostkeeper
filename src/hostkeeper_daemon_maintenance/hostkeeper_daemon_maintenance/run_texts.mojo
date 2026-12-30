# =============================================================================
# run_texts.mojo -- the words of a step's end, as the daemon says them in a halt, a deferral and a log line.
# =============================================================================
#
# The port of `ended` and `launch_failed` of crates/hostkeeper-daemon/src/maintenance_run/launch.rs (lines 326-361): the two text
# builders of the launch module, without the launcher. `ended` reads a step's exit: `exit <code>` (or `ended with no exit code`),
# then `, <reason>` and `: <detail>` when the last line the hook wrote is a strict step report that names them. `launch_failed`
# says a launcher failed and what became of its unit.
#
# Deviations from the Rust: `launch_failed` takes the words of the stop that the daemon package's adapter already made
# (`ctx.launcher.stop(unit)`), so this module owns no launcher and is tested without a rig; a last line that is not a strict report
# (`StepReport.parse_line` refuses) is dropped, as in the Rust.
# =============================================================================

from hostkeeper_hook import StepReport
from hostkeeper_steps.launcher import StepExit


def ended(exit: StepExit) -> String:
    """The words of a step's end: `exit N` or `ended with no exit code`, then `, reason` and `: detail` from a strict report last line."""
    var code = String("ended with no exit code")
    if exit.code:
        code = "exit " + String(exit.code.value())
    if not exit.last_line:
        return code^
    var report: StepReport
    try:
        report = StepReport.parse_line(exit.last_line.value())
    except:
        return code^
    if not report.reason:
        return code^
    if report.detail:
        return code + ", " + report.reason.value() + ": " + report.detail.value()
    return code + ", " + report.reason.value()


def launch_failed(error: String, unit: String, stop_failure: Optional[String]) -> String:
    """`the launcher failed: <error>`; with a failed stop of `unit`: `the launcher failed: <error>; its unit <unit> was not stopped: <stop_failure>`."""
    if stop_failure:
        return "the launcher failed: " + error + "; its unit " + unit + " was not stopped: " + stop_failure.value()
    return "the launcher failed: " + error
