# =============================================================================
# test_stage_frame.mojo -- the stage's frame: the scope and the package manager it picks, what it defers before and after the package manager's part,
# the runs that end without an exit, the lock wait, and the sizes.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/linux/stage_tests.rs, its seven tests of the frame (the host's disk, the wait and the
# host's programs are test_stage_programs'), and three new ones for what the Mojo port made explicit. Every test runs the real `Stage` over the
# `FakeHost` of testing_stage; nothing sleeps.
#
# - test_a_scope_that_is_not_security_or_all_defers_before_anything_runs: an order whose `linux_scope` is unspecified or a number this release
#   does not know defers `linux_scope_invalid`, naming the value, and runs nothing. Catches a missing scope read as `all`, which would stage every update.
# - test_a_host_with_no_package_manager_defers: a host with none of the three programs defers `no_package_manager`. Catches a stage that guesses a
#   package manager it does not have.
# - test_the_package_manager_is_apt_then_dnf_then_apk: the manager is apt-get where it is there, else dnf, else apk, and none without any of them.
#   Catches a host with two package managers staged with the one the look did not read.
# - test_own_packages_that_cannot_be_read_defer: hostkeeper's own packages unreadable defer `own_packages_unreadable` before anything runs. Catches a
#   stage that goes on without knowing what it must leave out, and so downloads hostkeeper's own packages.
# - test_a_directory_that_cannot_be_made_or_measured_defers: a download directory that cannot be made, or whose free space cannot be read, defers
#   `stage_dir_failed` with the disk's reason and downloads nothing. Catches an unreadable free space taken as enough.
# - test_runs_that_end_without_an_exit_defer_naming_the_step: a command that could not be run, one stopped at its deadline, one ended by a signal,
#   and a listing that could not be run or was ended by a signal each defer with the step named and no argument, and wait for nothing. Catches a run
#   without an exit code read as a success.
# - test_scaled_rounds_up_and_refuses_what_is_not_a_number: a number and a unit are scaled exactly, a fraction rounded up to a byte; a number with
#   no whole part, two points, a sign, more than 6 decimals, or past u64 is refused. Catches a fraction dropped, which makes an estimate too small.
# - test_busy_holds_for_each_manager_and_never_for_never: `Busy.apt()`, `.dnf()` and `.apk()` hold for the lock text of their manager alone and
#   `Busy.never()` for nothing, and each is equal to itself and to no other. Catches a lock test of one manager applied to another's run.
# - test_manager_under_names_its_program_and_writes_itself: each manager's program path, its `busy` test and its Debug text. Catches a manager
#   that runs another's program or tests another's lock.
# - test_a_lock_wait_stops_at_the_bound_and_waits_the_poll_in_steps: a lock held through a bound of 5 seconds waits 2, 2 and then the 1 left, runs
#   the program 4 times and defers `package_manager_busy` naming the seconds held and the bound. Catches a wait past the bound or one that never ends.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import LinuxScope as WireScope
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.linux import REASON_NO_PACKAGE_MANAGER, REASON_OWN_PACKAGES_UNREADABLE, REASON_SCOPE_INVALID
from hostkeeper_daemon_maintenance.look_apt import APT_GET
from hostkeeper_daemon_maintenance.stage_calls import (
    Busy,
    Calls,
    Manager,
    REASON_BUSY,
    REASON_DOWNLOAD_FAILED,
    REASON_LISTING_FAILED,
    REASON_STAGE_DIR,
    scaled,
)
from hostkeeper_daemon_maintenance.testing_look import put_empty, scratch
from hostkeeper_daemon_maintenance.testing_stage import (
    Answer,
    FakeHost,
    TIMED_OUT,
    assert_deferred,
    assert_no_size,
    assert_size,
    host_with,
    joined,
    joined_lists,
    numbers,
    outcome_of,
    params,
    params_scoped,
)
from hostkeeper_daemon_maintenance.testing_tool import args

comptime APT: String = "/usr/bin/apt-get"
comptime LOCKED: String = "E: Could not get lock /var/lib/apt/lists/lock. It is held by process 4242 (apt-get)"


def _apt_host() raises -> FakeHost:
    """A fake host whose apt-get refreshes, simulates one security update and lists one archive of 10 bytes."""
    var fake = FakeHost()
    fake.always(args("update", "-qq"), Answer.ran(0, "", ""))
    fake.always(
        args("--simulate", "-qq", "dist-upgrade"),
        Answer.ran(0, "Inst openssl [3.0.13-0ubuntu3.2] (3.0.13-0ubuntu3.4 Ubuntu:24.04/noble-security [amd64])\n", ""),
    )
    fake.always(
        args("--print-uris", "-qq", "install", "--only-upgrade", "openssl"),
        Answer.ran(0, "'http://archive.example.com/openssl.deb' openssl.deb 10 SHA512:1\n", ""),
    )
    return fake^


