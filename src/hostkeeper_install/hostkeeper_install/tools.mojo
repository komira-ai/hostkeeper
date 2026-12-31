# =============================================================================
# tools.mojo -- the tools an installer runs, by absolute path, and the port they run behind (packages design section 5.1).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/tools.rs. On macOS no tool hostkeeper runs fetches (section 5.3); each runs with
# an empty environment, no standard input and a deadline, through `hostkeeper-launchd`'s bounded child-process runner.
#
# Deviations from the Rust: there is no `hostkeeper-launchd` in Mojo, so `ToolOutput` and `ToolError` (the Rust aliases of its
# `LaunchctlOutput` and `LaunchctlError`) are structs here, with `OUTPUT_MAX` of `launchctl.rs`; `ToolError` is one struct with
# a kind and the Rust `Display` text. The deadline is whole seconds (`deadline_secs`). `Tools` is a trait the installers' steps
# are generic over; the macOS `HostTools` is in `host_tools.mojo`.
# =============================================================================

from hostkeeper_install._text import trim, utf8_lossy

comptime OUTPUT_MAX: Int = 64 * 1024
"""The most bytes the runner keeps of each of a tool's streams (`launchctl.rs`)."""


@fieldwise_init
struct Tool(Equatable, ImplicitlyCopyable, Movable):
    """A tool of the Mac's own, run by its absolute path."""

    var _value: Int

    comptime PKGUTIL = Tool(0)
    """`/usr/sbin/pkgutil`: the signature check, the expansion and the receipts."""
    comptime INSTALLER = Tool(1)
    """`/usr/sbin/installer`: the install of a `.pkg`."""
    comptime LSBOM = Tool(2)
    """`/usr/bin/lsbom`: the listing of a `Bom`."""
    comptime LAUNCHCTL = Tool(3)
    """`/bin/launchctl`: a job's enablement."""

    @staticmethod
    def all() -> List[Tool]:
        """Every tool."""
        var out = List[Tool]()
        out.append(Self.PKGUTIL)
        out.append(Self.INSTALLER)
        out.append(Self.LSBOM)
        out.append(Self.LAUNCHCTL)
        return out^

    def path(self) -> String:
        """The tool's absolute path on a Mac."""
        if self == Self.PKGUTIL:
            return "/usr/sbin/pkgutil"
        if self == Self.INSTALLER:
            return "/usr/sbin/installer"
        if self == Self.LSBOM:
            return "/usr/bin/lsbom"
        return "/bin/launchctl"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


struct ToolOutput(Copyable, Movable):
    """What a tool printed, and how it exited (`code` is `None` when it was killed by a signal)."""

    var code: Optional[Int]
    """The exit code."""
    var stdout: List[UInt8]
    """The standard output, to `OUTPUT_MAX` bytes."""
    var stderr: List[UInt8]
    """The standard error, to `OUTPUT_MAX` bytes."""

    def __init__(out self, code: Optional[Int], var stdout: List[UInt8], var stderr: List[UInt8]):
        self.code = code.copy()
        self.stdout = stdout^
        self.stderr = stderr^

    @staticmethod
    def success(stdout: String) -> Self:
        """An output of exit code 0 that printed `stdout` and nothing on standard error."""
        var out = List[UInt8]()
        out.extend(stdout.as_bytes())
        return Self(Optional[Int](0), out^, List[UInt8]())


struct ToolError(Copyable, Equatable, Movable, Writable):
    """Why a tool did not run to its end: it could not be started, or it passed its deadline."""

    comptime SPAWN: Int = 0
    """The command could not be started (`why` is the system's reason)."""
    comptime TIMED_OUT: Int = 1
    """The command's output had not ended by its deadline."""
    var kind: Int
    """Which: `SPAWN` or `TIMED_OUT`."""
    var args: String
    """The arguments, joined by spaces."""
    var why: String
    """`SPAWN`: the system's reason."""

    def __init__(out self, kind: Int, args: String, why: String):
        self.kind = kind
        self.args = args.copy()
        self.why = why.copy()

    @staticmethod
    def spawn(args: String, why: String) -> Self:
        """The command with `args` could not be started, for the reason `why`."""
        return Self(Self.SPAWN, args, why)

    @staticmethod
    def timed_out(args: String) -> Self:
        """The command with `args` did not finish by its deadline and was killed."""
        return Self(Self.TIMED_OUT, args, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.args == other.args and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.SPAWN:
            writer.write("cannot run launchctl ", self.args, ": ", self.why)
        else:
            writer.write("launchctl ", self.args, " did not finish within its deadline and was killed")


trait Tools(Copyable, Deinitable, Movable):
    """Runs a tool with `args` and waits for it at most `deadline_secs`."""

    def run(self, tool: Tool, args: List[String], deadline_secs: UInt64) raises ToolError -> ToolOutput:
        ...


def may_be_cut(stream: Span[UInt8, _]) -> Bool:
    """Whether a stream may have been cut at the runner's cap, so its end is unknown: a listing read from it would be
    incomplete, and is refused instead."""
    return len(stream) >= OUTPUT_MAX


def _pick(bytes: List[UInt8]) -> Optional[String]:
    """The last line of `bytes` that holds anything, trimmed."""
    var lines = utf8_lossy(Span(bytes)).split("\n")
    var at = len(lines)
    while at > 0:
        at -= 1
        var line = trim(String(lines[at]))
        if line.byte_length() > 0:
            return Optional[String](line^)
    return None


def last_line(output: ToolOutput) -> String:
    """The last line of a tool's output that holds anything, from its standard error first, then its standard output: what a
    failure report quotes of `installer`."""
    var from_err = _pick(output.stderr)
    if from_err:
        return from_err.value().copy()
    var from_out = _pick(output.stdout)
    if from_out:
        return from_out.value().copy()
    return String()
