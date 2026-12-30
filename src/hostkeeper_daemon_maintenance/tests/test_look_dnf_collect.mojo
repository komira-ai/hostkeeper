# =============================================================================
# test_look_dnf_collect.mojo -- the `dnf` collector of the maintenance look over a scripted `dnf`, asserted by equality.
# =============================================================================
#
# The port of the collector tests of crates/hostkeeper-daemon/src/maintenance_dnf_tests.rs (ten tests; the parser tests are
# test_look_dnf_parse.mojo). Files read, staged by the BUCK `test_data` of this file:
# `fixtures/maintenance/dnf/{security,check_update}.txt` from //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: the scripted `dnf` is a `KeyedToolRunner` answering the program `/usr/bin/dnf` by its arguments (the
# Rust `FakeLaunchctl` holds the program and the deadline); two tests assert the program, the argument lists and the deadline of
# each call, and the constants; the waits are recorded by `RecordedWaits`.
#
# Tests:
#   test_security_scope_reports_security_updates_and_kernels  -- the packages with an advisory, the two listings run with exactly
#       their arguments in order, no package without an advisory, none of hostkeeper's own, no installed version, a kernel needing
#       a reboot. Catches a non-security package reported, a missing exit_on_lock option, an own package reported.
#   test_all_scope_reports_every_update_but_our_own  -- nine labels in order, bash with security false; no hostkeeper. Catches a
#       package left out under all, an own package reported.
#   test_a_kernel_without_an_advisory_is_due_under_security  -- kernel-uek, no advisory, needs a reboot, not security. Catches a
#       kernel flavour that is not a kernel.
#   test_exit_zero_is_nothing_due_and_unknown_lines_are_added  -- exit 0 is no updates; unknown lines of both listings add up
#       (1, then 3). Catches an exit 0 read as a failure, a count of one listing only.
#   test_another_exit_of_check_update_fails  -- exit 1 fails with the code and the first error line. Catches an exit other than
#       0 and 100 taken for success.
#   test_a_failed_advisory_listing_fails_before_check_update  -- exit 100 of the advisory listing fails, `check-update` is not
#       run. Catches the exit 100 that only check-update may give accepted for the advisories.
#   test_a_listing_that_times_out_fails  -- each listing's deadline names its step. Catches a hung dnf read as no updates.
#   test_the_collector_is_named_dnf_and_runs_the_hosts_program  -- the name, the program, the deadline of the host's collector.
#       Catches a changed program or deadline.
#   test_a_held_lock_is_waited_for_by_each_listing  -- exit 200 once for each listing is waited for (two waits of 2 seconds) and
#       the section equals the one without the lock, four calls in order. Catches a lock that fails the look, or one waited for
#       by one listing only.
#   test_a_lock_held_past_the_bound_fails_the_look_naming_the_lock  -- the exact reason naming the wait and dnf's line, for each
#       listing; waits 2 and 1 of 3, `check-update` not run after the advisories failed. Catches an unbounded wait, a last
#       pause past the bound.
#   test_the_listings_run_with_their_programs_arguments_and_deadlines  -- both calls are `/usr/bin/dnf` with the exit_on_lock
#       option and 300 seconds; the option text and the exit code are the design's. Catches a listing that would wait for dnf's
#       own unbounded lock.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_maintenance.collect import Look, Section, linux_item
from hostkeeper_daemon_maintenance.collect_proto import new_host
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_dnf import (
    DNF,
    DNF_DEADLINE_SECS,
    DNF_KERNELS,
    Dnf,
    EXIT_ON_LOCK,
    LOCK_HELD,
    look_dnf_at_host,
)
from hostkeeper_daemon_maintenance.testing_look import describe_host, due_eq, due_section, dues_eq, host_eq, section_eq
from hostkeeper_daemon_maintenance.testing_tool import BoundedWaits, KeyedToolRunner, RecordedWaits, exited, success
from hostkeeper_daemon_maintenance.tool_runner import ToolCall, ToolFailure, ToolOutput
from hostkeeper_proto.agent_maintenance import DueItem, MaintenanceKind
from hostkeeper_steps._sys import read_text

comptime SECURITY_FILE = "fixtures/maintenance/dnf/security.txt"
comptime CHECK_FILE = "fixtures/maintenance/dnf/check_update.txt"
comptime WAIT_SECS: UInt64 = 300
comptime METADATA_LOCKED = "metadata already locked by 2413341\n  The application with PID 2413341 is: dnf\n"

