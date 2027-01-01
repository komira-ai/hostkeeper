# =============================================================================
# full_disk_access.mojo -- whether a Mac's Full Disk Access grant is in force for its daemon.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/full_disk_access.rs. The grant is a profile the operator installs; the daemon finds out
# whether it is in force by listing a directory only the grant allows (`TCC_DIR`, the TCC database's), and reports it in every
# heartbeat (`HeartbeatRequest.full_disk_access`). A check lists the directory and opens none of its entries:
#
#   * the listing works: `granted`; the system refuses it for want of permission: `not_granted`; another error: `undetermined`,
#     with the error logged;
#   * a host that is not a Mac is `not_applicable` and never lists anything.
#
# The check is made at the start (and logged), and again at the first read at least `RECHECK_SECS` after the last check, on the
# unix clock, in either direction; a change of state is logged as `<from> -> <to>`, a check that finds the same state logs nothing.
#
# Deviations from the Rust:
#   * `FullDiskAccess`, the `UnixClock` and the log are this module's own (`FullDiskAccess`, `UnixClock`, `Say`): hostkeeper_link,
#     which holds the Rust's, is step H18 and is not on main, and the heartbeat that reads the source is H18's too.
#   * `HostFullDiskAccess.new(...)` takes `mac: Bool` where the Rust takes the platform kind.
#   * The real listing reads the names of the directory (`list_names`) where the Rust reads its first entry.
# Not ported: `at_host` (the `Arc` of the host's source), which the heartbeat's wiring of step H18 makes.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_steps._sys import IoError, list_names

from hostkeeper_daemon_mac.say import Say

comptime TCC_DIR = "/Library/Application Support/com.apple.TCC"
"""The directory only the grant lets the daemon list."""
comptime RECHECK_SECS: UInt64 = 60
"""How long a check stands before the next read makes it again."""


struct FullDiskAccess(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The state of the grant, as the daemon found it."""

    comptime GRANTED = FullDiskAccess(0)
    """The directory only the grant allows could be listed."""
    comptime NOT_GRANTED = FullDiskAccess(1)
    """The system refused the listing for want of permission."""
    comptime NOT_APPLICABLE = FullDiskAccess(2)
    """The host is not a Mac, so there is no grant."""
    comptime UNDETERMINED = FullDiskAccess(3)
    """The listing failed in another way."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def as_str(self) -> String:
        """The state's word, as the JSON of a heartbeat and the daemon's log say it."""
        if self.kind == 0:
            return "granted"
        if self.kind == 1:
            return "not_granted"
        if self.kind == 2:
            return "not_applicable"
        return "undetermined"

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


trait UnixClock(Copyable, Deinitable, Movable):
    """The wall clock, in seconds since the epoch. A handle: its copies read one clock."""

    def unix_secs(self) -> UInt64:
        """The seconds since the unix epoch."""
        ...


trait TccDirectory(Copyable, Deinitable, Movable):
    """The directory only the grant allows, which a check lists."""

    def list(self) raises IoError:
        """Lists the directory, opening none of its entries."""
        ...


struct HostTccDirectory(TccDirectory, Copyable, Movable):
    """The real directory: a listing of the names in it."""

    var path: String

    def __init__(out self, path: String):
        self.path = path.copy()

    @staticmethod
    def host() -> Self:
        """The host's: `TCC_DIR`."""
        return Self(String(TCC_DIR))

    def list(self) raises IoError:
        _ = list_names(self.path)


def _check[T: TccDirectory, S: Say](tcc: T, say: S) -> FullDiskAccess:
    """The state one listing comes to; an error that is no refusal is said."""
    try:
        tcc.list()
        return FullDiskAccess.GRANTED
    except error:
        if error.kind == IoError.PERMISSION_DENIED:
            return FullDiskAccess.NOT_GRANTED
        say.say("full disk access: the check failed: " + String(error))
        return FullDiskAccess.UNDETERMINED


struct _Checked(Movable):
    var lock: SpinMutex
    var state: FullDiskAccess
    var at: UInt64

    def __init__(out self, state: FullDiskAccess, at: UInt64):
        self.lock = SpinMutex()
        self.state = state
        self.at = at


struct HostFullDiskAccess[T: TccDirectory, C: UnixClock, S: Say](Copyable, Movable):
    """The source of the grant's state: a check at the start, and again at the first read `RECHECK_SECS` after the last. A
    handle: its copies share the last check."""

    var tcc: Self.T
    var clock: Self.C
    var say: Self.S
    var mac: Bool
    var last: ArcPointer[_Checked]

    def __init__(out self, mac: Bool, var tcc: Self.T, var clock: Self.C, var say: Self.S):
        """The source of a host that is a Mac (`mac`) or is not; the start's check is made now, and said, on a Mac."""
        var state = FullDiskAccess.NOT_APPLICABLE
        if mac:
            state = _check(tcc, say)
            say.say("full disk access: " + state.as_str())
        var at = clock.unix_secs()
        self.tcc = tcc^
        self.clock = clock^
        self.say = say^
        self.mac = mac
        self.last = ArcPointer[_Checked](_Checked(state, at))

    def full_disk_access(self) -> FullDiskAccess:
        """The state now: the last check's, unless `RECHECK_SECS` have passed on the clock (either way) since it."""
        self.last[].lock.lock()
        var now = self.clock.unix_secs()
        var at = self.last[].at
        var gap = now - at if now >= at else at - now
        var state = self.last[].state
        if not self.mac or gap < RECHECK_SECS:
            self.last[].lock.unlock()
            return state
        var found = _check(self.tcc, self.say)
        if found != state:
            self.say.say("full disk access: " + state.as_str() + " -> " + found.as_str())
        self.last[].state = found
        self.last[].at = now
        self.last[].lock.unlock()
        return found
