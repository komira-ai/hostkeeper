# =============================================================================
# test_startup.mojo -- start-up: the config before anything else, one daemon per state directory, the modes of the state directory and
# the lock, and the command line.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/startup.rs, all 13 of its tests:
# a_config_that_fails_to_load_stops_the_daemon_naming_the_key_and_changes_nothing, a_second_daemon_on_the_same_state_dir_exits_locked,
# the_lock_is_released_when_the_first_daemon_ends, the_state_dir_is_0700_and_the_lock_0600,
# the_command_line_exits_with_the_config_errors_status, daemon_flag_defaults_are_the_documented_ones,
# the_facts_file_flag_reaches_the_settings, the_maintenance_linux_scope_flag_takes_security_or_all,
# the_package_lock_wait_flag_reaches_the_settings_within_its_range, the_launchd_unload_flag_reaches_the_settings_within_its_range,
# the_locked_and_config_errors_exit_with_distinct_codes, the_unwired_ports_refuse_everything and
# the_trusted_root_age_limit_flag_is_a_usage_error. None is left out.
#
# How the Rust seams read here:
#
#   * `Cli::parse_from` is `parse` (the command line with the program's name first); a usage error is raised as a `UsageError`, whose
#     `exit_code()` is clap's 2 and whose `kind` is clap's `ErrorKind` (`UNKNOWN_ARGUMENT`).
#   * `cli::run(cli)` is `run(cli, Streams.captured())`, its status a `UInt8`; `format!("{code:?}")` is the status compared as a number.
#   * The README is read from `README.md` below the test's working directory (the `test_data` of this file), where the Rust reads it by
#     `CARGO_MANIFEST_DIR`.
#   * The Rust `ToolsOnly` launcher and the `Ports { launcher: ToolsOnly, ..rig.ports() }` that holds it are `_ToolsOnly` and
#     `_UnwiredPorts`: the ports of the apt host with the launcher swapped (a `TestPorts` holds a `ScriptedLauncher` alone).
#   * `drop(first)` is `first^.end()`; the rig is kept to the end of each test that holds a started daemon (`_ = rig^`), so that the
#     scratch directory outlives it.
#   * a started daemon resumes an unfinished maintenance turn on a thread of its own (step H22); each test joins it
#     (`join_maintenance`) before the daemon ends, so no thread outlives the rig. None of these hosts holds a run record, so
#     the join gives none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_install.announce import Announcement
from hostkeeper_placed.unit_control import UnitControlError
from hostkeeper_steps._sys import IoError, chmod, lstat, mkdir_p, read_text, unlink_if_there, write_private
from hostkeeper_steps.launcher import AdditiveCall, LaunchError, StepCall, StepExit, StepLauncher, ToolCall, ToolExit

from hostkeeper_daemon.cli import run
from hostkeeper_daemon.cli_parse import Command, parse
from hostkeeper_daemon.daemon_flags import DaemonFlags
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon.defaults import (
    DEFAULT_CONFIG,
    DEFAULT_FACTS_FILE,
    DEFAULT_HEARTBEAT_SECS,
    DEFAULT_LAUNCHD_UNLOAD_SECS,
    DEFAULT_PACKAGES_DIR,
    DEFAULT_STATE_DIR,
    MAX_LAUNCHD_UNLOAD_SECS,
    MAX_PACKAGE_LOCK_WAIT_SECS,
)
from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.ports import DaemonPorts, Placement
from hostkeeper_daemon.prune import DEFAULT_KEEP_VERSIONS
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.repository_ports import RepositoryPorts
from hostkeeper_daemon.settings import (
    DEFAULT_PACKAGE_LOCK_WAIT_SECS,
    EXIT_CONFIG,
    EXIT_FAILED,
    EXIT_LOCKED,
    LOCK_FILE,
)
from hostkeeper_daemon.start import Started, startup
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.streams import Streams
from hostkeeper_daemon.testing_assert import snapshot
from hostkeeper_daemon.testing_cli import daemon_flags, refused, settings_of
from hostkeeper_daemon.testing_launcher import AptHook, NoHook, ScriptedLauncher
from hostkeeper_daemon.testing_orders import CONFIG, own_version
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_rig import PlainRig
from hostkeeper_daemon.unwired import UNWIRED, Unwired
from hostkeeper_daemon.usage_error import UsageError

from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.observer import Observer
from hostkeeper_placed.fakes import FakeUnitControl, FaultFs
from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_packages import FakePackages
from hostkeeper_daemon.testing_prune import TestLockPoint, TestPrune


