# =============================================================================
# stage_programs.mojo -- how the stage runs a program and touches the disk: the two seams and their host implementations.
# =============================================================================
#
# The port of `Programs`, `HostPrograms`, `Disk` and `HostDisk` of crates/hostkeeper-daemon/src/maintenance_hook/linux/stage.rs (lines 120-185)
# and of `LineProcess` of crates/hostkeeper-daemon/src/line_process.rs. A package manager's program runs by its absolute path as the hook's
# user (root), with standard input at its end: a command that may meet the lock (`update`, the download) as a `ToolRunner` run whose output
# is kept to 64 KiB, a listing (a simulation, an estimate) read whole and never cut below `LISTING_OUTPUT_MAX`, since a large upgrade lists more.
#
# Deviations from the Rust:
#   * `Programs` is call-shaped: program, arguments and deadline are arguments of each call (the Rust holds program and deadline in the
#     `Launchctl` / `LineTool` it returns); a listing appends its lines to a `mut` list and returns the exit code (S3);
#   * the environment: the daemon's, less the service manager's, with `LC_ALL=C` and no `LANGUAGE` (`ProcessToolRunner.in_c_locale()`,
#     the lead's ruling R2), where the Rust ran with an empty environment; komira reads an empty environment as "inherit" (S4);
#   * a listing is not read line by line: it is read whole (`run_capped`, at most `LISTING_OUTPUT_MAX` bytes of standard output; the
#     Rust read without a bound) and cut into lines; standard error is not read (the Rust sent it to null); a listing longer than the bound is
#     a failure naming the bound; a listing past its deadline is "killed after <secs> seconds", as the Rust (S4);
#   * `HostDisk` errors carry komira's and the host library's texts after the fixed prefix ("<dir> could not be made: ", "the free
#     space of <dir> could not be read: "), not rustix's.
# =============================================================================

from libc.path_calls import statvfs

from hostkeeper_install._text import lines as split_lines
from hostkeeper_steps._sys import mkdir_p

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolFailure, ToolOutput

comptime LISTING_OUTPUT_MAX: Int = 256 * 1024 * 1024
"""The most standard output of a listing kept; more is a failure."""


trait Programs(Copyable, Deinitable, Movable):
    """How the stage runs the package manager's program."""

    def command(self, program: String, args: List[String], deadline_secs: UInt64) raises ToolFailure -> ToolOutput:
        """Runs `program args` to its end (output kept to 64 KiB each stream); a program that cannot start, or is past its
        deadline, is the `ToolFailure`."""
        ...

    def listing(
        self, program: String, args: List[String], deadline_secs: UInt64, mut lines: List[String]
    ) raises String -> Optional[Int]:
        """Runs `program args`, appends each line of its standard output to `lines`, returns its exit code (none: ended by a
        signal); the error text is what the program could not do (`killed after 600 seconds`, the spawn failure)."""
        ...


trait Disk(Copyable, Deinitable, Movable):
    """The disk the stage downloads to."""

    def make_dir(self, dir: String) raises String:
        """Makes `dir` (a host path) and its parents."""
        ...

    def free_bytes(self, dir: String) raises String -> UInt64:
        """The bytes an unprivileged writer finds free where `dir` is."""
        ...


struct HostPrograms(Programs, Copyable, Movable):
    """The host's programs, on the C locale."""

    var tool: ProcessToolRunner

    def __init__(out self):
        self.tool = ProcessToolRunner.in_c_locale()

    def command(self, program: String, args: List[String], deadline_secs: UInt64) raises ToolFailure -> ToolOutput:
        return self.tool.run(program, args, deadline_secs)

    def listing(
        self, program: String, args: List[String], deadline_secs: UInt64, mut lines: List[String]
    ) raises String -> Optional[Int]:
        var got = Optional[ToolOutput]()
        try:
            got = Optional[ToolOutput](self.tool.run_capped(program, args, deadline_secs, LISTING_OUTPUT_MAX))
        except failure:
            if failure.kind == ToolFailure.TIMED_OUT:
                raise "killed after " + String(deadline_secs) + " seconds"
            raise String(failure)
        var output = got.take()
        var cut = split_lines(output.stdout_text())
        for i in range(len(cut)):
            lines.append(cut[i].copy())
        return output.code


struct HostDisk(Disk, Copyable, Movable, Equatable):
    """The disk of a host root: `/` on a host."""

    var root: HostRoot

    def __init__(out self, var root: HostRoot):
        self.root = root^

    def make_dir(self, dir: String) raises String:
        try:
            mkdir_p(self.root.path(dir))
        except e:
            raise dir + " could not be made: " + e.message

    def free_bytes(self, dir: String) raises String -> UInt64:
        """The filesystem's space an unprivileged writer may use (`f_bavail` times `f_frsize`)."""
        try:
            return UInt64(statvfs(self.root.path(dir)).available_bytes)
        except e:
            raise "the free space of " + dir + " could not be read: " + String(e)

    def __eq__(self, other: Self) -> Bool:
        return self.root == other.root

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
