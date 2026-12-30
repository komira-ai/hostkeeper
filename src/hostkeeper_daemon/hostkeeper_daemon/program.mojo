# =============================================================================
# program.mojo -- the entry point of the `hostkeeper` binary: `host_main`, and the only two reads of the environment.
# =============================================================================
#
# The port of `main` and `systemd_vars` of crates/hostkeeper-daemon/src/cli.rs (lines 265 to 316), and of the one line of
# crates/hostkeeper/src/main.rs. `main/hostkeeper_main.mojo` only forwards to `host_main` (AGENTS.md T4).
#
# `systemd_vars` reads `NOTIFY_SOCKET` and `WATCHDOG_USEC`, the platform-set markers of a `Type=notify` unit and of its watchdog,
# which AGENTS.md S2 allows; the flag `--notify-systemd` decides whether they are used. No other environment variable is read.
#
# Deviations from the Rust:
#   * `getenv` answers its default for a variable that is not set, so it is asked twice with two different defaults: the same
#     answer both times is the value (an empty value is `Some("")`, as `var_os` gives it), two answers is "not set".
#   * `host_exe` is the real path of `/proc/self/exe` (`std::env::current_exe`) on Linux, empty when it cannot be read
#     (`unwrap_or_default`). On macOS, where komira has no `proc_pidpath` or `_NSGetExecutablePath`, it is the real path of the
#     process's first argument when that is absolute (launchd starts the daemon by its plist's `Program`), else empty.
#   * The paths a package installs the binary at are `packaged.packaged_binaries()` (Rust's `host_binaries()`).
# =============================================================================

from std.os import getenv
from std.sys import CompilationTarget, argv

from hostkeeper_steps._sys import real_path

from hostkeeper_daemon.cli import run_from
from hostkeeper_daemon.cli_notify import SystemdVars
from hostkeeper_daemon.defaults import NOTIFY_SOCKET, WATCHDOG_USEC
from hostkeeper_daemon.exec import RealExec
from hostkeeper_daemon.packaged import packaged_binaries
from hostkeeper_daemon.streams import Streams


def _env(name: String) -> Optional[String]:
    """The value of the environment variable `name`; `None` when it is not set (an empty value is `Some("")`)."""
    var first = getenv(name, "a")
    var second = getenv(name, "b")
    if first != second:
        return None
    return Optional[String](first^)


def systemd_vars() -> SystemdVars:
    """What systemd set for the process, if anything: the notify socket's address and the watchdog's timeout. They are used
    only with `--notify-systemd`."""
    return SystemdVars(_env(NOTIFY_SOCKET), _env(WATCHDOG_USEC))


def image_of(link: String) -> String:
    """The real path `link` (a link to a process image) leads to, empty when it cannot be read (`unwrap_or_default`)."""
    try:
        return real_path(link)
    except:
        return String()


def host_exe() -> String:
    """The image of this process: on Linux the real path of `/proc/self/exe`, empty when it cannot be read; on macOS, which has no
    `/proc`, the real path of the program as it was started (launchd starts the daemon by the absolute path of its plist's
    `Program`), empty when that is not a path."""
    comptime if CompilationTarget.is_macos():
        var args = argv()
        if len(args) > 0 and String(args[0]).startswith("/"):
            return image_of(String(args[0]))
        return String()
    else:
        return image_of("/proc/self/exe")


def process_args() -> List[String]:
    """The arguments of this process, its program's name first."""
    var process = argv()
    var args = List[String]()
    for i in range(len(process)):
        args.append(String(process[i]))
    return args^


def host_main() -> UInt8:
    """The entry point of the `hostkeeper` binary: `run_from` with the process's own arguments and image, the paths a package
    installs the binary at, what systemd set, the process's own exec and its standard output and error."""
    return run_from(process_args(), host_exe(), packaged_binaries(), systemd_vars(), RealExec(), Streams.process())