def _mode(path: String) raises -> Int:
    """The permission bits of what is at `path`, a link not followed."""
    return Int(lstat(path).value().mode) & 0o7777


def _start(rig: PlainRig) raises -> Started[TestPorts[NoHook]]:
    """The daemon of the rig, started."""
    try:
        return startup(rig.settings(), rig.ports(), own_version())
    except e:
        raise Error(String(e))


def _refused(rig: PlainRig) raises -> StartError:
    """The error the start of the rig's daemon is refused with; the test fails when it starts."""
    try:
        var started = startup(rig.settings(), rig.ports(), own_version())
        _ = started.join_maintenance()
        started^.end()
    except e:
        return e^
    raise Error("the start was not refused")


def _words(*words: String) -> List[String]:
    """The words as a list."""
    var out = List[String]()
    for word in words:
        out.append(String(word))
    return out^


def _same(got: List[String], want: List[String], what: String) raises:
    """`got` is exactly `want`, in order."""
    assert_equal(len(got), len(want), what + ": the count")
    for i in range(len(got)):
        assert_equal(got[i], want[i], what + ": entry " + String(i))


def _daemon_flags_of(words: List[String]) raises -> DaemonFlags:
    """The flags `hostkeeper daemon <words>` parses to; the test fails when the line is refused."""
    try:
        return daemon_flags(words)
    except e:
        raise Error(String(e))