def _download_args() -> List[String]:
    return args("--download-only", "-y", "-qq", "-o", "Dpkg::Options::=--force-confold", "install", "--only-upgrade", "openssl")


def test_a_scope_that_is_not_security_or_all_defers_before_anything_runs() raises:
    var root = host_with("stage-scope", APT)
    var values = List[Int]()
    values.append(0)
    values.append(9)
    for i in range(len(values)):
        var fake = _apt_host()
        var outcome = outcome_of(fake, root, 300, params_scoped(values[i]))
        assert_deferred(outcome, REASON_SCOPE_INVALID, "linux_scope " + String(values[i]) + " is not security or all")
        assert_equal(len(fake.calls()), 0)


def test_a_host_with_no_package_manager_defers() raises:
    var root = scratch("stage-none")
    var fake = _apt_host()
    var outcome = outcome_of(fake, root, 300, params(WireScope(WireScope.LINUX_SCOPE_SECURITY)))
    assert_deferred(outcome, REASON_NO_PACKAGE_MANAGER, "this host has none of apt-get, dnf and apk")
    assert_equal(len(fake.calls()), 0)


def _under(root: String) -> Optional[Manager]:
    return Manager.under(HostRoot.at(root))


def test_the_package_manager_is_apt_then_dnf_then_apk() raises:
    var root = host_with("stage-managers", "/sbin/apk")
    assert_true(_under(root).value() == Manager(Manager.APK))
    put_empty(root, "/usr/bin/dnf")
    assert_true(_under(root).value() == Manager(Manager.DNF))
    put_empty(root, "/usr/bin/apt-get")
    assert_true(_under(root).value() == Manager(Manager.APT))
    assert_false(Bool(_under(scratch("stage-bare"))))
    assert_equal(Manager(Manager.APT).program(), "/usr/bin/apt-get")
    assert_equal(Manager(Manager.DNF).program(), "/usr/bin/dnf")
    assert_equal(Manager(Manager.APK).program(), "/sbin/apk")


def test_own_packages_that_cannot_be_read_defer() raises:
    var root = host_with("stage-own", APT)
    var fake = _apt_host()
    fake.own_fails("placed.json could not be read")
    var outcome = outcome_of(fake, root, 300, params(WireScope(WireScope.LINUX_SCOPE_SECURITY)))
    assert_deferred(outcome, REASON_OWN_PACKAGES_UNREADABLE, "own packages: placed.json could not be read")
    assert_equal(len(fake.calls()), 0)


def test_a_directory_that_cannot_be_made_or_measured_defers() raises:
    var root = host_with("stage-dir", APT)
    var scope = WireScope(WireScope.LINUX_SCOPE_SECURITY)
    var fake = _apt_host()
    fake.make_fails("/var/cache/apt/archives could not be made: read-only")
    var outcome = outcome_of(fake, root, 300, params(scope))
    assert_deferred(outcome, REASON_STAGE_DIR, "/var/cache/apt/archives could not be made: read-only")
    assert_equal(len(fake.measured()), 0)

    var other = _apt_host()
    other.free_fails("the free space of /var/cache/apt/archives could not be read")
    var second = outcome_of(other, root, 300, params(scope))
    assert_deferred(second, REASON_STAGE_DIR, "the free space of /var/cache/apt/archives could not be read")
    var download = joined(_download_args())
    var lists = other.arg_lists()
    for i in range(len(lists)):
        assert_true(joined(lists[i]) != download, "the download ran after the free space could not be read")


def _script(which: Int, fake: FakeHost) raises:
    """Scripts one of the five runs that end without an exit."""
    if which == 0:
        fake.always(args("update", "-qq"), Answer.failing("No such file"))
    elif which == 1:
        fake.always(_download_args(), Answer.failing(TIMED_OUT))
    elif which == 2:
        fake.always(_download_args(), Answer.signalled())
    elif which == 3:
        fake.always(args("--simulate", "-qq", "dist-upgrade"), Answer.failing("No such file"))
    else:
        fake.always(args("--simulate", "-qq", "dist-upgrade"), Answer.signalled())


def _case_reason(which: Int) -> String:
    if which == 0 or which == 3 or which == 4:
        return REASON_LISTING_FAILED
    return REASON_DOWNLOAD_FAILED


def _case_detail(which: Int) -> String:
    if which == 0:
        return "apt-get update could not be run: No such file"
    if which == 1:
        return "apt-get --download-only did not finish within its deadline"
    if which == 2:
        return "apt-get --download-only was ended by a signal"
    if which == 3:
        return "apt-get dist-upgrade simulation could not be run: No such file"
    return "apt-get dist-upgrade simulation was ended by a signal"