comptime DnfOver = Dnf[KeyedToolRunner, RecordedWaits]


def _security_args() -> List[String]:
    var out: List[String] = ["--setopt=exit_on_lock=True", "updateinfo", "list", "--security", "-q"]
    return out^


def _check_args() -> List[String]:
    var out: List[String] = ["--setopt=exit_on_lock=True", "check-update", "-q"]
    return out^


# A `dnf` that lists `advisories` and, exiting `code`, `updates`; and the collector over it.
struct Rig(Movable):
    var fake: KeyedToolRunner
    var waits: RecordedWaits
    var dnf: DnfOver

    def __init__(out self, advisories: String, code: Int, updates: String):
        var fake = KeyedToolRunner()
        fake.always(DNF, _security_args(), success(advisories))
        fake.always(DNF, _check_args(), exited(code, updates, ""))
        var bounded = BoundedWaits(WAIT_SECS)
        self.waits = bounded.waits.copy()
        self.dnf = DnfOver(fake.copy(), bounded.lock.copy())
        self.fake = fake^


def _collect(dnf: DnfOver, scope: Int, own: List[String]) raises -> Section:
    return dnf.collect(Look(LinuxScope(scope), own.copy()))


def _failure(dnf: DnfOver, scope: Int) raises -> String:
    try:
        _ = _collect(dnf, scope, List[String]())
    except e:
        return String(e)
    raise Error("the collector succeeded, a failure was expected")


def _hostkeeper() -> List[String]:
    var own: List[String] = ["hostkeeper"]
    return own^


def _labels(section: Section) -> List[String]:
    var out = List[String]()
    for i in range(len(section.due)):
        out.append(section.due[i].label)
    return out^


def _has_calls(fake: KeyedToolRunner, expected: List[List[String]]) -> Bool:
    var calls = fake.calls()
    if len(calls) != len(expected):
        return False
    for i in range(len(calls)):
        if calls[i].program != DNF or calls[i].args != expected[i]:
            return False
    return True


def _held() -> ToolOutput:
    return exited(LOCK_HELD, "", METADATA_LOCKED)


# Proves that under the security scope the collector reports the packages with an advisory, runs the two listings with exactly
# their arguments in order, leaves out a package that is not a security update and hostkeeper's own, gives no installed version,
# and marks a kernel as needing a reboot.
#
# Catches a non-security package reported, a missing exit_on_lock option, and an own package reported.
def test_security_scope_reports_security_updates_and_kernels() raises:
    var rig = Rig(read_text(SECURITY_FILE), 100, read_text(CHECK_FILE))
    var section = _collect(rig.dnf, LinuxScope.SECURITY, _hostkeeper())
    var labels: List[String] = ["kernel", "kernel-core", "kernel-modules", "openssl", "openssl-libs"]
    assert_equal(_labels(section), labels)
    assert_true(due_eq(section.due[0], linux_item("kernel", "", "5.14.0-503.14.1.el9_5", True, True)))
    assert_equal(section.due[0].kind.number(), MaintenanceKind.MAINTENANCE_KIND_LINUX)
    assert_equal(section.due[0].from_, "")
    assert_true(section.due[0].needs_reboot)
    assert_true(section.due[0].security)
    assert_true(due_eq(section.due[2], linux_item("kernel-modules", "", "5.14.0-503.14.1.el9_5", True, False)))
    assert_true(due_eq(section.due[3], linux_item("openssl", "", "1:3.2.2-6.el9_5", True, False)))
    assert_equal(section.unparsed, UInt32(0))
    assert_true(host_eq(section.host, new_host()), describe_host(section.host))
    var expected: List[List[String]] = [_security_args(), _check_args()]
    assert_true(_has_calls(rig.fake, expected), "the calls of dnf")


