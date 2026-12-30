# =============================================================================
# test_linux_apt.mojo -- the apt upgrader of the maintenance hook's `linux` kind: refresh, simulate, hold what hostkeeper installs,
# install the run's scope, over a scripted `apt-get`, `apt-mark` and `env`.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-daemon/src/maintenance_linux/apt_tests.rs (fourteen of its fifteen; the one that
# compares the install with the look is test_linux_apt_look.mojo) and one new test of `moving_own` and `security_names`. Files
# read, staged by the BUCK `test_data` of this file: `fixtures/maintenance/apt/{ubuntu_2404,debian12_held,nothing_to_do,
# ubuntu_2404_new_packages}.txt` from //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: the four `FakeLaunchctl`s are one `KeyedToolRunner` answering by program and exact arguments, so the
# whole sequence of programs a run made is one list (`rendered(calls)`), which also pins the order the Rust asserted per fake; a
# call whose arguments are not scripted fails as an unscripted fake does.
#
# Tests:
#   test_security_scope_installs_the_security_list_after_holding_the_own_package  -- refresh, simulation, `apt-mark hold hostkeeper`,
#       then one install through `env` with the scripts' environment first, naming the installed security and kernel packages in
#       the simulation's order and leaving out the own package and the non-security update. Catches an install that names a package
#       the look does not report, one that moves the own package, a missing hold, a changed order of the programs.
#   test_all_scope_runs_dist_upgrade_after_the_hold  -- the all scope holds once and installs with `dist-upgrade`. Catches the
#       all scope naming packages, or installing before the hold.
#   test_no_hold_when_no_own_package_moves  -- a simulation that moves no own package runs no `apt-mark`. Catches a hold of a
#       package that is not moving.
#   test_security_scope_with_nothing_due_installs_nothing  -- nothing due under the security scope runs refresh and simulation only.
#       Catches an install run with no package named.
#   test_security_scope_names_no_package_that_is_not_installed  -- a simulation that installs a new library and a new kernel image
#       beside one installed security update installs that update alone and holds nothing. Catches a new package named to
#       `--only-upgrade`, which apt refuses.
#   test_security_scope_with_only_new_packages_installs_nothing  -- a simulation of packages not installed yet runs no install.
#       Catches an install of nothing.
#   test_architecture_suffixes_and_repeats_are_handled  -- a foreign architecture is named as apt printed it, an own package is
#       matched without its architecture, a package named twice is installed once. Catches a double name, an own package with
#       `:amd64` left unheld.
#   test_a_failed_install_names_the_step_and_the_exit  -- exit code and first line of standard error of `apt-get install`, as
#       `install_failed`. Catches a failure without its step or one that carries every line.
#   test_a_failed_refresh_stops_before_everything_else  -- a refresh that exits 100 fails naming `apt-get update` and runs nothing
#       after it. Catches a simulation or an install over a stale index.
#   test_a_failed_hold_runs_no_install  -- a hold that fails names `apt-mark hold` and no install runs. Catches an own package
#       upgraded unheld.
#   test_the_lock_wait_reaches_every_program  -- the lock wait is the dpkg lock timeout of the refresh, the simulation and the
#       install, and the hold, which has no such option, is given none. Catches a lock wait lost on one program, or an option
#       `apt-mark` does not know.
#   test_the_host_upgrader_is_apt  -- the program names, the upgrader's name `apt` and a host upgrader built for the largest lock
#       wait with no run. Catches a changed program path, an overflow of the lock wait at build time.
#   test_the_install_environment_is_a_path_no_questions_and_needrestart_suspended  -- the four words `env` is given before
#       `apt-get`. Catches an install with no PATH, or whose needrestart restarts the host's services mid-run.
#   test_a_failed_simulation_runs_no_hold_and_no_install  -- a simulation that exits 100 names itself and nothing is held or
#       installed. Catches an install over a plan that never ran.
#   test_the_own_and_security_names_come_from_the_simulation  -- `moving_own` (names without architecture, sorted, once each) and
#       `security_names` (the simulation's order, as printed, only installed packages) called on the parsed lines. Catches an own
#       list in arrival order, an architecture kept in a hold, a new package in the install.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.linux import REASON_INSTALL_FAILED, Upgrade
from hostkeeper_daemon_maintenance.linux_apt import (
    APT_MARK,
    AptUpgrade,
    ENV,
    apt_at_host,
    moving_own,
    scripts_env,
    security_names,
)
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_apt import APT_GET, AptUpdate
from hostkeeper_daemon_maintenance.testing_linux import (
    apt_install_args,
    apt_rig,
    assert_ran,
    hold_args,
    line,
    refresh_args,
    rendered,
    simulate_args,
)
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, exited, success
from hostkeeper_steps._sys import read_text

