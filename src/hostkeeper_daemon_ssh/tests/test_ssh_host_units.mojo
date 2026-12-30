# =============================================================================
# test_ssh_host_units.mojo -- the real host's sshd unit: found by `systemctl show`, started without stopping anything, and
# reloaded (a socket-activated sshd by the service its socket triggers), over a scripted process port.
# =============================================================================
#
# The port of the first part of crates/hostkeeper-daemon/src/ssh_host_tests.rs (the host over a scripted process port, no real
# `systemctl`). The scripted port is `ArgvRunner` (testing_runner.mojo), which answers by the exact argv, where the Rust `Runner`
# answers by a closure.
#
# Ported: an_active_socket_is_the_unit_that_listens, the_first_loaded_service_is_the_unit,
# a_missing_masked_or_unaskable_unit_is_told_apart, start_enables_and_starts_and_stops_nothing, a_start_that_fails_says_what_failed,
# a_reload_is_a_reload, a_socket_with_one_listener_reloads_the_service_it_started,
# a_socket_with_no_running_listener_has_nothing_to_reload, a_socket_reload_that_cannot_be_made_is_an_error.
# Not ported: nothing of this part.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_observe.error import RunError
from hostkeeper_observe.ports import CommandOutput

from hostkeeper_daemon_ssh.ssh_host import SshdUnit, SystemHost, Tools, UnitError
from hostkeeper_daemon_ssh.testing_runner import ArgvRunner, ok, out

comptime Host = SystemHost[ArgvRunner]
"""The real host over the scripted port."""

comptime SOCKET_SHOW = "systemctl show -p Accept,Triggers ssh.socket"
"""What `systemctl show -p Accept,Triggers ssh.socket` asks, as a line of `ArgvRunner.lines`."""

comptime SERVICE_SHOW = "systemctl show -p LoadState,ActiveState,UnitFileState ssh.service"
"""What `systemctl show` asks of `ssh.service`, as a line."""


def _host(runner: ArgvRunner) -> Host:
    """The real host over `runner`, with the programs of the Rust tests under `/x` and nothing of `/etc` in reach."""
    var tools = Tools.linux()
    tools.systemctl = "/x/systemctl"
    tools.sshd = "/x/sshd"
    tools.ssh_keygen = "/x/ssh-keygen"
    tools.id = "/x/id"
    tools.etc = "/nowhere"
    tools.work = "/nowhere/krl-work"
    tools.privsep = "/nowhere/run-sshd"
    return Host(runner.copy(), tools^)


def _exit(code: Int) -> CommandOutput:
    """A run that exited with `code` and printed nothing."""
    return out(Optional[Int32](Int32(code)), "")


def _shown(load: String, active: String, file: String) -> CommandOutput:
    """What `systemctl show` prints of a unit: its load state, active state and unit file state."""
    return ok("LoadState=" + load + "\nActiveState=" + active + "\nUnitFileState=" + file + "\n")


def _show_argv(unit: String) -> List[String]:
    """The argv of `systemctl show` asking a unit's states."""
    return ["/x/systemctl", "show", "-p", "LoadState,ActiveState,UnitFileState", unit]


@fieldwise_init
struct _Unit(Copyable, Movable):
    """A unit of the scripted manager: its name, load state, active state and unit file state."""

    var name: String
    var load: String
    var active: String
    var file: String


def _manager(units: List[_Unit]) -> ArgvRunner:
    """A manager whose units are `units`; any other of the three names sshd may have is not found, and any other command exits 0."""
    var runner = ArgvRunner()
    for name in ["ssh.socket", "ssh.service", "sshd.service"]:
        var shown = _shown("not-found", "inactive", "")
        for unit in units:
            if unit.name == name:
                shown = _shown(unit.load, unit.active, unit.file)
        runner.on(_show_argv(name), shown^)
    return runner^


def _same_lines(got: List[String], want: List[String]) raises:
    """Both lists hold the same lines."""
    assert_equal(len(got), len(want), "the number of runs")
    for i in range(len(want)):
        assert_equal(got[i], want[i], "run " + String(i))


def _unit_of(host: Host) raises -> SshdUnit:
    """The unit the host finds; the test fails when it finds none."""
    try:
        return host.unit()
    except e:
        raise Error("no unit: " + String(e))


def _no_unit(host: Host) raises -> UnitError:
    """Why the host finds no unit; the test fails when it finds one."""
    try:
        _ = host.unit()
    except e:
        return e
    raise Error("a unit was found")


def _started(host: Host, unit: SshdUnit) raises:
    """Starts `unit`; the test fails when the start is refused."""
    try:
        host.start(unit)
    except e:
        raise Error("start failed: " + e)


def _start_error(host: Host, unit: SshdUnit) raises -> String:
    """What the start of `unit` says failed; the test fails when it succeeds."""
    try:
        host.start(unit)
    except e:
        return e
    raise Error("the start succeeded")