# Proves that under the all scope every update is reported, a package without an advisory with `security` false, and hostkeeper's
# own package still never is.
#
# Catches a package left out under all, and an own package reported.
def test_all_scope_reports_every_update_but_our_own() raises:
    var rig = Rig(read_text(SECURITY_FILE), 100, read_text(CHECK_FILE))
    var section = _collect(rig.dnf, LinuxScope.ALL, _hostkeeper())
    var labels: List[String] = [
        "kernel",
        "kernel-core",
        "kernel-modules",
        "openssl",
        "openssl-libs",
        "bash",
        "python3-libs-with-a-rather-long-package-name",
        "tzdata",
        "grub2-tools",
    ]
    assert_equal(_labels(section), labels)
    assert_true(due_eq(section.due[5], linux_item("bash", "", "5.1.8-9.el9", False, False)))


# Proves a kernel package with no advisory is due under the security scope, with a reboot needed and `security` false.
#
# Catches a kernel flavour that is not taken for a kernel, and one that is reported as a security update.
def test_a_kernel_without_an_advisory_is_due_under_security() raises:
    var rig = Rig("", 100, "kernel-uek.x86_64 5.15.0-300.el9uek ol9_UEKR7\nbash.x86_64 5.1.8-9.el9 baseos\n")
    var section = _collect(rig.dnf, LinuxScope.SECURITY, List[String]())
    var expected: List[DueItem] = [linux_item("kernel-uek", "", "5.15.0-300.el9uek", False, True)]
    assert_true(dues_eq(section.due, expected))
    assert_true(section.due[0].needs_reboot)


# Proves exit code 0 of `check-update` is no updates, and the unknown lines of both listings are added up.
#
# Catches an exit 0 read as a failure, and a count that holds one listing only.
def test_exit_zero_is_nothing_due_and_unknown_lines_are_added() raises:
    var first = Rig("surprise\n", 0, "")
    var section = _collect(first.dnf, LinuxScope.ALL, List[String]())
    var expected = due_section(List[DueItem]())
    expected.unparsed = 1
    assert_true(section_eq(section, expected))
    var second = Rig("surprise\n", 100, "surprise\nsurprise\n")
    assert_equal(_collect(second.dnf, LinuxScope.ALL, List[String]()).unparsed, UInt32(3))


# Proves an exit code of `check-update` that is neither 0 nor 100 fails with its step, the code and the first line of its standard
# error.
#
# Catches an exit other than 0 and 100 taken for success.
def test_another_exit_of_check_update_fails() raises:
    var rig = Rig("", 0, "")
    rig.fake.always(
        DNF, _check_args(), exited(1, "", "Error: Failed to download metadata for repo 'baseos'\nmore\n")
    )
    assert_equal(
        _failure(rig.dnf, LinuxScope.ALL),
        "dnf check-update failed with exit code 1: Error: Failed to download metadata for repo 'baseos'",
    )


# Proves a failure of the advisory listing, including exit code 100 which only `check-update` may give, ends the collection before
# `check-update` runs.
#
# Catches the exit 100 that only check-update may give accepted for the advisories, and a check-update run after a failure.
def test_a_failed_advisory_listing_fails_before_check_update() raises:
    var rig = Rig("", 100, "")
    rig.fake.always(DNF, _security_args(), exited(100, "", ""))
    assert_equal(_failure(rig.dnf, LinuxScope.ALL), "dnf updateinfo list failed with exit code 100")
    var expected: List[List[String]] = [_security_args()]
    assert_true(_has_calls(rig.fake, expected), "only the advisory listing ran")


# Proves a listing that does not end by its deadline fails naming the step, for each listing.
#
# Catches a hung dnf read as no updates.
def test_a_listing_that_times_out_fails() raises:
    var rig = Rig("", 100, "")
    rig.fake.always_failure(DNF, _check_args(), ToolFailure.timed_out())
    assert_equal(_failure(rig.dnf, LinuxScope.ALL), "dnf check-update did not finish within its deadline")
    rig.fake.always_failure(DNF, _security_args(), ToolFailure.timed_out())
    assert_equal(_failure(rig.dnf, LinuxScope.ALL), "dnf updateinfo list did not finish within its deadline")


# Proves the collector is named `dnf`, which a failed look's reason starts with, and that the collector of the host is built over
# the program and deadline the design names.
#
# Catches a changed name, program or deadline.
def test_the_collector_is_named_dnf_and_runs_the_hosts_program() raises:
    assert_equal(look_dnf_at_host(WAIT_SECS).name(), "dnf")
    assert_equal(Rig("", 0, "").dnf.name(), "dnf")
    assert_equal(String(DNF), "/usr/bin/dnf")
    assert_equal(DNF_DEADLINE_SECS, UInt64(300))