comptime FIXTURES = "fixtures/maintenance/apt/"
comptime Apt = AptUpgrade[KeyedToolRunner]
comptime ONLY_NEW = (
    "Inst libdrm-amdgpu1 (2.4.125-1ubuntu0.1~24.04.2 Ubuntu:24.04/noble-updates, Ubuntu:24.04/noble-security [amd64])\n"
    "Inst linux-image-6.8.0-151-generic (6.8.0-151.151 Ubuntu:24.04/noble-updates [amd64])\n"
)


def _fixture(name: String) raises -> String:
    return read_text(String(FIXTURES) + name + ".txt")


# The apt upgrader over a runner whose refresh, simulation and hold answer; the install is scripted by each test.
struct Rig(Movable):
    var tool: KeyedToolRunner
    var apt: Apt
    var lock: UInt64

    def __init__(out self, simulation: String, lock: UInt64 = 300):
        self.tool = apt_rig(simulation, lock)
        self.lock = lock
        self.apt = Apt(self.tool.copy(), lock)

    # Scripts the install `env` is asked for, after its common arguments, to succeed.
    def install_ok(self, rest: List[String]):
        self.tool.always(ENV, apt_install_args(self.lock, rest), success(""))

    # The line of the install `env` is asked for, after its common arguments.
    def install_line(self, rest: List[String]) -> String:
        return line(ENV, apt_install_args(self.lock, rest))

    def refresh_line(self) -> String:
        return line(APT_GET, refresh_args(self.lock))

    def simulate_line(self) -> String:
        return line(APT_GET, simulate_args(self.lock))

    def hold_line(self) -> String:
        return line(APT_MARK, hold_args())

    def calls(self) -> List[String]:
        return rendered(self.tool.calls())


def _own() -> List[String]:
    return ["hostkeeper"]


def _scope(kind: Int) -> LinuxScope:
    return LinuxScope(kind)


def _run(rig: Rig, scope: Int) raises:
    rig.apt.upgrade(Upgrade(_scope(scope), _own()))


# The failure of an upgrade that must fail; one that succeeded stops the test.
def _failure(rig: Rig, scope: Int) raises -> KindError:
    try:
        rig.apt.upgrade(Upgrade(_scope(scope), _own()))
    except e:
        return e.copy()
    raise Error("the upgrade succeeded, a failure was expected")


def _failed(detail: String) -> KindError:
    return KindError.failed(REASON_INSTALL_FAILED, detail)


def _security_install() -> List[String]:
    return ["install", "--only-upgrade", "libc6", "libc-bin", "openssl", "linux-generic"]


