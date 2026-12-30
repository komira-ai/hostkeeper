# =============================================================================
# cli.mojo -- the command line of `hostkeeper`: what a parsed command line runs, and the exit status it gives.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/cli.rs lines 262 to 360 (`run_from`, `run`, `run_with`, `exit_status`). The parser
# is `cli_parse`, the flags `daemon_flags`, the notifier and watchdog `cli_notify`, the daemon's start and serve `cli_start`,
# the local verbs `local`, and the entry point of the binary `program.host_main`.
#
#   - `run_from` runs a whole command line of the binary whose image is `exe`: `hostkeeper daemon` from one of the packaged
#     paths seeds and execs `current` with the arguments after the program's name (`packaged.start`, through `exec`), its error
#     said on standard error as the daemon's and its status the exit status; anything else is `run_with`.
#   - `run_with` runs a parsed command line; `systemd` is what systemd set for the process, used with `--notify-systemd` only.
#   - `exit_status` is the exit status of `hostkeeper daemon` once it has served: 0 when it returned to be started again, as
#     after its own update asked it to exit, the error's status (said on standard error) otherwise.
#
# Deviations from the Rust:
#   * A usage error (clap's `Cli::parse_from` exits the process) is printed by `usage_exit`, and its status is returned.
#   * The process's arguments, which the Rust `daemon` reads from `std::env::args_os` for the hand-over's exec, are read from
#     `std.sys.argv` in `run_with` and handed to `cli_start.run_daemon`.
#   * `exec` is a `PackagedExec` (Rust's `&dyn Fn`); the streams are `Streams` (standard output and error, or buffers).
#   * `exit_status` takes the result as an `Optional[StartError]` (`None` is `Ok(())`).
#   * `maintenance-hook` is a seam until step H22: it is parsed, and answered `not_implemented` on standard error with the hook
#     contract's failure status; the Rust runs the step.
# =============================================================================

from std.sys import argv

from hostkeeper_daemon.cli_notify import SystemdVars, notifier, watchdog
from hostkeeper_daemon.cli_parse import Cli, Command, parse, usage_exit
from hostkeeper_daemon.cli_start import run_daemon
from hostkeeper_daemon.exec import PackagedExec
from hostkeeper_daemon.local import run_local as local_main
from hostkeeper_daemon.local_args import HookArgs
from hostkeeper_daemon.packaged import start as packaged_start
from hostkeeper_daemon.settings import EXIT_FAILED
from hostkeeper_daemon.stamp import VERSION
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.streams import Streams

comptime HOOK_NOT_IMPLEMENTED = "hostkeeper maintenance-hook: not_implemented: this build runs no maintenance step\n"
"""What `maintenance-hook` says on standard error until the maintenance step is ported (step H22)."""


def run_from[
    E: PackagedExec
](args: List[String], exe: String, packaged_paths: List[String], systemd: SystemdVars, exec: E, streams: Streams) -> UInt8:
    """Runs the command line `args` (the program's name first) of the binary whose image is `exe`: `hostkeeper daemon` from one
    of the `packaged_paths` seeds and execs `current` with the arguments after the program's name (through `exec`), its error
    said on standard error as the daemon's and its status the exit status; anything else is `run_with` with `systemd`. Nothing
    is printed before `run_with`, so a hand-over's last start prints what the same command line prints without one."""
    var cli: Cli
    try:
        cli = parse(args)
    except usage:
        return usage_exit(usage, streams)
    if cli.command.kind == Command.DAEMON:
        var rest = List[String]()
        for i in range(1, len(args)):
            rest.append(args[i].copy())
        var failed = packaged_start(exe, packaged_paths, cli.command.daemon.value().state_dir, VERSION, rest, exec)
        if failed:
            streams.err.put("hostkeeper daemon: " + String(failed.value()) + "\n")
            return UInt8(failed.value().exit_code())
    return run_with(cli, systemd, streams)


def run(cli: Cli, streams: Streams) -> UInt8:
    """Runs a parsed command line to its exit status, with nothing set by systemd."""
    return run_with(cli, SystemdVars.none(), streams)


def run_with(cli: Cli, systemd: SystemdVars, streams: Streams) -> UInt8:
    """Runs a parsed command line to its exit status; `systemd` is what systemd set for the process, used with
    `--notify-systemd` only. `maintenance-hook` is the seam of `maintenance_hook_seam`."""
    if cli.command.kind == Command.MAINTENANCE_HOOK:
        return maintenance_hook_seam(cli.command.hook.value(), streams)
    if cli.command.kind == Command.LOCAL:
        return local_main(cli.command.local.value(), streams)
    ref flags = cli.command.daemon.value()
    var dog = watchdog(flags, systemd)
    var process = argv()
    var process_args = List[String]()
    for i in range(len(process)):
        process_args.append(String(process[i]))
    var served = Optional[StartError]()
    try:
        var ready = notifier(flags, systemd.notify_socket)
        run_daemon(
            flags.settings(), flags.heartbeat_secs, flags.maintenance_linux_scope, ready, dog, process_args
        )
    except error:
        served = Optional[StartError](error^)
    return exit_status(served, streams)


def exit_status(served: Optional[StartError], streams: Streams) -> UInt8:
    """The exit status of `hostkeeper daemon` once it has served: 0 when it returned to be started again, as after its own
    update asked it to exit (`None`), which the unit's `Restart=always` restarts; the error's status, said on standard error,
    otherwise."""
    if not served:
        return 0
    ref error = served.value()
    streams.err.put("hostkeeper daemon: " + String(error) + "\n")
    return UInt8(error.exit_code())


def maintenance_hook_seam(args: HookArgs, streams: Streams) -> UInt8:
    """`maintenance-hook`, which this build does not run (step H22): it is said on standard error, with the hook contract's
    failure status."""
    streams.err.put(HOOK_NOT_IMPLEMENTED)
    return UInt8(EXIT_FAILED)
