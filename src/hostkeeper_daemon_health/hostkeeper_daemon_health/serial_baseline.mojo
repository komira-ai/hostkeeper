# =============================================================================
# serial_baseline.mojo -- the serial console baseline of a Linux server, kept by the daemon on the port its config names.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/serial_baseline.rs (docs/design/console-broker.md, section 5.2): the baseline a host
# reinstalled by hand gets back from its daemon alone, and reported in every heartbeat (`HeartbeatRequest.serial_console`).
#
# The baseline is the two files of `hostkeeper_config.serial_console`, the network install's seed's own: the GRUB file
# `/etc/default/grub.d/99_hostkeeper.cfg` (the kernel's console on the port, and GRUB's terminal on a `ttyS<n>`) and the getty's
# drop-in that holds the port at 115200 baud; and the port's getty, `serial-getty@<port>.service`, enabled and running. A look,
# at the first heartbeat and then at the first heartbeat at least `RECHECK_SECS` after the last (and after the host's clock went
# back), goes in this order:
#
#   1. A host with no `update-grub` (a distribution whose GRUB reads no `grub.d`), or not under systemd, is `unsupported`, and
#      nothing is written.
#   2. Each file is written when it is not already the baseline's bytes, owned by the daemon's user with mode 0644 (through a
#      temporary file and a rename); a file that is is not touched.
#   3. `update-grub` runs when the GRUB file was written, or when the generated menu (`/boot/grub/grub.cfg`) does not hold the
#      port's kernel argument; after it, the menu must hold it.
#   4. A drop-in that was written, or that systemd has not read (`NeedDaemonReload`), is read by `systemctl daemon-reload`. The
#      getty is enabled when it is not; a stopped one is started, and a running one is restarted when its drop-in was written or
#      read since it last started (it runs its old command until then; a restart that failed is owed to the next look).
#   5. The running kernel's command line (`/proc/cmdline`) says the rest: `applied` when it holds the port's kernel argument,
#      `reboot_pending` when it does not (the argument takes effect at the next boot). The daemon never reboots the host.
#
# A step that fails ends the look `failed`, with the step as its detail (`grub_file`, `getty_drop_in`, `update_grub`, `grub_cfg`,
# `daemon_reload`, `getty`, `getty_enable`, `getty_start`, `cmdline`); the next look starts again from step 1. On a host whose
# baseline is in place a look writes nothing and runs one `systemctl show`. The daemon edits no file but its two.
#
# Deviations from the Rust:
#   * `Arc<dyn CommandRunner>`, `Arc<dyn UnixClock>` and `Arc<dyn Log>` are type parameters of `SerialBaseline[R, C, L]`; the
#     source's copies share the last look and the owed restart behind an `ArcPointer` and a `SpinMutex`, as the Rust shares them
#     in one `Arc`. A `Duration` is milliseconds (`SYSTEMCTL_DEADLINE_MS`, `UPDATE_GRUB_DEADLINE_MS`); a path is a `String`.
#   * `Result<_, Failed>` is `raises Failed`, `Failed` holding the step's detail.
#   * The spin lock is held to read and to store the last look and the owed flag, not through the look itself (a look runs
#     children for tens of seconds, and a spin lock held that long would burn the other caller's time); the heartbeat loop is
#     the one caller, so no second look can start while one runs.
#   * `at_host` gives `Optional[SerialBaseline[ProcessRunner, C, L]]`, the one type of every platform (the Rust gives a
#     `dyn SerialConsoleSource`).
#   * The file's write is `serial_baseline_files.replace` (the Rust's `mac_files::replace`, a module of `hostkeeper_daemon_mac`, above this package, so the copy `serial_baseline_files` is used), which answers
#     whether it wrote, and raises an `IoError` for every failure.
#   * The look reads the command line once (the Rust reads it twice: to see it is readable, then for the argument).
#   * A Rust `PoisonError` has no Mojo counterpart (a spin lock cannot be poisoned): its test is not ported.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from libc.at_calls import OpenFlags
from libc.path_calls import FileKind

from hostkeeper_config.serial_console import GETTY_DROP_IN, GRUB_CONSOLE_FILE, SerialConsole
from hostkeeper_observe.command import MAX_STDOUT, ProcessRunner
from hostkeeper_observe.ports import CommandRunner
from hostkeeper_steps._sys import _open, fstat_fd, geteuid, read_text
from hostkeeper_steps._text import utf8_lossy

from hostkeeper_daemon_health.link_seam import Log, SerialConsoleReport, SerialConsoleSource, UnixClock
from hostkeeper_daemon_health.platform_kind import PlatformKind
from hostkeeper_daemon_health.serial_baseline_files import replace

