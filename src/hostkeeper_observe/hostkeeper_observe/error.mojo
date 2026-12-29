# =============================================================================
# error.mojo -- the errors of the ports.
# =============================================================================
#
# The port of crates/hostkeeper-observe/src/error.rs. Every error carries what failed and why, as text for the operator; the
# observer turns each into an `unobserved` round (or, for an unreachable health URL of a running unit, an unhealthy one),
# never into a state of the service.
#
# Deviations from the Rust: an enum with data is a struct with a `kind` and all the fields (H16's shape); each writes the text
# of its `thiserror` message word for word.
# =============================================================================


struct ObserveError(Copyable, Equatable, Movable, Writable):
    """A port could not make its observation."""

    comptime MANAGER: Int = 0
    """The service manager could not be asked about `unit`, or its answer could not be read."""
    comptime PROCESS: Int = 1
    """Process `pid` could not be read (its stat, or the file it runs)."""
    comptime UNREACHABLE: Int = 2
    """The health URL was asked and did not answer over HTTP: refused, reset, timed out, or no status line."""
    comptime PROBE: Int = 3
    """The health probe could not be made at all."""
    var kind: Int
    """Which error this is."""
    var unit: String
    """The unit of `MANAGER`."""
    var pid: UInt32
    """The process of `PROCESS`."""
    var url: String
    """The URL of `UNREACHABLE` and `PROBE`."""
    var why: String
    """What failed."""

    def __init__(out self, kind: Int, unit: String, pid: UInt32, url: String, why: String):
        self.kind = kind
        self.unit = unit.copy()
        self.pid = pid
        self.url = url.copy()
        self.why = why.copy()

    @staticmethod
    def manager(unit: String, why: String) -> Self:
        """The manager cannot tell the state of `unit`."""
        return Self(Self.MANAGER, unit, 0, String(), why)

    @staticmethod
    def process(pid: UInt32, why: String) -> Self:
        """Process `pid` cannot be read."""
        return Self(Self.PROCESS, String(), pid, String(), why)

    @staticmethod
    def unreachable(url: String, why: String) -> Self:
        """`url` did not answer."""
        return Self(Self.UNREACHABLE, String(), 0, url, why)

    @staticmethod
    def probe(url: String, why: String) -> Self:
        """The probe of `url` could not be made."""
        return Self(Self.PROBE, String(), 0, url, why)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.unit == other.unit
            and self.pid == other.pid
            and self.url == other.url
            and self.why == other.why
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The text of the Rust message."""
        if self.kind == Self.MANAGER:
            writer.write("the service manager cannot tell the state of ", self.unit, ": ", self.why)
        elif self.kind == Self.PROCESS:
            writer.write("process ", self.pid, " cannot be read: ", self.why)
        elif self.kind == Self.UNREACHABLE:
            writer.write(self.url, " did not answer: ", self.why)
        else:
            writer.write("the probe of ", self.url, " could not be made: ", self.why)


struct RunError(Copyable, Equatable, Movable, Writable):
    """A command could not be run to its end."""

    comptime EMPTY: Int = 0
    """The argv was empty."""
    comptime FAILED: Int = 1
    """The program could not be started, read or waited for."""
    comptime TIMED_OUT: Int = 2
    """The program did not finish within its deadline, and was killed."""
    var kind: Int
    """Which error this is."""
    var program: String
    """The program of `FAILED` and `TIMED_OUT`."""
    var why: String
    """What failed, of `FAILED`."""

    def __init__(out self, kind: Int, program: String, why: String):
        self.kind = kind
        self.program = program.copy()
        self.why = why.copy()

    @staticmethod
    def empty() -> Self:
        """There is no program to run."""
        return Self(Self.EMPTY, String(), String())

    @staticmethod
    def failed(program: String, why: String) -> Self:
        """`program` cannot be run."""
        return Self(Self.FAILED, program, why)

    @staticmethod
    def timed_out(program: String) -> Self:
        """`program` did not finish in time."""
        return Self(Self.TIMED_OUT, program, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.program == other.program and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The text of the Rust message."""
        if self.kind == Self.EMPTY:
            writer.write("there is no program to run")
        elif self.kind == Self.FAILED:
            writer.write("cannot run ", self.program, ": ", self.why)
        else:
            writer.write(self.program, " did not finish within its deadline and was killed")
