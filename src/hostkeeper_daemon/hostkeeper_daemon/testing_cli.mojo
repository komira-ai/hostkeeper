# =============================================================================
# testing_cli.mojo -- what the tests of the command line and the local verbs share.
# =============================================================================
#
# The helpers of the Rust tests of `cli.rs` and `local.rs` (tests/ready_file.rs and watchdog.rs `daemon_flags`, prune_keep.rs
# `parsed`, serves_nothing.rs `package_arguments` and `bootstrap_arguments`, pin.rs `pin_cli`, activate_lock.rs `linux`, seed.rs
# the recording exec closure), as library code of the package: Mojo tests cannot share a helper file, and the harness is run by
# the tests and counted by the coverage gate.
#
# Deviations from the Rust:
#   * `LocalRun` is the `(u8, String, String)` triple every local test compares, as a struct read by its fields (`code`, `out`,
#     `err`); it has no `tuple_eq`.
#   * The exec closure of seed.rs is `RecordedExec`, a `PackagedExec` whose copies share what it was asked to run; it records the
#     whole argv, `[path] + args` (what `execv` is given), where the closure records `(path, args)`.
#   * `FakeCliHost` is the `PortsMaker` of the Rust `linux()` adapters: the Linux ports over a command runner a test gives
#     (a `FakeCommandRunner` standing for `systemctl`), the real `host_parts` over the `HostFiles` it is handed, and a prune that
#     keeps every version (the Rust `KeepAll`; `LayoutPrune.nothing()`).
#   * `package_arguments`, `bootstrap_arguments` and `readme_states` read the repository's files at run time, from the paths
#     `packaging/linux/units/hostkeeper.service`, `packaging/linux/hostkeeper.service` and `README.md` below the test's working
#     directory (the `test_data` of the test that calls them), where the Rust reads them by `CARGO_MANIFEST_DIR`.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_observe.ports import CommandRunner
from hostkeeper_steps._sys import IoError, read_text

from hostkeeper_daemon.cli_parse import parse
from hostkeeper_daemon.daemon_flags import DaemonFlags
from hostkeeper_daemon.exec import PackagedExec
from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.host_files import HostFiles
from hostkeeper_daemon.host_ports import host_parts
from hostkeeper_daemon.local import PortsMaker, activate_on, pin, unpin
from hostkeeper_daemon.local_args import ActivateArgs, PinArgs, RenewArgs, UnpinArgs
from hostkeeper_daemon.local_renew import renew
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.ports_systemd import SystemdPorts
from hostkeeper_daemon.prune import LayoutPrune
from hostkeeper_daemon.settings import Settings
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.streams import Stream
from hostkeeper_daemon.usage_error import UsageError

comptime _PACKAGE_UNIT = "packaging/linux/units/hostkeeper.service"
"""The unit hostkeeper's package carries, below the test's working directory."""
comptime _BOOTSTRAP_UNIT = "packaging/linux/hostkeeper.service"
"""The bootstrap unit a Linux package or a boot image installs, below the test's working directory."""
comptime _README = "README.md"
"""The repository's README, below the test's working directory."""


def line(words: List[String]) -> List[String]:
    """The command line of `words`: `hostkeeper` and then the words."""
    var out = List[String]()
    out.append(String("hostkeeper"))
    out.extend(words.copy())
    return out^


def refused(words: List[String]) raises -> UsageError:
    """The usage error `hostkeeper <words>` is refused with; the test fails when the line parses (the Rust `expect_err`)."""
    try:
        _ = parse(line(words))
    except error:
        return error^
    raise Error("the command line is not a usage error")


def daemon_flags(args: List[String]) raises UsageError -> DaemonFlags:
    """The flags `hostkeeper daemon <args>` parses to: the Rust `daemon_flags` of ready_file.rs and watchdog.rs."""
    var words = List[String]()
    words.append(String("daemon"))
    words.extend(args.copy())
    var cli = parse(line(words))
    return cli.command.daemon.value().copy()


def settings_of(args: List[String]) raises UsageError -> Settings:
    """The settings `hostkeeper daemon <args>` parses to (the flags after `hostkeeper daemon`): the Rust `parsed` of
    prune_keep.rs."""
    return daemon_flags(args).settings()


struct LocalRun(Copyable, Movable):
    """What a local verb did: its exit status, standard output and standard error."""

    var code: UInt8
    """The exit status."""
    var out: String
    """What it wrote to standard output."""
    var err: String
    """What it wrote to standard error."""

    def __init__(out self, code: UInt8, var out_: String, var err: String):
        self.code = code
        self.out = out_^
        self.err = err^