comptime RECHECK_SECS: UInt64 = 600
"""The least time between two looks, in seconds: ten minutes, so a file edited away is put back within ten minutes and a heartbeat."""

comptime SYSTEMCTL_DEADLINE_MS: UInt64 = 20_000
"""The longest `systemctl` is given, in milliseconds."""

comptime UPDATE_GRUB_DEADLINE_MS: UInt64 = 40_000
"""The longest `update-grub` is given, in milliseconds: it runs on the heartbeat loop, whose watchdog is 60 seconds, and only when
the GRUB file was written or the menu lacks the argument. The deadlines of one look's commands are each their own, so a look whose
every command runs to its deadline is longer than the watchdog; a look on a host whose baseline is in place runs one `systemctl
show`."""

comptime _TEMPORARY = "hostkeeper-serial-console"
"""The name the temporary file of a written file starts with."""


struct BaselineState(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where the baseline stands."""

    comptime APPLIED = BaselineState(0)
    """The files are in place, the getty runs, and the running kernel's console is on the port."""
    comptime REBOOT_PENDING = BaselineState(1)
    """The files are in place and the getty runs; the kernel's console is on the port from the next boot."""
    comptime FAILED = BaselineState(2)
    """A step failed; the detail names it."""
    comptime UNSUPPORTED = BaselineState(3)
    """The host cannot take the baseline; nothing was written."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def as_str(self) -> String:
        """The state's name on the wire."""
        if self.kind == 0:
            return "applied"
        if self.kind == 1:
            return "reboot_pending"
        if self.kind == 2:
            return "failed"
        return "unsupported"

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """Rust's Debug text: `Applied`, `RebootPending`, `Failed` or `Unsupported`."""
        if self.kind == 0:
            writer.write("Applied")
        elif self.kind == 1:
            writer.write("RebootPending")
        elif self.kind == 2:
            writer.write("Failed")
        else:
            writer.write("Unsupported")


@fieldwise_init
struct BaselinePaths(Copyable, Movable):
    """The files the baseline writes and reads."""

    var grub_file: String
    """The GRUB file."""
    var getty_drop_in: String
    """The getty's drop-in."""
    var grub_cfg: String
    """The menu `update-grub` generates."""
    var cmdline: String
    """The running kernel's command line."""

    @staticmethod
    def linux(port: SerialConsole) -> Self:
        """The places of a Linux host, for `port`."""
        return Self(
            String(GRUB_CONSOLE_FILE), port.getty_drop_in_path(), String("/boot/grub/grub.cfg"), String("/proc/cmdline")
        )


@fieldwise_init
struct BaselineTools(Copyable, Movable):
    """The programs the baseline runs."""

    var systemctl: String
    """`systemctl`."""
    var update_grub: String
    """Debian's and Ubuntu's generator of GRUB's menu; a host without it is `unsupported`."""

    @staticmethod
    def linux() -> Self:
        """The places of a Linux host."""
        return Self(String("/usr/bin/systemctl"), String("/usr/sbin/update-grub"))


@fieldwise_init
struct Failed(Copyable, Movable, Writable):
    """A step that failed, by its detail."""

    var step: String
    """The detail: `grub_file`, `getty_drop_in`, `update_grub`, `grub_cfg`, `daemon_reload`, `getty`, `getty_enable`, `getty_start` or `cmdline`."""

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.step)


@fieldwise_init
struct _Look(Copyable, Movable):
    """A look: when, and what it came to."""

    var at_unix: UInt64
    var state: BaselineState
    var detail: String


struct _Shared(Movable):
    """What the copies of one baseline share: the last look and whether the getty owes a restart."""

    var lock: SpinMutex
    var last: Optional[_Look]
    var owed: Bool

    def __init__(out self):
        self.lock = SpinMutex()
        self.last = Optional[_Look]()
        self.owed = False


def _value(shown: String, key: String) -> String:
    """The value of the first `key=value` line of `shown`; empty when there is none."""
    for line in shown.splitlines():
        var at = line.find("=").or_else(-1)
        if at >= 0 and line[byte=:at] == key:
            return String(line[byte = at + 1 :])
    return String()


def _is_file(path: String) -> Bool:
    """Whether `path` is a regular file, a link followed (`Path::is_file`); read through a path-only descriptor, so a file nobody may read counts."""
    try:
        var fd = _open(path, OpenFlags.PATH, 0)
        return fstat_fd(fd).kind == FileKind.REGULAR
    except:
        return False


