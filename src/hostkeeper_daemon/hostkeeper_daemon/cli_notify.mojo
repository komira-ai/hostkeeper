# =============================================================================
# cli_notify.mojo -- the readiness notifier and the watchdog the daemon's flags and systemd ask for.
# =============================================================================
#
# The port of `SystemdVars`, `notifier` and `watchdog` of crates/hostkeeper-daemon/src/cli.rs (lines 255 to 262 and 361 to 392):
# the notifier is systemd's with `--notify-systemd` (refused when no notify socket was set), the file of `--ready-file`, or none;
# the watchdog is systemd's only with `--notify-systemd` and a notify socket, and sends its notice only when `WATCHDOG_USEC` is
# set.
#
# This module reads no environment variable: `program.systemd_vars` reads NOTIFY_SOCKET and WATCHDOG_USEC (the platform-set
# markers S2 allows) and hands them in as `SystemdVars`.
#
# Deviations from the Rust:
#   * `Box<dyn ReadyNotifier>` is `HostNotifier`, a closed sum of the three notifiers (`NONE`, `FILE`, `SYSTEMD`); `Box<dyn
#     Watchdog>` is `HostWatchdog`, which is a `SystemdWatchdog` that sends nothing when there is no watchdog to tell
#     (`NoWatchdog` is the same: `alive` is `Ok` and nothing goes out).
#   * An address of a notify socket is a `String` (Rust's `OsString`).
# =============================================================================

from hostkeeper_steps._sys import IoError

from hostkeeper_daemon.daemon_flags import DaemonFlags
from hostkeeper_daemon.notify import NoNotifier, ReadyFile, ReadyNotifier, SystemdNotifier, SystemdWatchdog, Watchdog
from hostkeeper_daemon.start_error import StartError


struct SystemdVars(Copyable, Equatable, Movable):
    """What systemd sets in the environment of a `Type=notify` unit (platform-set markers)."""

    var notify_socket: Optional[String]
    """`NOTIFY_SOCKET`: the address of the notify socket of a `Type=notify` unit."""
    var watchdog_usec: Optional[String]
    """`WATCHDOG_USEC`: set when the unit has `WatchdogSec=`."""

    def __init__(out self, notify_socket: Optional[String], watchdog_usec: Optional[String]):
        self.notify_socket = notify_socket.copy()
        self.watchdog_usec = watchdog_usec.copy()

    @staticmethod
    def none() -> Self:
        """No variable set (`SystemdVars::default()`): a daemon run by hand."""
        return Self(Optional[String](), Optional[String]())

    def __eq__(self, other: Self) -> Bool:
        return self.notify_socket == other.notify_socket and self.watchdog_usec == other.watchdog_usec

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct HostNotifier(ReadyNotifier, Copyable, Movable):
    """The readiness notifier of a run of the daemon: the file of `--ready-file`, systemd's, or none."""

    comptime NONE: Int = 0
    """Tells nobody."""
    comptime FILE: Int = 1
    """Writes the pid to a file (`--ready-file`)."""
    comptime SYSTEMD: Int = 2
    """Sends `READY=1` to systemd's notify socket (`--notify-systemd`)."""

    var kind: Int
    """Which of the three this is."""
    var file: Optional[ReadyFile]
    """The file notifier, for `FILE`."""
    var systemd: Optional[SystemdNotifier]
    """The systemd notifier, for `SYSTEMD`."""

    def __init__(out self, kind: Int, var file: Optional[ReadyFile], var systemd: Optional[SystemdNotifier]):
        self.kind = kind
        self.file = file^
        self.systemd = systemd^

    @staticmethod
    def of_none() -> Self:
        """The notifier that tells nobody."""
        return Self(Self.NONE, Optional[ReadyFile](), Optional[SystemdNotifier]())

    @staticmethod
    def of_file(var file: ReadyFile) -> Self:
        """The notifier that writes `file`."""
        return Self(Self.FILE, Optional[ReadyFile](file^), Optional[SystemdNotifier]())

    @staticmethod
    def of_systemd(var systemd: SystemdNotifier) -> Self:
        """The notifier that sends to systemd's notify socket."""
        return Self(Self.SYSTEMD, Optional[ReadyFile](), Optional[SystemdNotifier](systemd^))

    def ready(self) raises IoError:
        """Tells whoever started the daemon that it is ready: what the notifier of this kind does."""
        if self.kind == Self.FILE:
            self.file.value().ready()
        elif self.kind == Self.SYSTEMD:
            self.systemd.value().ready()
        else:
            NoNotifier().ready()


struct HostWatchdog(Watchdog, Copyable, Movable):
    """The watchdog of a run of the daemon: systemd's, or one that sends nothing."""

    var inner: SystemdWatchdog
    """Sends `WATCHDOG=1` when it has a socket and systemd runs a watchdog; sends nothing otherwise."""

    def __init__(out self, var inner: SystemdWatchdog):
        self.inner = inner^

    @staticmethod
    def of_none() -> Self:
        """The watchdog that sends nothing: no socket, no `WATCHDOG_USEC`."""
        return Self(SystemdWatchdog(String(), Optional[String]()))

    def alive(self) raises IoError:
        """Tells systemd the heartbeat loop is alive, or nobody."""
        self.inner.alive()


def notifier(flags: DaemonFlags, notify_socket: Optional[String]) raises StartError -> HostNotifier:
    """The readiness notifier the flags ask for: the file of `--ready-file`; else systemd's with `--notify-systemd`, refused when
    no notify socket was set; else none."""
    if flags.ready_file:
        return HostNotifier.of_file(ReadyFile(flags.ready_file.value()))
    if not flags.notify_systemd:
        return HostNotifier.of_none()
    if notify_socket:
        return HostNotifier.of_systemd(SystemdNotifier(notify_socket.value()))
    raise StartError.no_notify_socket()


def watchdog(flags: DaemonFlags, systemd: SystemdVars) -> HostWatchdog:
    """The watchdog the flags and systemd ask for: systemd's with `--notify-systemd` and a notify socket, which sends its notice
    only when `WATCHDOG_USEC` is set; none otherwise (without a notify socket, `notifier` refuses the start)."""
    if flags.notify_systemd and systemd.notify_socket:
        return HostWatchdog(SystemdWatchdog(systemd.notify_socket.value(), systemd.watchdog_usec))
    return HostWatchdog.of_none()