# Proves a config that fails to load stops the daemon before it makes anything: a config with a key no table has, and one with a bad
# `ca_sha256`, each stop start-up with an error naming the key and the exit status of a config error, and the scratch directory is as
# it was. Catches a lock file or a directory made before the config loaded.
def test_a_config_that_fails_to_load_stops_the_daemon_naming_the_key_and_changes_nothing() raises:
    var rig = PlainRig.new("bad-config", NoHook())
    var bad_hash = String(CONFIG).replace(
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        "not-a-hash",
    )
    var texts = List[String]()
    var keys = List[String]()
    texts.append('colour = "blue"\n' + String(CONFIG))
    keys.append('"colour"')
    texts.append(bad_hash^)
    keys.append("ca_sha256")
    for i in range(len(texts)):
        _ = unlink_if_there(rig.config)
        write_private(rig.config, texts[i].as_bytes())
        var before = snapshot(rig.dir.path)
        var error = _refused(rig)
        var message = String(error)
        assert_equal(error.kind, StartError.CONFIG, message)
        assert_true(keys[i] in message, message)
        assert_true(message.startswith(rig.config), message)
        assert_equal(error.exit_code(), EXIT_CONFIG)
        _same(snapshot(rig.dir.path), before, "the scratch directory")
    assert_false(Bool(lstat(rig.state)))
    assert_false(Bool(lstat(rig.run_dir)))
    _ = rig^
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the lock holds between two daemons and the second does not break it: a second start on the same state directory is `Locked`
# (its exit status) and touches nothing of the first, which still reports its status. Catches a lock that only holds within one
# daemon, or that the second daemon breaks.
def test_a_second_daemon_on_the_same_state_dir_exits_locked() raises:
    var rig = PlainRig.new("locked", NoHook())
    var first = _start(rig)
    var lock = lstat(rig.state + "/" + LOCK_FILE).value().inode
    var error = _refused(rig)
    assert_equal(error.kind, StartError.LOCKED, String(error))
    assert_equal(error.exit_code(), EXIT_LOCKED)
    assert_true(LOCK_FILE in String(error), String(error))
    assert_equal(lstat(rig.state + "/" + LOCK_FILE).value().inode, lock, "the lock file is still there")
    _ = first.daemon.status()
    _ = first.join_maintenance()
    first^.end()
    _ = rig^
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the lock is released when the first daemon ends: a third daemon starts on the same state directory, and the lock file is as
# private as before. Catches a lock that is never released.
def test_the_lock_is_released_when_the_first_daemon_ends() raises:
    var rig = PlainRig.new("released", NoHook())
    var first = _start(rig)
    _ = first.join_maintenance()
    first^.end()
    var third = _start(rig)
    assert_equal(_mode(rig.state + "/" + LOCK_FILE), 0o600)
    _ = third.join_maintenance()
    third^.end()
    _ = rig^
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the state directory and its lock are private: the state directory is 0700 and the lock file 0600, and a state directory of
# looser mode is closed to 0700. Catches a state directory or lock file others can reach.
def test_the_state_dir_is_0700_and_the_lock_0600() raises:
    var rig = PlainRig.new("modes", NoHook())
    mkdir_p(rig.state)
    chmod(rig.state, 0o755)
    var started = _start(rig)
    assert_equal(_mode(rig.state), 0o700)
    assert_equal(_mode(rig.state + "/" + LOCK_FILE), 0o600)
    _ = started.join_maintenance()
    started^.end()
    _ = rig^
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves `hostkeeper daemon` with a config that is not there exits with the config error's status, and makes no state directory.
# Catches a start-up error of the command line that exits 0 or with another error's status.
def test_the_command_line_exits_with_the_config_errors_status() raises:
    var rig = PlainRig.new("cli", NoHook())
    var missing = rig.dir.join("missing.toml")
    var args = _words(
        "hostkeeper", "daemon", "--config", missing, "--state-dir", rig.state, "--packages-dir", rig.packages_dir
    )
    var code = run(parse(args), Streams.captured())
    assert_equal(Int(code), Int(EXIT_CONFIG))
    assert_false(Bool(lstat(rig.state)))
    _ = rig^
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves `hostkeeper daemon` alone has the five defaults and no readiness notice, the daemon config is trusted when root owns it, and
# the README states each default and each exit status, and not the removed `--maintenance-macos-major`. Catches a default that drifts
# from the documented one, or a flag read from somewhere else.
def test_daemon_flag_defaults_are_the_documented_ones() raises:
    var cli = parse(_words("hostkeeper", "daemon"))
    assert_equal(cli.command.kind, Command.DAEMON, "`hostkeeper daemon` is the daemon verb")
    var flags = cli.command.daemon.value().copy()
    var expected = DaemonFlags(
        DEFAULT_CONFIG,
        DEFAULT_STATE_DIR,
        DEFAULT_PACKAGES_DIR,
        DEFAULT_FACTS_FILE,
        False,
        Optional[String](),
        DEFAULT_PACKAGE_LOCK_WAIT_SECS,
        DEFAULT_KEEP_VERSIONS,
        DEFAULT_LAUNCHD_UNLOAD_SECS,
        LinuxScope(LinuxScope.SECURITY),
        DEFAULT_HEARTBEAT_SECS,
    )
    assert_true(flags == expected, String(flags))
    assert_equal(Int(flags.settings().trusted_uid), 0)
    assert_equal(flags.settings().package_lock_wait_secs, DEFAULT_PACKAGE_LOCK_WAIT_SECS)
    assert_equal(flags.settings().keep_versions, DEFAULT_KEEP_VERSIONS)
    assert_equal(flags.settings().launchd_unload_secs, DEFAULT_LAUNCHD_UNLOAD_SECS)
    var readme = read_text("README.md")
    var documented = List[String]()
    documented.append("`--config` | `" + String(DEFAULT_CONFIG) + "`")
    documented.append("`--state-dir` | `" + String(DEFAULT_STATE_DIR) + "`")
    documented.append("`--packages-dir` | `" + String(DEFAULT_PACKAGES_DIR) + "`")
    documented.append("`--facts-file` | `" + String(DEFAULT_FACTS_FILE) + "`")
    documented.append("`--notify-systemd` | off")
    documented.append("`--package-lock-wait-secs` | `" + String(DEFAULT_PACKAGE_LOCK_WAIT_SECS) + "`")
    documented.append("`--keep-versions` | `" + String(DEFAULT_KEEP_VERSIONS) + "`")
    documented.append("`--launchd-unload-secs` | `" + String(DEFAULT_LAUNCHD_UNLOAD_SECS) + "`")
    documented.append("`--heartbeat-secs` | `" + String(DEFAULT_HEARTBEAT_SECS) + "`")
    documented.append("| " + String(EXIT_FAILED) + " |")
    documented.append("| 2 |")
    documented.append("| " + String(EXIT_CONFIG) + " |")
    documented.append("| " + String(EXIT_LOCKED) + " |")
    for i in range(len(documented)):
        assert_true(documented[i] in readme, "the README does not state " + documented[i])
    assert_false("--maintenance-macos-major" in readme, "the README documents the removed --maintenance-macos-major")


# Proves `--facts-file` reaches the settings, and from them the daemon's directories, as given.
def test_the_facts_file_flag_reaches_the_settings() raises:
    var flags = _daemon_flags_of(_words("--facts-file", "/srv/facts.json"))
    assert_equal(flags.settings().facts_file, "/srv/facts.json")