def test_runs_that_end_without_an_exit_defer_naming_the_step() raises:
    var root = host_with("stage-ends", APT)
    for which in range(5):
        var fake = _apt_host()
        _script(which, fake)
        var outcome = outcome_of(fake, root, 300, params(WireScope(WireScope.LINUX_SCOPE_SECURITY)))
        assert_deferred(outcome, _case_reason(which), _case_detail(which))
        assert_equal(len(fake.waits()), 0, "case " + String(which))


def test_scaled_rounds_up_and_refuses_what_is_not_a_number() raises:
    assert_size(scaled("12", 1024), 12288, "12")
    assert_size(scaled("1.5", 1024), 1536, "1.5")
    assert_size(scaled("0.1", 1), 1, "0.1")
    assert_size(scaled("1.", 1), 1, "1.")
    assert_size(scaled("0.000001", 1_000_000), 1, "0.000001")
    var refused = List[String]()
    refused.append("")
    refused.append(".5")
    refused.append("1.2.3")
    refused.append("+1")
    refused.append("1.1234567")
    refused.append("18446744073709551616")
    refused.append("340282366920938463463374607431768211456")
    for i in range(len(refused)):
        assert_no_size(scaled(refused[i], 1), refused[i])
    assert_no_size(scaled("18446744073709551615", 2), "past u64 once scaled")
    assert_no_size(scaled("340282366920938463463374607431768211455", 2), "past u128 once scaled")
    assert_size(scaled("18446744073709551615", 1), 18446744073709551615, "the largest")


def test_busy_holds_for_each_manager_and_never_for_never() raises:
    assert_true(Busy.apt().held(Optional[Int](100), LOCKED))
    assert_true(Busy.apt().held(Optional[Int](2), "dpkg: error: dpkg frontend lock was locked by another process with pid 7"))
    assert_true(Busy.apt().held(Optional[Int](), "E: Could not get lock /var/cache/apt/archives/lock"))
    assert_false(Busy.apt().held(Optional[Int](0), LOCKED))
    assert_false(Busy.apt().held(Optional[Int](100), "E: Unable to locate package x"))
    assert_true(Busy.dnf().held(Optional[Int](200), ""))
    assert_false(Busy.dnf().held(Optional[Int](1), "Error: locked"))
    assert_false(Busy.dnf().held(Optional[Int](), ""))
    var lock_lines = "ERROR: Unable to lock database: Resource temporarily unavailable\nERROR: Failed to open apk database\n"
    assert_true(Busy.apk().held(Optional[Int](99), lock_lines))
    assert_false(Busy.apk().held(Optional[Int](0), lock_lines))
    assert_false(Busy.apk().held(Optional[Int](1), "ERROR: unable to select packages"))
    assert_false(Busy.never().held(Optional[Int](100), LOCKED))
    assert_false(Busy.never().held(Optional[Int](200), lock_lines))
    assert_true(Busy.apt() == Busy.apt())
    assert_true(Busy.apt() != Busy.dnf())
    assert_true(Busy.never() != Busy.apk())


def test_manager_under_names_its_program_and_writes_itself() raises:
    assert_equal(String(Manager(Manager.APT)), "Apt")
    assert_equal(String(Manager(Manager.DNF)), "Dnf")
    assert_equal(String(Manager(Manager.APK)), "Apk")
    assert_true(Manager(Manager.APT).busy() == Busy.apt())
    assert_true(Manager(Manager.DNF).busy() == Busy.dnf())
    assert_true(Manager(Manager.APK).busy() == Busy.apk())
    assert_true(Manager(Manager.APT) != Manager(Manager.DNF))
    assert_equal(Manager(Manager.APT).program(), APT_GET)


def test_a_lock_wait_stops_at_the_bound_and_waits_the_poll_in_steps() raises:
    var fake = FakeHost()
    fake.always(args("update", "-qq"), Answer.ran(100, "", LOCKED))
    var calls = Calls[FakeHost, FakeHost](APT, fake.copy(), fake.copy(), 5)
    var failure = String()
    try:
        _ = calls.command("apt-get update", args("update", "-qq"), Busy.apt(), REASON_LISTING_FAILED, 600)
    except e:
        assert_true(e.is_deferred)
        assert_equal(e.reason, REASON_BUSY)
        failure = e.detail
    assert_equal(failure, "the package manager's lock was held for 5s of 5s (apt-get update)")
    assert_equal(numbers(fake.waits()), "2,2,1")
    assert_equal(joined_lists(fake.arg_lists()), joined_lists([args("update", "-qq"), args("update", "-qq"), args("update", "-qq"), args("update", "-qq")]))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
