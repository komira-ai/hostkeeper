# =============================================================================
# test_serves_nothing.mojo -- the daemon serves nothing on the host (docs/design/two-programs.md, K3): it binds no socket,
# `hostkeeper admin` is a usage error, and the daemon starts the same from the arguments of the package unit and of the bootstrap
# unit. Everything is on scratch directories: the tests look at the scratch tree, never at the host's.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/serves_nothing.rs, all five tests:
# `a_started_and_serving_daemon_binds_no_socket`, `admin_is_a_usage_error`,
# `help_lists_no_admin_command_and_no_admin_socket_flag`, `the_package_unit_and_the_bootstrap_unit_give_the_same_settings` and
# `a_daemon_starts_from_the_package_unit_and_from_the_bootstrap_unit_and_binds_no_socket`.
#
# Not ported: none.
#
# Files read, staged by the BUCK `test_data` of this file (the keys are the paths below the test's working directory, which
# `testing_cli.package_arguments` and `bootstrap_arguments` read the `ExecStart=` line of):
#   * `packaging/linux/units/hostkeeper.service`, the package unit, from //:packaging/linux/units/hostkeeper.service;
#   * `packaging/linux/hostkeeper.service`, the bootstrap unit, from //:packaging/linux/hostkeeper.service.
#
# How the Rust seams read here:
#
#   * The Rust daemon is served by the async `start::serve` over idle `Links` and asked to restart by a task; here `serve.serve` runs
#     over `FakeLoops` (the Links row is step H18), and the restart is asked for before it, which `serve` reads at once: it starts the
#     loops, sees the request, stops them and ends the daemon, as after the daemon's own update. The heartbeat period of the
#     `Links` is not a seam here.
#   * `Rig::new` is `StdHost.new()`; `rig.scratch.path()` is `rig.rig.dir.path`; `rerooted(rig)` is `rig.settings()`.
#   * `sockets_under` lists every entry below the scratch directory that is neither a regular file, a directory nor a link: the
#     file kind the package's `FileKind` has for a socket is `OTHER`, which holds a FIFO or a device too, and the scratch tree holds
#     none. `Cli::command()`'s subcommands are `cli_parse.command_names()`, and `render_long_help()` is `cli_help_text.help_of(path,
#     True)`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.path_calls import FileKind

from hostkeeper_daemon.boot_types import Stage
from hostkeeper_daemon.cli_help_text import help_of
from hostkeeper_daemon.cli_parse import command_names
from hostkeeper_daemon.daemon_flags import DaemonFlags
from hostkeeper_daemon.defaults import DEFAULT_CONFIG, DEFAULT_HEARTBEAT_SECS, DEFAULT_PACKAGES_DIR, DEFAULT_STATE_DIR
from hostkeeper_daemon.serve import serve
from hostkeeper_daemon.start import Started, startup_notifying
from hostkeeper_daemon.testing_cli import bootstrap_arguments, daemon_flags, package_arguments, refused
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.testing_packages import FakeNotifier
from hostkeeper_daemon.testing_start import FakeLoops
from hostkeeper_daemon.usage_error import UsageError
from hostkeeper_steps._sys import join, list_entries, lstat
from hostkeeper_steps.fakes import Notes