# Proves `--maintenance-linux-scope` takes `security` and `all`, and refuses any other word as a usage error (exit 2, as clap reports
# it).
def test_the_maintenance_linux_scope_flag_takes_security_or_all() raises:
    var given = _words("security", "all")
    var scopes = List[LinuxScope]()
    scopes.append(LinuxScope(LinuxScope.SECURITY))
    scopes.append(LinuxScope(LinuxScope.ALL))
    for i in range(len(given)):
        var flags = _daemon_flags_of(_words("--maintenance-linux-scope", given[i]))
        assert_true(flags.maintenance_linux_scope == scopes[i], given[i])
    var error = refused(_words("daemon", "--maintenance-linux-scope", "some"))
    assert_equal(Int(error.exit_code()), 2)


# Proves `--package-lock-wait-secs` reaches the settings as given, from 1 to 3600 seconds, and that 0, 3601 or a word is a usage
# error (exit 2, as clap reports it). Catches a wait of none (every lock an unattended upgrade holds would defer the order at once),
# or a wait past the longest a step may ask for.
def test_the_package_lock_wait_flag_reaches_the_settings_within_its_range() raises:
    var within = List[UInt64]()
    within.append(1)
    within.append(42)
    within.append(MAX_PACKAGE_LOCK_WAIT_SECS)
    for i in range(len(within)):
        var secs = within[i]
        var settings = settings_of(_words("--package-lock-wait-secs", String(secs)))
        assert_equal(settings.package_lock_wait_secs, secs)
    var over = String(MAX_PACKAGE_LOCK_WAIT_SECS + 1)
    var bad = _words("0", over, "five")
    for i in range(len(bad)):
        var error = refused(_words("daemon", "--package-lock-wait-secs", bad[i]))
        assert_equal(Int(error.exit_code()), 2, bad[i])


# Proves `--launchd-unload-secs` reaches the settings as given, from 1 to 3600 seconds, and that 0, 3601 or a word is a usage error
# (exit 2, as clap reports it). Catches a stop of a launchd job that does not wait for launchd to unload it, or one that may wait past
# an hour.
def test_the_launchd_unload_flag_reaches_the_settings_within_its_range() raises:
    var within = List[UInt64]()
    within.append(1)
    within.append(42)
    within.append(MAX_LAUNCHD_UNLOAD_SECS)
    for i in range(len(within)):
        var secs = within[i]
        var settings = settings_of(_words("--launchd-unload-secs", String(secs)))
        assert_equal(settings.launchd_unload_secs, secs)
    var over = String(MAX_LAUNCHD_UNLOAD_SECS + 1)
    var bad = _words("0", over, "five")
    for i in range(len(bad)):
        var error = refused(_words("daemon", "--launchd-unload-secs", bad[i]))
        assert_equal(Int(error.exit_code()), 2, bad[i])


# Proves the config and lock errors have exit statuses of their own, and that two start errors that are neither of them keep the
# failure status with their text. Catches the config and lock errors sharing an exit status with each other or with a usage error (2),
# or another error taking theirs.
def test_the_locked_and_config_errors_exit_with_distinct_codes() raises:
    var codes = List[Int]()
    codes.append(EXIT_FAILED)
    codes.append(2)
    codes.append(EXIT_CONFIG)
    codes.append(EXIT_LOCKED)
    for n in range(len(codes)):
        for m in range(n + 1, len(codes)):
            assert_true(codes[m] != codes[n], String(codes[n]) + " is taken twice")
    var runtime = StartError.runtime(IoError.other("x"))
    assert_equal(runtime.exit_code(), EXIT_FAILED)
    assert_equal(String(runtime), "the async runtime could not be made: x")
    var why = String()
    try:
        _ = HostkeeperVersion.parse("1.x")
    except e:
        why = String(e)
    assert_true(why.byte_length() > 0, "1.x is not a version")
    var own = StartError.own_version(why)
    assert_equal(own.exit_code(), EXIT_FAILED)
    assert_true(String(own).startswith("this daemon's own version is not major.minor.patch: "), String(own))


struct _ToolsOnly(StepLauncher, Copyable, Movable):
    """The unwired launcher for everything but the tools of the repository installer, which the rig's launcher answers: the version
    is staged from the repository, and each step of it meets the unwired launcher."""

    var inner: ScriptedLauncher[AptHook]

    def __init__(out self, var inner: ScriptedLauncher[AptHook]):
        self.inner = inner^

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        return Unwired().run(call)

    def stop(self, unit: String) raises LaunchError:
        Unwired().stop(unit)

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        return Unwired().run_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        return self.inner.run_tool(call)