def _reloaded(host: Host, unit: SshdUnit) raises:
    """Reloads `unit`; the test fails when the reload is refused."""
    try:
        host.reload(unit)
    except e:
        raise Error("reload failed: " + e)


def _reload_error(host: Host, unit: SshdUnit) raises -> String:
    """What the reload of `unit` says failed; the test fails when it succeeds."""
    try:
        host.reload(unit)
    except e:
        return e
    raise Error("the reload succeeded")


def _service(name: String) -> SshdUnit:
    """The service unit `name`."""
    return SshdUnit.service(name)


# Proves an active socket unit is the one that listens, found with one question and nothing changed, whatever service units exist.
# Catches a host that looks at the service units first, or asks more than once or changes the manager while looking.
def test_an_active_socket_is_the_unit_that_listens() raises:
    var units = List[_Unit]()
    units.append(_Unit("ssh.socket", "loaded", "active", "enabled"))
    units.append(_Unit("ssh.service", "loaded", "inactive", "disabled"))
    var runner = _manager(units)
    assert_true(_unit_of(_host(runner)) == SshdUnit.socket())
    _same_lines(runner.lines(), ["systemctl show -p LoadState,ActiveState,UnitFileState ssh.socket"])


# Proves with no active socket the first loaded of `ssh.service` and `sshd.service` is the unit, whether it runs or not. Catches a
# host that prefers the running service, or skips a loaded one that is stopped.
def test_the_first_loaded_service_is_the_unit() raises:
    var units = List[_Unit]()
    units.append(_Unit("ssh.socket", "loaded", "inactive", "disabled"))
    units.append(_Unit("ssh.service", "loaded", "inactive", "disabled"))
    units.append(_Unit("sshd.service", "loaded", "active", "enabled"))
    var ssh = _manager(units)
    assert_true(_unit_of(_host(ssh)) == _service("ssh.service"))

    var only = List[_Unit]()
    only.append(_Unit("sshd.service", "loaded", "active", "enabled"))
    var sshd = _manager(only)
    assert_true(_unit_of(_host(sshd)) == _service("sshd.service"))
    assert_equal(len(sshd.lines()), 3)


# Proves a host with no unit of sshd is `MISSING`, one whose unit is masked is `MASKED` (the daemon does not unmask), and one
# whose service manager cannot be asked, by its exit or by failing to run, is `NO_MANAGER`. Catches a masked unit reported as
# missing (and so unmasked or installed over), or a dead manager reported as an absent sshd.
def test_a_missing_masked_or_unaskable_unit_is_told_apart() raises:
    var none = _manager(List[_Unit]())
    assert_true(_no_unit(_host(none)) == UnitError.MISSING)

    var masks = List[_Unit]()
    masks.append(_Unit("ssh.service", "masked", "inactive", "masked"))
    var masked = _manager(masks)
    assert_true(_no_unit(_host(masked)) == UnitError.MASKED)

    var failing = ArgvRunner()
    failing.otherwise(_exit(1))
    assert_true(_no_unit(_host(failing)) == UnitError.NO_MANAGER)

    var absent = ArgvRunner()
    absent.otherwise_error(RunError.empty())
    assert_true(_no_unit(_host(absent)) == UnitError.NO_MANAGER)

    var late = ArgvRunner()
    late.on(_show_argv("ssh.socket"), _shown("loaded", "inactive", "disabled"))
    late.otherwise(_exit(1))
    assert_true(_no_unit(_host(late)) == UnitError.NO_MANAGER)


# Proves starting a disabled, stopped service enables it and starts it, in that order; an enabled running one is left alone; a
# socket is left alone; and nothing is ever stopped. Catches a start that restarts a running sshd, starts before it enables, or
# touches a socket.
def test_start_enables_and_starts_and_stops_nothing() raises:
    var disabled = List[_Unit]()
    disabled.append(_Unit("ssh.service", "loaded", "inactive", "disabled"))
    var down = _manager(disabled)
    var unit = _service("ssh.service")
    _started(_host(down), unit)
    _same_lines(
        down.lines(),
        [
            "systemctl show -p LoadState,ActiveState,UnitFileState ssh.service",
            "systemctl enable ssh.service",
            "systemctl start ssh.service",
        ],
    )

    var running = List[_Unit]()
    running.append(_Unit("ssh.service", "loaded", "active", "enabled"))
    var up = _manager(running)
    _started(_host(up), unit)
    assert_equal(len(up.lines()), 1)

    var socket = _manager(List[_Unit]())
    _started(_host(socket), SshdUnit.socket())
    assert_equal(len(socket.lines()), 0)

    var all = String()
    for line in down.lines():
        all += line
    for line in up.lines():
        all += line
    assert_false("stop" in all)
    assert_false("restart" in all)
    assert_false("disable" in all)