# Proves each listing that finds dnf's lock held (exit 200) is run again every 2 seconds until the lock is free, and the look then
# reports what it would have without the lock: one wait for the advisories and one for the updates, and nothing else run.
#
# Catches a held lock that fails the look, and one waited for by one listing only.
def test_a_held_lock_is_waited_for_by_each_listing() raises:
    var rig = Rig(read_text(SECURITY_FILE), 100, read_text(CHECK_FILE))
    var unlocked = _collect(rig.dnf, LinuxScope.SECURITY, List[String]())
    var bounded = BoundedWaits(WAIT_SECS)
    var collector = DnfOver(rig.fake.copy(), bounded.lock.copy())
    rig.fake.then(DNF, _security_args(), _held())
    rig.fake.then(DNF, _check_args(), _held())
    var before = len(rig.fake.calls())
    var locked = _collect(collector, LinuxScope.SECURITY, List[String]())
    assert_true(section_eq(locked, unlocked))
    var expected_waits: List[UInt64] = [2, 2]
    assert_equal(bounded.waits.waits(), expected_waits)
    var calls = rig.fake.calls()
    var expected: List[List[String]] = [_security_args(), _security_args(), _check_args(), _check_args()]
    assert_equal(len(calls) - before, 4)
    for i in range(4):
        assert_true(calls[before + i].program == DNF and calls[before + i].args == expected[i], String(i))


# Proves a lock still held once the bound is waited fails the look with a reason that names the wait and dnf's own line about the
# lock, by exact equality, for each listing; the waits add up to the bound (2 and 1 of 3 seconds), and `check-update` is not run
# after the advisories failed.
#
# Catches an unbounded wait, and a last pause that overshoots the bound.
def test_a_lock_held_past_the_bound_fails_the_look_naming_the_lock() raises:
    var rig = Rig(read_text(SECURITY_FILE), 100, read_text(CHECK_FILE))
    rig.fake.always(DNF, _security_args(), _held())
    var bounded = BoundedWaits(3)
    var collector = DnfOver(rig.fake.copy(), bounded.lock.copy())
    assert_equal(
        _failure(collector, LinuxScope.ALL),
        "the package manager's lock was held for 3s of 3s: dnf updateinfo list failed with exit code 200: metadata already"
        " locked by 2413341",
    )
    var expected_waits: List[UInt64] = [2, 1]
    assert_equal(bounded.waits.waits(), expected_waits)
    var expected: List[List[String]] = [_security_args(), _security_args(), _security_args()]
    assert_true(_has_calls(rig.fake, expected), "three advisory listings and no check-update")

    var other = Rig(read_text(SECURITY_FILE), 100, read_text(CHECK_FILE))
    other.fake.always(DNF, _check_args(), _held())
    var short = BoundedWaits(1)
    var second = DnfOver(other.fake.copy(), short.lock.copy())
    assert_equal(
        _failure(second, LinuxScope.ALL),
        "the package manager's lock was held for 1s of 1s: dnf check-update failed with exit code 200: metadata already"
        " locked by 2413341",
    )
    var one_wait: List[UInt64] = [1]
    assert_equal(short.waits.waits(), one_wait)


# Proves both listings run as the design names them: `/usr/bin/dnf` with the `exit_on_lock` option first, each with a deadline of
# 300 seconds, and the option and the exit code a held lock gives are the design's.
#
# Catches a listing without the option, which would wait for dnf's own unbounded lock, or a changed deadline.
def test_the_listings_run_with_their_programs_arguments_and_deadlines() raises:
    var rig = Rig("", 0, "")
    _ = _collect(rig.dnf, LinuxScope.ALL, List[String]())
    var expected = List[ToolCall]()
    expected.append(ToolCall("/usr/bin/dnf", _security_args(), 300))
    expected.append(ToolCall("/usr/bin/dnf", _check_args(), 300))
    assert_true(rig.fake.calls() == expected, "the calls of dnf")
    assert_equal(String(EXIT_ON_LOCK), "--setopt=exit_on_lock=True")
    assert_equal(LOCK_HELD, 200)
    var kernels: List[String] = ["kernel", "kernel-core", "kernel-uek", "kernel-uek-core"]
    assert_equal(DNF_KERNELS(), kernels)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