def run_pin(args: PinArgs) -> LocalRun:
    """`hostkeeper pin` with `args`: its status, standard output and standard error."""
    var out = Stream.buffer()
    var err = Stream.buffer()
    var code = pin(args, out, err)
    return LocalRun(code, out.text(), err.text())


def run_unpin(args: UnpinArgs) -> LocalRun:
    """`hostkeeper unpin` with `args`: its status, standard output and standard error."""
    var out = Stream.buffer()
    var err = Stream.buffer()
    var code = unpin(args, out, err)
    return LocalRun(code, out.text(), err.text())


def run_renew(args: RenewArgs) -> LocalRun:
    """`hostkeeper renew` with `args`: its status, standard output and standard error."""
    var out = Stream.buffer()
    var err = Stream.buffer()
    var code = renew(args, out, err)
    return LocalRun(code, out.text(), err.text())


def run_activate_on[P: DaemonPorts](daemon: Daemon[P], args: ActivateArgs) -> LocalRun:
    """`hostkeeper activate` with `daemon`, which holds the state directory: its status, standard output and standard error (the
    Rust `activate_on` with the two writers a test reads back)."""
    var out = Stream.buffer()
    var err = Stream.buffer()
    var code = activate_on(daemon, args, out, err)
    return LocalRun(code, out.text(), err.text())


struct FakeCliHost[R: CommandRunner](PortsMaker, Copyable, Movable):
    """The ports of a Linux host under systemd whose `systemctl` is the command runner a test gives: the real `host_parts` over the
    files the maker is handed, and a prune that keeps every version."""

    comptime Ports = SystemdPorts[Self.R]

    var runner: Self.R
    """What stands for `systemctl`."""

    def __init__(out self, var runner: Self.R):
        self.runner = runner^

    def make(
        self, config: DaemonConfig, settings: Settings, files: HostFiles, own_version: HostkeeperVersion
    ) raises StartError -> Self.Ports:
        var parts = host_parts(config, settings, files, own_version)
        var ports = SystemdPorts[Self.R].host(settings, own_version, parts, self.runner.copy())
        ports.prune = LayoutPrune.nothing()
        return ports^


struct _Execs(Movable):
    """What a `RecordedExec` was asked to run, behind the lock its copies share."""

    var lock: SpinMutex
    var seen: List[List[String]]

    def __init__(out self):
        self.lock = SpinMutex()
        self.seen = List[List[String]]()


struct RecordedExec(PackagedExec, Copyable, Movable):
    """An exec that runs nothing: it records the argv it was asked for and answers an error, as an exec that could not be made
    does. A handle: copies share what was recorded."""

    var _execs: ArcPointer[_Execs]

    def __init__(out self):
        self._execs = ArcPointer[_Execs](_Execs())

    def exec(self, path: String, args: List[String]) -> IoError:
        var argv = List[String]()
        argv.append(path.copy())
        argv.extend(args.copy())
        self._execs[].lock.lock()
        self._execs[].seen.append(argv^)
        self._execs[].lock.unlock()
        return IoError.other("the fake exec runs nothing")

    def calls(self) -> List[List[String]]:
        """Every argv it was asked to run, in order."""
        self._execs[].lock.lock()
        var out = self._execs[].seen.copy()
        self._execs[].lock.unlock()
        return out^


def _arguments_in(path: String) raises -> List[String]:
    """The arguments of the `ExecStart=` line of the unit at `path`: its words after the program and the subcommand `daemon`."""
    var unit = read_text(path)
    for text in unit.splitlines():
        var row = String(text)
        if row.startswith("ExecStart="):
            var words = List[String]()
            var all = String(row[byte=10:]).split()
            # The word `daemon` the unit passes to the binary is dropped: `daemon_flags` puts it in front itself.
            var first = 2 if len(all) > 1 and all[1] == "daemon" else 1
            for i in range(first, len(all)):
                words.append(String(all[i]))
            return words^
    raise Error(path + " has no ExecStart=")


def package_arguments() raises -> List[String]:
    """The arguments of the package unit."""
    return _arguments_in(_PACKAGE_UNIT)


def bootstrap_arguments() raises -> List[String]:
    """The arguments of the bootstrap unit, which starts the packaged binary."""
    return _arguments_in(_BOOTSTRAP_UNIT)


def readme_states(text: String) raises -> Bool:
    """Whether the repository's README holds `text` (a row of its tables)."""
    return text in read_text(_README)