struct _UnwiredPorts(DaemonPorts, Copyable, Movable):
    """The ports of the apt host with the launcher of `_ToolsOnly`."""

    comptime Launcher = _ToolsOnly
    comptime Clock = TestClock
    comptime Files = FaultFs
    comptime Units = FakeUnitControl
    comptime Fetch = FakePackages
    comptime Pruner = TestPrune
    comptime Point = TestLockPoint
    comptime Manager = FakeServiceManager
    comptime Process = FakeProcessProbe
    comptime Health = FakeHealthClient
    comptime Expected = FakeExpectedExe

    var inner: TestPorts[AptHook]

    def __init__(out self, var inner: TestPorts[AptHook]):
        self.inner = inner^

    def launcher_port(self) -> Self.Launcher:
        return _ToolsOnly(self.inner.launcher_port())

    def clock_port(self) -> Self.Clock:
        return self.inner.clock_port()

    def placement_port(self) -> Placement[Self.Files]:
        return self.inner.placement_port()

    def units_port(self) -> Self.Units:
        return self.inner.units_port()

    def packages_port(self) -> Self.Fetch:
        return self.inner.packages_port()

    def prune_port(self) -> Self.Pruner:
        return self.inner.prune_port()

    def lock_point_port(self) -> Self.Point:
        return self.inner.lock_point_port()

    def observer_port(self) -> Observer[Self.Manager, Self.Process, Self.Health, Self.Expected]:
        return self.inner.observer_port()

    def deadman_port(self) -> Optional[UInt64]:
        return self.inner.deadman_port()

    def announcement_port(self) -> Announcement:
        return self.inner.announcement_port()

    def repository_port(self) -> RepositoryPorts:
        return self.inner.repository_port()


def _unwired(action: String) -> UnitControlError:
    """The refusal of the unwired unit control to `action`."""
    return UnitControlError(action, String(UNWIRED))


# Proves a build without a launcher or service manager runs nothing: each port refuses, naming what it was asked, and an order on
# them ends without running a step. Catches a build without a launcher or service manager running something.
def test_the_unwired_ports_refuse_everything() raises:
    var stopped = Optional[LaunchError]()
    try:
        Unwired().stop("u")
    except e:
        stopped = Optional[LaunchError](e^)
    assert_true(Bool(stopped), "the unwired launcher refuses to stop")
    assert_equal(stopped.value().kind, LaunchError.LAUNCHER)
    assert_equal(stopped.value().message, String(UNWIRED))

    var reload = Optional[UnitControlError]()
    try:
        Unwired().daemon_reload()
    except e:
        reload = Optional[UnitControlError](e^)
    assert_true(Bool(reload) and reload.value() == _unwired("daemon-reload"))
    var stop = Optional[UnitControlError]()
    try:
        Unwired().stop_unit("u")
    except e:
        stop = Optional[UnitControlError](e^)
    assert_true(Bool(stop) and stop.value() == _unwired("stop u"))
    var start = Optional[UnitControlError]()
    try:
        Unwired().start_unit("u")
    except e:
        start = Optional[UnitControlError](e^)
    assert_true(Bool(start) and start.value() == _unwired("start u"))
    var active = Optional[UnitControlError]()
    try:
        _ = Unwired().is_active("u")
    except e:
        active = Optional[UnitControlError](e^)
    assert_true(Bool(active) and active.value() == _unwired("is-active u"))

    var rig = StdHost.new("unwired")
    rig.add_staged("web", "2.0.0")
    var order = rig.update("web", "2.0.0", 1)
    var ports = _UnwiredPorts(rig.ports())
    var daemon = Daemon[_UnwiredPorts](rig.daemon_config(), rig.dirs(), ports^, own_version())
    var reply = daemon.order(order)
    assert_true(reply.kind == Reply.FINISHED, String(reply))
    assert_equal(len(rig.launcher.runs()), 0)
    _ = rig^
    _ = rig.rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the flag of the trusted root's report is no longer taken: the daemon checks no attestation, so `--trusted-root-max-age-days`
# is a flag it does not have, a usage error. Catches the flag of the trusted root's report still being taken.
def test_the_trusted_root_age_limit_flag_is_a_usage_error() raises:
    var error = refused(_words("daemon", "--trusted-root-max-age-days", "30"))
    assert_equal(error.kind, UsageError.UNKNOWN_ARGUMENT, String(error))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