def test_security_scope_installs_the_security_list_after_holding_the_own_package() raises:
    var rig = Rig(_fixture("ubuntu_2404"))
    rig.install_ok(_security_install())
    _run(rig, LinuxScope.SECURITY)
    var want: List[String] = [
        rig.refresh_line(),
        rig.simulate_line(),
        rig.hold_line(),
        rig.install_line(_security_install()),
    ]
    assert_equal(rig.calls(), want)
    # The environment words come first, `apt-get` and its options after them, the verb last.
    var install = rig.tool.calls_of(ENV)
    assert_equal(len(install), 1)
    assert_ran(install[0], ENV, apt_install_args(300, _security_install()))
    assert_equal(install[0].args[0], "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
    assert_equal(install[0].args[4], APT_GET)


def test_all_scope_runs_dist_upgrade_after_the_hold() raises:
    var rig = Rig(_fixture("ubuntu_2404"))
    var rest: List[String] = ["dist-upgrade"]
    rig.install_ok(rest)
    _run(rig, LinuxScope.ALL)
    assert_equal(len(rig.tool.calls_of(APT_MARK)), 1)
    var want: List[String] = [rig.refresh_line(), rig.simulate_line(), rig.hold_line(), rig.install_line(rest)]
    assert_equal(rig.calls(), want)


def test_no_hold_when_no_own_package_moves() raises:
    var rig = Rig(_fixture("debian12_held"))
    var rest: List[String] = ["dist-upgrade"]
    rig.install_ok(rest)
    _run(rig, LinuxScope.ALL)
    assert_equal(len(rig.tool.calls_of(APT_MARK)), 0)
    var want: List[String] = [rig.refresh_line(), rig.simulate_line(), rig.install_line(rest)]
    assert_equal(rig.calls(), want)


def test_security_scope_with_nothing_due_installs_nothing() raises:
    var rig = Rig(_fixture("nothing_to_do"))
    _run(rig, LinuxScope.SECURITY)
    assert_equal(len(rig.tool.calls_of(APT_MARK)), 0)
    assert_equal(len(rig.tool.calls_of(ENV)), 0)
    var want: List[String] = [rig.refresh_line(), rig.simulate_line()]
    assert_equal(rig.calls(), want)


def test_security_scope_names_no_package_that_is_not_installed() raises:
    var rig = Rig(_fixture("ubuntu_2404_new_packages"))
    var rest: List[String] = ["install", "--only-upgrade", "python3-jwt"]
    rig.install_ok(rest)
    _run(rig, LinuxScope.SECURITY)
    assert_equal(len(rig.tool.calls_of(APT_MARK)), 0)
    var want: List[String] = [rig.refresh_line(), rig.simulate_line(), rig.install_line(rest)]
    assert_equal(rig.calls(), want)


def test_security_scope_with_only_new_packages_installs_nothing() raises:
    var rig = Rig(String(ONLY_NEW))
    _run(rig, LinuxScope.SECURITY)
    assert_equal(len(rig.tool.calls_of(APT_MARK)), 0)
    assert_equal(len(rig.tool.calls_of(ENV)), 0)
    var want: List[String] = [rig.refresh_line(), rig.simulate_line()]
    assert_equal(rig.calls(), want)


def test_architecture_suffixes_and_repeats_are_handled() raises:
    var simulation = String(
        "Inst libc6:i386 [2.39-1] (2.39-2 Ubuntu:24.04/noble-security [i386])\n"
        "Inst libc6:i386 [2.39-1] (2.39-2 Ubuntu:24.04/noble-security [i386])\n"
        "Inst hostkeeper:amd64 [1.4.0-1] (1.5.0-1 hostkeeper:stable [amd64])\n"
    )
    var rig = Rig(simulation)
    var rest: List[String] = ["install", "--only-upgrade", "libc6:i386"]
    rig.install_ok(rest)
    _run(rig, LinuxScope.SECURITY)
    assert_equal(len(rig.tool.calls_of(ENV)), 1)
    var want: List[String] = [rig.refresh_line(), rig.simulate_line(), rig.hold_line(), rig.install_line(rest)]
    assert_equal(rig.calls(), want)


def test_a_failed_install_names_the_step_and_the_exit() raises:
    var rig = Rig(_fixture("ubuntu_2404"))
    rig.tool.always(
        ENV,
        apt_install_args(300, _security_install()),
        exited(
            100,
            "",
            "E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 4242 (apt)\nE: second line\n",
        ),
    )
    assert_equal(
        _failure(rig, LinuxScope.SECURITY),
        _failed(
            "apt-get install failed with exit code 100: E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by"
            " process 4242 (apt)"
        ),
    )


def test_a_failed_refresh_stops_before_everything_else() raises:
    var rig = Rig(_fixture("ubuntu_2404"))
    rig.tool.always(APT_GET, refresh_args(300), exited(100, "", "E: Failed to fetch"))
    assert_equal(
        _failure(rig, LinuxScope.ALL), _failed("apt-get update failed with exit code 100: E: Failed to fetch")
    )
    var want: List[String] = [rig.refresh_line()]
    assert_equal(rig.calls(), want)


def test_a_failed_hold_runs_no_install() raises:
    var rig = Rig(_fixture("ubuntu_2404"))
    rig.tool.always(APT_MARK, hold_args(), exited(100, "", "E: Unable to lock"))
    assert_equal(
        _failure(rig, LinuxScope.ALL), _failed("apt-mark hold failed with exit code 100: E: Unable to lock")
    )
    assert_equal(len(rig.tool.calls_of(ENV)), 0)
    var want: List[String] = [rig.refresh_line(), rig.simulate_line(), rig.hold_line()]
    assert_equal(rig.calls(), want)


def test_the_lock_wait_reaches_every_program() raises:
    var rig = Rig(_fixture("ubuntu_2404"), 42)
    var rest: List[String] = ["dist-upgrade"]
    rig.install_ok(rest)
    _run(rig, LinuxScope.ALL)
    var gets = rig.tool.calls_of(APT_GET)
    assert_equal(len(gets), 2)
    for i in range(2):
        assert_equal(gets[i].args[0], "-o")
        assert_equal(gets[i].args[1], "DPkg::Lock::Timeout=42")
    # apt-mark has no lock timeout of its own: its hold is given no option.
    var marks = rig.tool.calls_of(APT_MARK)
    assert_equal(len(marks), 1)
    assert_ran(marks[0], APT_MARK, hold_args())
    var installs = rig.tool.calls_of(ENV)
    assert_equal(len(installs), 1)
    assert_ran(installs[0], ENV, apt_install_args(42, rest))
    assert_equal(installs[0].args[6], "DPkg::Lock::Timeout=42")


def test_the_host_upgrader_is_apt() raises:
    assert_equal(APT_MARK, "/usr/bin/apt-mark")
    assert_equal(ENV, "/usr/bin/env")
    assert_equal(apt_at_host(300).name(), "apt")
    assert_equal(apt_at_host(UInt64.MAX).name(), "apt")
    var rig = Rig(_fixture("nothing_to_do"))
    assert_equal(rig.apt.name(), "apt")


def test_the_install_environment_is_a_path_no_questions_and_needrestart_suspended() raises:
    var want: List[String] = [
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        "DEBIAN_FRONTEND=noninteractive",
        "NEEDRESTART_SUSPEND=1",
        "NEEDRESTART_MODE=l",
    ]
    assert_equal(scripts_env(), want)


def test_a_failed_simulation_runs_no_hold_and_no_install() raises:
    var rig = Rig(_fixture("ubuntu_2404"))
    rig.tool.always(APT_GET, simulate_args(300), exited(100, "", "E: Broken packages"))
    assert_equal(
        _failure(rig, LinuxScope.ALL),
        _failed("apt-get dist-upgrade simulation failed with exit code 100: E: Broken packages"),
    )
    var want: List[String] = [rig.refresh_line(), rig.simulate_line()]
    assert_equal(rig.calls(), want)


def test_the_own_and_security_names_come_from_the_simulation() raises:
    var updates = List[AptUpdate]()
    updates.append(AptUpdate("tierstore:amd64", "1", "2", False, False))
    updates.append(AptUpdate("libc6:i386", "2.39-1", "2.39-2", True, False))
    updates.append(AptUpdate("hostkeeper:amd64", "1.4.0-1", "1.5.0-1", False, False))
    updates.append(AptUpdate("libc6:i386", "2.39-1", "2.39-2", True, False))
    updates.append(AptUpdate("python3-jwt", "", "2.7", True, False))
    updates.append(AptUpdate("linux-image-6.8.0-45-generic", "", "6.8.0-45.45", True, True))
    updates.append(AptUpdate("openssl", "3.0.13", "3.0.14", True, False))
    var own: List[String] = ["hostkeeper", "tierstore"]
    var moving: List[String] = ["hostkeeper", "tierstore"]
    assert_equal(moving_own(updates, own), moving)
    var security: List[String] = ["libc6:i386", "openssl"]
    assert_equal(security_names(updates, own), security)
    var none = List[String]()
    assert_equal(moving_own(updates, none), none)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
