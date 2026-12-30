# =============================================================================
# alerts.mojo -- the alerts and warnings of the daemon, and where they go.
# =============================================================================
#
# The port of the alert constants and `alert_line`/`warn_line` of
# crates/hostkeeper-daemon/src/boot.rs (lines 82-112) and of `AlertSink` of
# executor.rs (line 61). A leaf: `boot` and `executor` use these names, never
# define them.
#
# Deviations from the Rust:
#   * `AlertSink`, `Arc<dyn Fn(&str)>` in Rust, is a handle over an optional
#     `Notes` capture (the Rust test's `Log`): `stderr()` writes each line to
#     standard error, `into(log)` appends it to `log`. Copies share the capture.
#   * `Log` is the one-method trait the packages, repositories and facts-file
#     code take (the Rust `Log` of the link crate, until H18 lands); the
#     `AlertSink` is its one implementation here, so there is no second sink.
# =============================================================================

from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon._sys import write_stderr

comptime ALERT_UNSTOPPABLE = "unstoppable_unit"
"""The alert of a step the dead-man could not stop."""
comptime ALERT_JOURNAL = "journal_unavailable"
"""The alert of a step record, or the boot id, that cannot be written."""
comptime ALERT_ARTIFACT_CHANGED = "artifact_changed"
"""The alert of a release that is not the one its seal or step record names: a halt."""
comptime ALERT_INTERRUPTED = "order_interrupted"
"""The alert of a hooked order that stopped without a verdict, for any reason but a step that could not be stopped
(`ALERT_UNSTOPPABLE`): its service, its reason and what failed."""
comptime WARN_SWITCH_RETRIED = "switch_retried"
"""The warning of a switch around a hooked step that failed and is tried again."""
comptime ALERT_WATCHER = "watcher_interrupted"
"""The alert of a post-success watcher that stopped without a verdict for another reason."""
comptime ALERT_BOOT_STEP = "boot_step_failed"
"""The alert of a `boot` step that failed or could not be run."""
comptime ALERT_START = "start_incomplete"
"""The alert of a readiness notice that could not be sent, a package directory that could not be listed, a sweep that failed, an
archive version that could not be deleted, or a dangling unit link an earlier move left that could not be removed."""


def alert_line(alert: String, detail: String) -> String:
    """The log line of an alert: error level, with its `alert=` field."""
    return "hostkeeper daemon: level=error alert=" + alert + " " + detail


def warn_line(alert: String, detail: String) -> String:
    """The log line of a warning: a failure the daemon recovers from by itself, with its `alert=` field, at warn level."""
    return "hostkeeper daemon: level=warn alert=" + alert + " " + detail


trait Log(Copyable, Movable, Deinitable):
    """Where the lines of the code that is not a verb go: one line at a time."""

    def line(self, text: String):
        """Writes one line (no line end in `text`)."""
        ...


struct AlertSink(Log, Copyable, Movable):
    """Where the daemon's alerts go, one line each (`alert_line`): standard error, unless a test gives a `Notes` log. A handle: copies
    share the capture. Alerts, warnings and the `Log` lines all go through it."""

    var _capture: Optional[Notes]

    def __init__(out self, capture: Optional[Notes]):
        self._capture = capture.copy()

    @staticmethod
    def stderr() -> Self:
        """The sink of the running daemon: standard error."""
        return Self(Optional[Notes]())

    @staticmethod
    def into(log: Notes) -> Self:
        """The sink that appends each line to `log`."""
        return Self(Optional[Notes](log.copy()))

    def emit(self, line: String):
        """Appends `line` to the capture, or writes it and a line end to standard error."""
        if self._capture:
            self._capture.value().add(line)
        else:
            write_stderr(line + "\n")

    def line(self, text: String):
        """The `Log` method: `emit(text)`."""
        self.emit(text)
