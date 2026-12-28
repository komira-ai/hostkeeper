# =============================================================================
# ports.mojo -- the ports the observer reads the host through, and the values they answer with.
# =============================================================================
#
# The port of crates/hostkeeper-observe/src/ports.rs. Each port has a real adapter in this package (`systemd`, `proc`,
# `health`, `command`) and a fake in `fake` and `fake_io`; the observer itself knows only these traits.
#
# Deviations from the Rust: a `Duration` is milliseconds (`connect_ms`, `read_ms`, `deadline_ms`); `[u8; 32]` is `Digest`; an
# enum is a struct over an integer; the traits are traits of handles (a copy shares the state of the fake behind it, where
# Rust shares an `Arc`), and their methods raise the typed error where Rust returns a `Result`; the Rust `Send + Sync` bound is
# not written (the observer is shared by handles, never by borrowing).
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_config._text import same_optional

from hostkeeper_observe.error import ObserveError, RunError
from hostkeeper_observe.limits import Digest, debug_i32, debug_u32
from hostkeeper_observe.url import HealthUrl


@fieldwise_init
struct ActiveState(Equatable, ImplicitlyCopyable, Movable, Writable):
    """What the service manager says of one unit's activity."""

    var _value: Int

    comptime ACTIVE = ActiveState(0)
    """Running (systemd `active`, `reloading` or `refreshing`)."""
    comptime INACTIVE = ActiveState(1)
    """Not running, and not failed."""
    comptime FAILED = ActiveState(2)
    """Not running, after a failure."""
    comptime ACTIVATING = ActiveState(3)
    """Starting."""
    comptime DEACTIVATING = ActiveState(4)
    """Stopping."""
    comptime NOT_FOUND = ActiveState(5)
    """The manager knows no such unit (systemd `LoadState=not-found`)."""

    def lower(self) -> String:
        """The Debug name in lower case: `format!("{active:?}").to_lowercase()`."""
        return String(self).lower()

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Active`, `Inactive`, `Failed`, `Activating`, `Deactivating`, `NotFound`."""
        if self._value == 0:
            writer.write("Active")
        elif self._value == 1:
            writer.write("Inactive")
        elif self._value == 2:
            writer.write("Failed")
        elif self._value == 3:
            writer.write("Activating")
        elif self._value == 4:
            writer.write("Deactivating")
        else:
            writer.write("NotFound")


struct UnitRestarts(Copyable, Equatable, Movable, Writable):
    """How one unit has restarted, as the service manager counts it (systemd's `NRestarts`, `Result`, `ExecMainCode` and
    `ExecMainStatus`; launchd's `runs` less the first, and its last exit)."""

    var count: UInt32
    """The manager's count of the unit's automatic restarts. systemd sets it back to 0 when the unit is started or restarted by
    hand, so a restart by a deploy is never counted."""
    var result: String
    """The unit's last result in the manager's words (`success`, `exit-code`, `signal`, `core-dump`, `start-limit-hit`, ...);
    empty when it gives none."""
    var exit_status: Optional[Int32]
    """The exit code of the unit's main process when it last exited by itself (systemd `ExecMainCode=1`); none when no main
    process has exited, or a signal ended it."""

    def __init__(out self, count: UInt32, result: String, exit_status: Optional[Int32]):
        self.count = count
        self.result = result.copy()
        self.exit_status = exit_status.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.count == other.count
            and self.result == other.result
            and same_optional(self.exit_status, other.exit_status)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        writer.write(
            "UnitRestarts { count: ", self.count, ", result: ", debug_str(self.result), ", exit_status: ",
            debug_i32(self.exit_status), " }",
        )


struct UnitState(Copyable, Equatable, Movable, Writable):
    """One unit as the service manager reports it."""

    var active: ActiveState
    """The unit's activity."""
    var sub: String
    """The manager's finer state (systemd `SubState`: `running`, `exited`, `dead`, ...), for the operator only; no decision
    reads it."""
    var main_pid: Optional[UInt32]
    """The unit's main process, none when it has none (systemd `MainPID=0`, such as a `oneshot` unit with `RemainAfterExit`)."""
    var restarts: Optional[UnitRestarts]
    """How the unit has restarted; none where the manager keeps no restart counter (OpenRC, a systemd unit type with no
    `NRestarts`, a launchd job whose `launchctl print` has no `runs`, a unit the manager does not know)."""

    def __init__(
        out self, active: ActiveState, sub: String, main_pid: Optional[UInt32], restarts: Optional[UnitRestarts]
    ):
        self.active = active
        self.sub = sub.copy()
        self.main_pid = main_pid.copy()
        self.restarts = restarts.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.active == other.active
            and self.sub == other.sub
            and same_optional(self.main_pid, other.main_pid)
            and same_optional(self.restarts, other.restarts)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        writer.write("UnitState { active: ", self.active, ", sub: ", debug_str(self.sub), ", main_pid: ", debug_u32(self.main_pid))
        if self.restarts:
            writer.write(", restarts: Some(", self.restarts.value(), ") }")
        else:
            writer.write(", restarts: None }")


trait ServiceManager(Copyable, Deinitable, Movable):
    """The service manager: systemd on Linux (`systemd`), OpenRC and launchd elsewhere."""

    def unit_state(self, unit: String) raises ObserveError -> UnitState:
        """The state of `unit`. A unit the manager does not know is a state with `ActiveState.NOT_FOUND`; the error means the
        manager could not be asked or its answer could not be read, and is never a state."""
        ...


@fieldwise_init
struct ProcessIdentity(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A process told apart from any later one that reuses its pid."""

    var pid: UInt32
    """The process id."""
    var start_time: UInt64
    """When it started, in clock ticks since boot (field 22 of `/proc/<pid>/stat`)."""

    def __eq__(self, other: Self) -> Bool:
        return self.pid == other.pid and self.start_time == other.start_time

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        writer.write("ProcessIdentity { pid: ", self.pid, ", start_time: ", self.start_time, " }")


@fieldwise_init
struct ExeStat(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The size and modification time of the file a process runs, the part of the digest cache's key that changes when the
    executable is rewritten in place."""

    var size: UInt64
    """The size in bytes."""
    var mtime_secs: Int64
    """The modification time, whole seconds since the epoch."""
    var mtime_nanos: Int64
    """The nanoseconds past `mtime_secs`."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.size == other.size
            and self.mtime_secs == other.mtime_secs
            and self.mtime_nanos == other.mtime_nanos
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        writer.write(
            "ExeStat { size: ", self.size, ", mtime_secs: ", self.mtime_secs, ", mtime_nanos: ", self.mtime_nanos, " }"
        )


trait ProcessProbe(Copyable, Deinitable, Movable):
    """The running processes: `/proc` on Linux (`proc`)."""

    def identity(self, pid: UInt32) raises ObserveError -> ProcessIdentity:
        """Who `pid` is now."""
        ...

    def exe_stat(self, pid: UInt32) raises ObserveError -> ExeStat:
        """The size and modification time of the file `pid` runs (the inode behind `/proc/<pid>/exe`, even when its path was
        replaced)."""
        ...

    def exe_digest(self, pid: UInt32) raises ObserveError -> Digest:
        """The SHA-256 of the file `pid` runs, read through `/proc/<pid>/exe`."""
        ...


struct HealthReply(Copyable, Equatable, Movable, Writable):
    """What a health URL answered."""

    var status: UInt16
    """The HTTP status code."""
    var body_bytes_read: Int
    """How many bytes after the header block were read (never more than the read cap allows)."""
    var body: List[UInt8]
    """The first bytes of the body, at most `MAX_BODY_BYTES`: read only when the status is not 2xx, empty otherwise."""

    def __init__(out self, status: UInt16, body_bytes_read: Int, body: List[UInt8]):
        self.status = status
        self.body_bytes_read = body_bytes_read
        self.body = body.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.status == other.status
            and self.body_bytes_read == other.body_bytes_read
            and self.body == other.body
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it, the body as a count of bytes."""
        writer.write(
            "HealthReply { status: ", self.status, ", body_bytes_read: ", self.body_bytes_read, ", body: [",
            len(self.body), " bytes] }",
        )


@fieldwise_init
struct Deadline(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """How long a probe may wait: to connect, and for each read or write after that. The caller derives it from its own clock
    and interval; the observer never sleeps."""

    var connect_ms: UInt64
    """Milliseconds to connect."""
    var read_ms: UInt64
    """Milliseconds for each read or write."""

    def __eq__(self, other: Self) -> Bool:
        return self.connect_ms == other.connect_ms and self.read_ms == other.read_ms

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it, in milliseconds."""
        writer.write("Deadline { connect: ", self.connect_ms, "ms, read: ", self.read_ms, "ms }")


trait HealthClient(Copyable, Deinitable, Movable):
    """The health probe: one HTTP GET (`health`)."""

    def get(self, url: HealthUrl, deadline: Deadline) raises ObserveError -> HealthReply:
        """GETs `url` once, following no redirect. The error is `ObserveError.UNREACHABLE` when the transport failed (refused,
        reset, timed out, no HTTP answer) and `ObserveError.PROBE` when the probe could not be made at all."""
        ...


trait ExpectedExe(Copyable, Deinitable, Movable):
    """The digest the executable of a version must have, from what was sealed when the version was verified. The daemon
    implements it over the sealed package tree."""

    def digest(self, service: String, version: String) -> Optional[Digest]:
        """The SHA-256 the main executable of `version` of `service` has, or none when it is not known (no seal, or no
        executable recorded): the version is then reported unconfirmed, never guessed."""
        ...


struct CommandOutput(Copyable, Equatable, Movable, Writable):
    """What a finished command printed and how it ended."""

    var exit_code: Optional[Int32]
    """The exit code; none when a signal ended it."""
    var stdout: List[UInt8]
    """Standard output, at most the runner's cap."""
    var truncated: Bool
    """Whether the command printed more than the cap: `stdout` keeps the cap's worth, and the rest was read and dropped."""

    def __init__(out self, exit_code: Optional[Int32], stdout: List[UInt8], truncated: Bool):
        self.exit_code = exit_code.copy()
        self.stdout = stdout.copy()
        self.truncated = truncated

    def __eq__(self, other: Self) -> Bool:
        return (
            same_optional(self.exit_code, other.exit_code)
            and self.stdout == other.stdout
            and self.truncated == other.truncated
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it, the output as a count of bytes."""
        writer.write(
            "CommandOutput { exit_code: ", debug_i32(self.exit_code), ", stdout: [", len(self.stdout), " bytes], truncated: ",
            self.truncated, " }",
        )


trait CommandRunner(Copyable, Deinitable, Movable):
    """Runs a program: argv in, bounded standard output and the exit code out. The systemd adapter runs `systemctl show`
    through it (`command` is the real one)."""

    def run(self, argv: List[String], deadline_ms: UInt64) raises RunError -> CommandOutput:
        """Runs `argv` (`argv[0]` is the program) and waits at most `deadline_ms` milliseconds for it."""
        ...
