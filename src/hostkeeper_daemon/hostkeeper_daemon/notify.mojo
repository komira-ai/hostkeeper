# =============================================================================
# notify.mojo -- the readiness notice and the watchdog notice.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/notify.rs (design section 6.5): after the start pass the daemon
# tells the service manager it is ready, through the `ReadyNotifier` port, and its heartbeat loop says it is alive
# after each heartbeat, through the `Watchdog` port.
#
#   * `SystemdNotifier` sends `READY=1` to the socket systemd names for a `Type=notify` unit (`--notify-systemd`).
#   * `ReadyFile` writes the daemon's pid to a file (`--ready-file`, OpenRC): `<path>.tmp`, then a rename.
#   * `NoNotifier` is the notifier of a daemon started with neither flag.
#   * `SystemdWatchdog` sends `WATCHDOG=1` to the same socket, only when systemd set `WATCHDOG_USEC`.
#   * `NoWatchdog` sends nowhere.
#
# This module reads no environment variable: `cli_notify` reads NOTIFY_SOCKET and WATCHDOG_USEC and hands them in.
#
# Deviations from the Rust:
#   * The traits drop `Send + Sync`: a port value is a handle in this package.
#   * Rust's `socket` is an `OsString`; it is a `String` here (a socket path that is not UTF-8 cannot be named).
#   * The datagram goes through `_sys.send_datagram` (komira's `unix_datagram_send`, which never waits): a full queue
#     is `IoError.os(EAGAIN)`; a name that cannot be an address raises the error komira's call gives.
#   * `SystemdWatchdog.__init__` takes `watchdog_usec` as `Optional[String]` (Rust's `Option<&OsStr>`): only whether it
#     is set matters, the value is not read.
# =============================================================================

from hostkeeper_steps._sys import IoError, rename

from hostkeeper_daemon._sys import getpid, send_datagram, write_plain

comptime READY = "READY=1"
"""The message of the readiness notice."""

comptime WATCHDOG = "WATCHDOG=1"
"""The message of the watchdog notice."""


trait ReadyNotifier(Copyable, Movable, Deinitable):
    """Tells whoever started the daemon that it is ready. The daemon calls it exactly once, after the start pass and the boot steps, whatever they ended as."""

    def ready(self) raises IoError:
        ...


struct SystemdNotifier(ReadyNotifier, Copyable, Equatable, Movable):
    """The readiness notice of systemd: `READY=1` in one datagram to the notify socket, a path, or an abstract name after `@`. The datagram is sent without waiting: a socket whose queue is full is an error the daemon reports, never a start that hangs."""

    var socket: String
    """The notify socket, as systemd gives its address: `@name` is a Linux abstract socket, anything else a pathname."""

    def __init__(out self, socket: String):
        """The notifier of the notify socket `socket`, as systemd gives its address."""
        self.socket = socket

    def send(self, message: String) raises IoError:
        """Sends `message` in one datagram to the notify socket, from a new unbound socket, without waiting."""
        send_datagram(self.socket, message.as_bytes())

    def ready(self) raises IoError:
        """Sends `READY=1`."""
        self.send(READY)


struct ReadyFile(ReadyNotifier, Copyable, Equatable, Movable):
    """The readiness notice as a file: the daemon's pid and a line feed, written through a temporary file beside it (its name and `.tmp`) and renamed into place, so that whoever waits for the file never reads half of it. Nothing is flushed, as in the Rust."""

    var _path: String
    """The file."""

    def __init__(out self, path: String):
        """The notice of `path`."""
        self._path = path

    def path(self) -> String:
        """The file."""
        return self._path

    def ready(self) raises IoError:
        """Writes `<pid>\\n` to `<path>.tmp` and renames it to the path."""
        var tmp = self._path + ".tmp"
        write_plain(tmp, (String(getpid()) + "\n").as_bytes())
        rename(tmp, self._path)


struct NoNotifier(ReadyNotifier, Copyable, Movable):
    """The notifier of a daemon started without `--notify-systemd` or `--ready-file`: nobody waits for the notice."""

    def __init__(out self):
        pass

    def ready(self) raises IoError:
        """Nothing to tell."""
        pass


trait Watchdog(Copyable, Movable, Deinitable):
    """Tells the service manager the daemon's heartbeat loop is alive. The loop calls it after each heartbeat and nowhere else, so a loop that hangs stops the notices and the service manager restarts the daemon."""

    def alive(self) raises IoError:
        ...


struct SystemdWatchdog(Watchdog, Copyable, Equatable, Movable):
    """The watchdog notice of systemd: `WATCHDOG=1` in one datagram to the notify socket, sent the way `SystemdNotifier` sends `READY=1`, when systemd runs a watchdog for the daemon; when it runs none, the notice is sent nowhere and is `Ok`."""

    var socket: Optional[SystemdNotifier]
    """The notify socket, when systemd runs a watchdog for the daemon."""

    def __init__(out self, socket: String, watchdog_usec: Optional[String]):
        """The watchdog notice to `socket`; `watchdog_usec` is `WATCHDOG_USEC` as systemd set it, and only when it is set does the notice go out."""
        if watchdog_usec:
            self.socket = Optional[SystemdNotifier](SystemdNotifier(socket))
        else:
            self.socket = Optional[SystemdNotifier]()

    def alive(self) raises IoError:
        """Sends `WATCHDOG=1`, or nothing when systemd runs no watchdog."""
        if self.socket:
            self.socket.value().send(WATCHDOG)


struct NoWatchdog(Watchdog, Copyable, Movable):
    """The watchdog of a daemon started without `--notify-systemd`: nobody watches."""

    def __init__(out self):
        pass

    def alive(self) raises IoError:
        """Nothing to tell."""
        pass
