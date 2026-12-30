# =============================================================================
# kernel_journal.mojo -- the journal of the boot before this one, read through `journalctl`.
# =============================================================================
#
# The port of `PreviousBoot`, `JournalError`, `Journal`, `Journalctl` and `journal_args` of
# crates/hostkeeper-daemon/src/kernel_sources.rs (docs/design/host-health-alerts.md sections 3.1, 4.2 and 4.5). Once in each boot
# the boot before is read from the persistent journal (`journalctl --dmesg --boot=-1`, its newest `PREVIOUS_BOOT_LINES` lines):
# the lines logged after the last one the daemon read on `/dev/kmsg` in that boot, which are the lines of its last minute,
# before a crash or a power loss. A host with no `/var/log/journal` has no persistent journal.
#
# `Journalctl` is a program run with a fixed argument list, no shell, its output capped and killed at its deadline; the
# persistent journal is looked for under `root`.
#
# Deviations from the Rust:
#   * The Rust `Launchctl` port (a program fixed at construction) is `hostkeeper_observe.ports.CommandRunner`, whose argv carries
#     the program; its errors read `there is no program to run`, `cannot run <prog>: <why>` and `<prog> did not finish within
#     its deadline and was killed`.
#   * The runner gives no standard error (`CommandOutput` has the standard output and the exit code only), so the Rust's two
#     uses of it cannot be kept: an exit status 1 is read as "the journal holds no boot before this one" (the one answer
#     `journalctl --boot=-1` gives with status 1 when there is none; the Rust also required its message to name a boot), and the
#     `first_line` of an `Ended` error is empty, so the error reads `journalctl ended with status 2: `.
#   * `PreviousBoot` and `JournalError` are structs with a `kind` and the fields of every kind.
#   * A deadline is milliseconds (`JOURNAL_DEADLINE_MS`).
# =============================================================================

from hostkeeper_observe.ports import CommandOutput, CommandRunner

from hostkeeper_steps._sys import join

from hostkeeper_daemon_health.kernel_fs import is_dir
from hostkeeper_daemon_health.kernel_log import KernelLine, parse_journal

comptime JOURNALCTL = "/usr/bin/journalctl"
"""The program the journal of the boot before is read with."""

comptime JOURNAL_DEADLINE_MS: UInt64 = 30_000
"""How long `journalctl` may take, in milliseconds."""

comptime PREVIOUS_BOOT_LINES: Int = 100
"""The newest kernel lines of the boot before that are read."""

comptime PERSISTENT_JOURNAL = "var/log/journal"
"""The persistent journal's directory, under the host's root: without it, journald keeps no boot but this one."""


def journal_args() -> List[String]:
    """The arguments `journalctl` is run with: the kernel's lines of the boot before, newest first, as JSON, with the fields the
    records need."""
    var out = List[String]()
    out.append("--dmesg")
    out.append("--boot=-1")
    out.append("--output=json")
    out.append("--output-fields=MESSAGE,_SOURCE_MONOTONIC_TIMESTAMP")
    out.append("--reverse")
    out.append("--lines=" + String(PREVIOUS_BOOT_LINES))
    out.append("--no-pager")
    out.append("--quiet")
    return out^


struct PreviousBoot(Copyable, Movable):
    """What the journal holds of the boot before this one."""

    comptime NO_JOURNAL: Int = 0
    """The host keeps no persistent journal."""
    comptime LINES: Int = 1
    """The kernel's newest lines of the boot before, oldest first; none when the journal holds no boot before this one."""

    var kind: Int
    var lines: List[KernelLine]
    """`LINES` only."""

    def __init__(out self, kind: Int, var lines: List[KernelLine]):
        self.kind = kind
        self.lines = lines^


struct JournalError(Copyable, Movable, Writable):
    """Why the journal of the boot before could not be read."""

    comptime RUN: Int = 0
    """The program could not be run, or did not end by its deadline: the port's own words (`text`)."""
    comptime ENDED: Int = 1
    """The program ended with a failure: how (`status 2`, `a signal`) and the first line of its standard error."""

    var kind: Int
    var text: String
    var how: String
    var first_line: String

    def __init__(out self, kind: Int, text: String, how: String, first_line: String):
        self.kind = kind
        self.text = text.copy()
        self.how = how.copy()
        self.first_line = first_line.copy()

    @staticmethod
    def run(text: String) -> Self:
        """The program could not be run."""
        return Self(Self.RUN, text, String(), String())

    @staticmethod
    def ended(how: String, first_line: String) -> Self:
        """The program ended with a failure."""
        return Self(Self.ENDED, String(), how, first_line)

    def write_to(self, mut writer: Some[Writer]):
        """The text of the Rust message."""
        if self.kind == Self.RUN:
            writer.write(self.text)
        else:
            writer.write("journalctl ended with ", self.how, ": ", self.first_line)


trait Journal(Movable, Deinitable):
    """The persistent journal."""

    def previous_boot(self) raises JournalError -> PreviousBoot:
        """The kernel's lines of the boot before this one. Raises why they could not be read."""
        ...


struct Journalctl[R: CommandRunner](Journal, Movable):
    """`Journal` through `journalctl` (`journal_args`); the persistent journal is looked for under `root`."""

    var root: String
    var program: Self.R

    def __init__(out self, root: String, var program: Self.R):
        """`program` in the place of `journalctl`, the journal looked for under `root`."""
        self.root = root.copy()
        self.program = program^

    def previous_boot(self) raises JournalError -> PreviousBoot:
        if not is_dir(join(self.root, PERSISTENT_JOURNAL)):
            return PreviousBoot(PreviousBoot.NO_JOURNAL, List[KernelLine]())
        var argv = List[String]()
        argv.append(String(JOURNALCTL))
        argv.extend(journal_args())
        var ran = Optional[CommandOutput]()
        var why = String()
        try:
            ran = Optional[CommandOutput](self.program.run(argv, JOURNAL_DEADLINE_MS))
        except e:
            why = String(e)
        if not ran:
            raise JournalError.run(why)
        var output = ran.take()
        if output.exit_code and output.exit_code.value() == 0:
            return PreviousBoot(PreviousBoot.LINES, parse_journal(Span(output.stdout)))
        if output.exit_code and output.exit_code.value() == 1:
            return PreviousBoot(PreviousBoot.LINES, List[KernelLine]())
        var how = String("a signal")
        if output.exit_code:
            how = "status " + String(output.exit_code.value())
        raise JournalError.ended(how, String())