def _args(*items: String) -> List[String]:
    """The items as a list."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _sockets_under(dir: String) raises -> List[String]:
    """Every socket under `dir`, however deep, links not followed, in the order found."""
    var found = List[String]()
    var stack = List[String]()
    stack.append(dir)
    while len(stack) > 0:
        var at = stack.pop()
        for entry in list_entries(at):
            var path = join(at, entry.path)
            if entry.stat.kind == FileKind.DIRECTORY:
                stack.append(path)
            elif entry.stat.kind == FileKind.OTHER:
                found.append(path)
    return found^


def _start_as(rig: StdHost) raises -> Started[StdHost.Ports]:
    """Starts the daemon on the rig's directories (it tells a fake notifier it is ready), and returns it once the boot work is
    over."""
    var notifier = FakeNotifier.new(Notes())
    var started = startup_notifying(rig.settings(), rig.ports(), own_version(), notifier)
    var ran = False
    for stage in started.boot_report().stages:
        if stage == Stage.UNLINK_REGISTRATION_SOCKET:
            ran = True
    assert_true(ran, "the boot work ran")
    assert_equal(notifier.sent(), 1, "the daemon said it was ready once the boot work was over")
    return started^


def _serve_until_restart(var started: Started[StdHost.Ports]) raises:
    """Serves `started` until it is asked to restart, as the daemon does after its own update, and returns when it has ended."""
    var daemon = started.daemon_handle()
    daemon.ctx.restart.request()
    serve(started^, FakeLoops())


# Proves a daemon that binds a socket is caught, started or serving: started on the rig, then served until it is asked to restart, no
# entry of the whole scratch tree is a unix socket at any point, and the daemon makes no directory of its own under the run directory.
# Catches a daemon that binds a socket, started or serving.
def test_a_started_and_serving_daemon_binds_no_socket() raises:
    var rig = StdHost.new("serves-nothing")
    var started = _start_as(rig)
    assert_equal(len(_sockets_under(rig.rig.dir.path)), 0)
    assert_false(Bool(lstat(join(rig.rig.run_dir, "hostkeeper"))))

    _serve_until_restart(started^)
    assert_equal(len(_sockets_under(rig.rig.dir.path)), 0)


# Proves `admin status` and a bare `admin` each fail to parse with clap's usage error, whose exit code is 2 (an unrecognized
# subcommand). Catches `hostkeeper admin` still a command.
def test_admin_is_a_usage_error() raises:
    var lines = List[List[String]]()
    lines.append(_args("admin", "status"))
    lines.append(_args("admin"))
    for line in lines:
        var error = refused(line)
        assert_equal(Int(error.exit_code()), 2, line[0])
        assert_equal(error.kind, UsageError.INVALID_SUBCOMMAND, line[0])


# Proves `hostkeeper --help` lists no `admin` command, and `hostkeeper daemon --help` shows no `--admin-socket`. Catches help that
# still advertises the admin socket.
def test_help_lists_no_admin_command_and_no_admin_socket_flag() raises:
    for name in command_names():
        assert_true(name != "admin", "no subcommand is named admin")
    var top = help_of(List[String](), True)
    assert_false("admin" in top, top)
    var daemon = help_of(_args("daemon"), True)
    assert_false("admin" in daemon, daemon)
    assert_true("--config" in daemon, daemon)


# Proves the arguments of the package unit and of the bootstrap unit are both the daemon command and give the same settings, the
# config, state and packages directories and the flags of the units, the readiness notice on and the documented heartbeat and trusted
# root limit. Catches the two units parsing differently, or to other settings than the documented ones.
def test_the_package_unit_and_the_bootstrap_unit_give_the_same_settings() raises:
    var package = daemon_flags(package_arguments())
    var bootstrap = daemon_flags(bootstrap_arguments())
    assert_true(package == bootstrap, String(package) + " != " + String(bootstrap))
    assert_true(package.settings() == bootstrap.settings())
    var both = List[DaemonFlags]()
    both.append(package.copy())
    both.append(bootstrap.copy())
    for flags in both:
        assert_equal(flags.config, DEFAULT_CONFIG)
        assert_equal(flags.state_dir, DEFAULT_STATE_DIR)
        assert_equal(flags.packages_dir, DEFAULT_PACKAGES_DIR)
        assert_true(flags.notify_systemd)
        assert_equal(flags.heartbeat_secs, DEFAULT_HEARTBEAT_SECS)
        var settings = flags.settings()
        assert_equal(Int(settings.trusted_uid), 0)
        assert_equal(settings.config, DEFAULT_CONFIG)


# Proves a daemon starts from the arguments of the package unit and of the bootstrap unit, and binds no socket from either: each is
# started on a rig of its own with its directories moved into scratch and the rest as parsed (the readiness notice), the boot work is
# over and it says it is ready, and then served until asked to restart, no entry of the scratch tree is a unix socket. Catches a
# daemon that does not start from either unit's arguments.
def test_a_daemon_starts_from_the_package_unit_and_from_the_bootstrap_unit_and_binds_no_socket() raises:
    var names = _args("serves-package", "serves-bootstrap")
    var arguments = List[List[String]]()
    arguments.append(package_arguments())
    arguments.append(bootstrap_arguments())
    for k in range(2):
        var rig = StdHost.new(names[k])
        var flags = daemon_flags(arguments[k])
        assert_true(flags.notify_systemd, names[k])
        var started = _start_as(rig)
        assert_equal(len(_sockets_under(rig.rig.dir.path)), 0, names[k])
        _serve_until_restart(started^)
        assert_equal(len(_sockets_under(rig.rig.dir.path)), 0, names[k])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