struct SerialBaseline[R: CommandRunner, C: UnixClock, L: Log](SerialConsoleSource, Copyable, Movable):
    """The daemon's serial console baseline on one port. Its copies share the last look."""

    var _port: SerialConsole
    var _paths: BaselinePaths
    var _tools: BaselineTools
    var _runner: Self.R
    var _owner: UInt32
    """The user the files are written as and must be owned by."""
    var _unsupported: Optional[String]
    """Why the host cannot take the baseline at all (`service_manager`), or none."""
    var _clock: Self.C
    var _log: Self.L
    var _shared: ArcPointer[_Shared]

    def __init__(
        out self,
        port: SerialConsole,
        paths: BaselinePaths,
        tools: BaselineTools,
        runner: Self.R,
        owner: UInt32,
        clock: Self.C,
        log: Self.L,
    ):
        """The baseline of `port` at `paths`, run with `tools` through `runner`, the files written as `owner`, looked at on `clock`, saying what it changed in `log`."""
        self._port = port.copy()
        self._paths = paths.copy()
        self._tools = tools.copy()
        self._runner = runner.copy()
        self._owner = owner
        self._unsupported = Optional[String]()
        self._clock = clock.copy()
        self._log = log.copy()
        self._shared = ArcPointer[_Shared](_Shared())

    def unsupported(var self, why: String) -> Self:
        """The same baseline on a host that cannot take it, for `why`: every look is `unsupported` with `why` as its detail, and nothing is run or written."""
        self._unsupported = Optional[String](why.copy())
        return self^

    def _run(self, program: String, args: List[String], deadline_ms: UInt64) -> Optional[String]:
        """Runs `program` with `args` for at most `deadline_ms`; its standard output when it exits 0."""
        var argv = List[String]()
        argv.append(program.copy())
        argv.extend(args.copy())
        try:
            var output = self._runner.run(argv, deadline_ms)
            if output.exit_code and output.exit_code.value() == 0:
                return Optional[String](utf8_lossy(output.stdout))
        except:
            pass
        return Optional[String]()

    def _systemctl(self, args: List[String], failed: String) raises Failed -> String:
        """`systemctl` with `args`, or `failed` when it does not exit 0."""
        var out = self._run(self._tools.systemctl, args, SYSTEMCTL_DEADLINE_MS)
        if not out:
            raise Failed(failed)
        return out.take()

    def _put(self, path: String, bytes: Span[UInt8, _], failed: String) raises Failed -> Bool:
        """Writes `bytes` to `path` unless it holds them already; true when it was written."""
        var written = False
        try:
            written = replace(path, bytes, self._owner, _TEMPORARY)
        except:
            raise Failed(failed)
        if written:
            self._log.line(String("serial_console ", self._port.as_str(), ": wrote ", path))
        return written

    def _holds(self, text: String) -> Bool:
        """Whether `text` holds the port's kernel argument as one of its words."""
        var argument = self._port.kernel_argument()
        for word in text.split():
            if word == argument:
                return True
        return False

    def _holds_argument(self, path: String) -> Bool:
        """Whether the text at `path` holds the port's kernel argument as one of its words; false when it cannot be read."""
        try:
            return self._holds(read_text(path))
        except:
            return False

    def _grub(self) raises Failed:
        """Steps 2 and 3: the GRUB file and the menu made from it."""
        var defaults = self._port.grub_defaults()
        var written = self._put(self._paths.grub_file, defaults.as_bytes(), "grub_file")
        if not written and self._holds_argument(self._paths.grub_cfg):
            return
        if not self._run(self._tools.update_grub, List[String](), UPDATE_GRUB_DEADLINE_MS):
            raise Failed("update_grub")
        self._log.line(String("serial_console ", self._port.as_str(), ": ran update-grub"))
        if not self._holds_argument(self._paths.grub_cfg):
            raise Failed("grub_cfg")

    def _owed(self) -> Bool:
        self._shared[].lock.lock()
        var owed = self._shared[].owed
        self._shared[].lock.unlock()
        return owed

    def _set_owed(self, owed: Bool):
        self._shared[].lock.lock()
        self._shared[].owed = owed
        self._shared[].lock.unlock()

    def _getty(self) raises Failed:
        """Step 4: the getty's drop-in and the getty."""
        var drop_in = String(GETTY_DROP_IN)
        var written = self._put(self._paths.getty_drop_in, drop_in.as_bytes(), "getty_drop_in")
        var unit = self._port.getty_unit()
        var show = List[String]()
        show.append("show")
        show.append("-p")
        show.append("ActiveState,UnitFileState,NeedDaemonReload")
        show.append(unit.copy())
        var shown = self._systemctl(show, "getty")
        if written or _value(shown, "NeedDaemonReload") == "yes":
            # The getty runs the command it was started with until it is started again, so it owes a restart until one
            # succeeds, in this look or a later one.
            self._set_owed(True)
            var reload = List[String]()
            reload.append("daemon-reload")
            _ = self._systemctl(reload, "daemon_reload")
        if _value(shown, "UnitFileState") != "enabled":
            var enable = List[String]()
            enable.append("enable")
            enable.append(unit.copy())
            _ = self._systemctl(enable, "getty_enable")
            self._log.line(String("serial_console ", self._port.as_str(), ": enabled ", unit))
        var active = _value(shown, "ActiveState") == "active"
        if active and not self._owed():
            return
        var action = String("restart") if active else String("start")
        var args = List[String]()
        args.append(action.copy())
        args.append(unit.copy())
        _ = self._systemctl(args, "getty_start")
        self._set_owed(False)
        self._log.line(String("serial_console ", self._port.as_str(), ": ", action, "ed ", unit))

    def _made(self) raises Failed -> Bool:
        """Steps 2 to 5: whether the running kernel's command line holds the port's argument."""
        self._grub()
        self._getty()
        try:
            return self._holds(read_text(self._paths.cmdline))
        except:
            raise Failed("cmdline")

    def _look(self) -> _Look:
        """One look, as the module says (its `at_unix` is 0: the caller sets it)."""
        if self._unsupported:
            return _Look(0, BaselineState.UNSUPPORTED, self._unsupported.value().copy())
        if not _is_file(self._tools.update_grub):
            return _Look(0, BaselineState.UNSUPPORTED, "update_grub")
        try:
            if self._made():
                return _Look(0, BaselineState.APPLIED, "")
            return _Look(0, BaselineState.REBOOT_PENDING, "")
        except e:
            return _Look(0, BaselineState.FAILED, e.step.copy())

    def report(self) -> Optional[SerialConsoleReport]:
        """The look of this heartbeat: a new one when none was made, or the last was `RECHECK_SECS` ago or more (or the clock went back), and the last otherwise. It always reports."""
        var now = self._clock.unix_secs()
        self._shared[].lock.lock()
        var due = True
        var before = Optional[_Look]()
        if self._shared[].last:
            before = Optional[_Look](self._shared[].last.value().copy())
            var at = before.value().at_unix
            due = now < at or now - at >= RECHECK_SECS
        self._shared[].lock.unlock()
        if due:
            var look = self._look()
            look.at_unix = now
            var changed = True
            if before:
                changed = before.value().state != look.state or before.value().detail != look.detail
            if changed:
                var level = String("error: ") if look.state == BaselineState.FAILED else String()
                var note = String(" (", look.detail, ")") if look.detail.byte_length() > 0 else String()
                self._log.line(String(level, "serial_console ", self._port.as_str(), ": ", look.state.as_str(), note))
            self._shared[].lock.lock()
            self._shared[].last = Optional[_Look](look.copy())
            self._shared[].lock.unlock()
            return Optional[SerialConsoleReport](
                SerialConsoleReport(self._port.as_str(), look.state.as_str(), look.detail.copy())
            )
        return Optional[SerialConsoleReport](
            SerialConsoleReport(
                self._port.as_str(), before.value().state.as_str(), before.value().detail.copy()
            )
        )


def at_host[
    C: UnixClock, L: Log
](kind: PlatformKind, port: Optional[SerialConsole], clock: C, log: L) -> Optional[
    SerialBaseline[ProcessRunner, C, L]
]:
    """The baseline every heartbeat of a host of `kind` reports, for the `port` its config names: none without one; on Linux
    under systemd the host's, written as the daemon's user, looked at on `clock`; `unsupported` (`service_manager`) under OpenRC
    and on a Mac, which have no `serial-getty@` unit."""
    if not port:
        return Optional[SerialBaseline[ProcessRunner, C, L]]()
    var baseline = SerialBaseline[ProcessRunner, C, L](
        port.value(),
        BaselinePaths.linux(port.value()),
        BaselineTools.linux(),
        ProcessRunner(MAX_STDOUT),
        geteuid(),
        clock,
        log,
    )
    if kind == PlatformKind.LINUX:
        return Optional[SerialBaseline[ProcessRunner, C, L]](baseline^)
    return Optional[SerialBaseline[ProcessRunner, C, L]](baseline^.unsupported("service_manager"))