# Proves a start that cannot ask the manager, enable the unit or start it is an error that says which program failed, and how
# (could not be run, an exit, a signal). Catches a start that reports success when a step failed, or an error that does not say
# what failed.
def test_a_start_that_fails_says_what_failed() raises:
    var unit = _service("ssh.service")
    var blind = ArgvRunner()
    blind.otherwise(_exit(1))
    assert_equal(_start_error(_host(blind), unit), "systemctl failed")

    var no_enable = ArgvRunner()
    no_enable.on(_show_argv("ssh.service"), _shown("loaded", "inactive", "disabled"))
    no_enable.otherwise(_exit(1))
    assert_equal(_start_error(_host(no_enable), unit), "systemctl ended with exit 1")

    var no_start = ArgvRunner()
    no_start.on(_show_argv("ssh.service"), _shown("loaded", "inactive", "enabled"))
    no_start.otherwise(out(Optional[Int32](), ""))
    assert_equal(_start_error(_host(no_start), unit), "systemctl ended with a signal")

    var unrunnable = ArgvRunner()
    unrunnable.on(_show_argv("ssh.service"), _shown("loaded", "inactive", "enabled"))
    unrunnable.otherwise_error(RunError.empty())
    assert_equal(_start_error(_host(unrunnable), unit), "systemctl could not be run")


# Proves a reload of a service asks the manager to reload it (never a restart), and a reload that fails is an error. Catches a
# reload done as a restart, which drops the sessions it is meant to keep, or a failed reload taken for success.
def test_a_reload_is_a_reload() raises:
    var runner = ArgvRunner()
    var unit = _service("sshd.service")
    _reloaded(_host(runner), unit)
    _same_lines(runner.lines(), ["systemctl reload sshd.service"])

    var failing = ArgvRunner()
    failing.otherwise(_exit(1))
    var said = _reload_error(_host(failing), unit)
    assert_equal(said, "systemctl ended with exit 1")


def _socket_manager(socket: String, service: String, reload: Int) -> ArgvRunner:
    """A manager whose `ssh.socket` prints `socket` for its `Accept` and `Triggers`, whose `ssh.service` is in the active state
    `service`, and whose `systemctl reload ssh.service` exits `reload`; any other command exits 1."""
    var runner = ArgvRunner()
    runner.on(["/x/systemctl", "show", "-p", "Accept,Triggers", "ssh.socket"], ok(socket))
    runner.on(_show_argv("ssh.service"), _shown("loaded", service, "disabled"))
    runner.on(["/x/systemctl", "reload", "ssh.service"], _exit(reload))
    runner.otherwise(_exit(1))
    return runner^


# Proves that where `ssh.socket` hands every connection to one listener (`Accept=no`, Debian's and Ubuntu's default) and the
# service it triggers runs, a reload reloads that service: that listener read its configuration when the socket started it and
# reads the setup's files only at a reload. Catches a socket-activated host where the files are written, `sshd -T` shows them,
# and the running sshd still refuses every certificate.
def test_a_socket_with_one_listener_reloads_the_service_it_started() raises:
    var runner = _socket_manager("Accept=no\nTriggers=ssh.service\n", "active", 0)
    _reloaded(_host(runner), SshdUnit.socket())
    _same_lines(runner.lines(), [SOCKET_SHOW, SERVICE_SHOW, "systemctl reload ssh.service"])


# Proves a socket that has started no listener yet, and a socket that starts sshd per connection (`Accept=yes`), are not
# reloaded: the next sshd reads the files when it starts, and nothing is started or reloaded that does not run. Catches a reload
# of a service that is not running, which fails, and a reload of a per-connection socket.
def test_a_socket_with_no_running_listener_has_nothing_to_reload() raises:
    var idle = _socket_manager("Accept=no\nTriggers=ssh.service\n", "inactive", 0)
    _reloaded(_host(idle), SshdUnit.socket())
    _same_lines(idle.lines(), [SOCKET_SHOW, SERVICE_SHOW])

    var per_connection = _socket_manager("Accept=yes\nTriggers=\n", "active", 0)
    _reloaded(_host(per_connection), SshdUnit.socket())
    _same_lines(per_connection.lines(), [SOCKET_SHOW])


# Proves a socket reload fails, and says what failed, when the socket cannot be asked, when the service it triggers cannot be
# asked, and when that service's reload fails: the setup then puts the files back rather than report a trust the listening sshd
# does not hold. Catches a reload that reports success over a listener that never read the files.
def test_a_socket_reload_that_cannot_be_made_is_an_error() raises:
    var unaskable = ArgvRunner()
    unaskable.otherwise(_exit(1))
    assert_equal(_reload_error(_host(unaskable), SshdUnit.socket()), "systemctl ended with exit 1")

    var service_unaskable = _socket_manager("Accept=no\nTriggers=sshd-other.service\n", "", 0)
    assert_equal(_reload_error(_host(service_unaskable), SshdUnit.socket()), "systemctl failed")

    var reload_fails = _socket_manager("Accept=no\nTriggers=ssh.service\n", "active", 1)
    assert_equal(_reload_error(_host(reload_fails), SshdUnit.socket()), "systemctl ended with exit 1")
    _same_lines(reload_fails.lines(), [SOCKET_SHOW, SERVICE_SHOW, "systemctl reload ssh.service"])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
