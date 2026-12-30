# =============================================================================
# test_look_apk.mojo -- the `apk` collector of the maintenance look: its parser over a fixture of an Alpine 3.20 host and over the
# lines it does not know, and the collector over a scripted `apk`, asserted by equality, with the wait for apk's database lock.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_apk_tests.rs (twelve tests). Files read, staged by the BUCK `test_data` of
# this file: `fixtures/maintenance/apk/{version,version_none}.txt` from //crates/hostkeeper-daemon:tests/fixtures/maintenance
# (version_none.txt has no final newline: the byte matters).
#
# Deviations from the Rust: the scripted `apk` is a `KeyedToolRunner` answering the program `/sbin/apk` by its arguments (the Rust
# `FakeLaunchctl` holds the program and the deadlines); one test is new (program, arguments and deadlines of the two calls); the
# waits are recorded by `RecordedWaits`; the reason of a failed refresh names a mirror without a host name.
#
# Tests:
#   test_fixture_gives_the_updates  -- seven updates with the installed and the new version and release; names with dashes and
#       an underscore kept; the header gives no row. Catches a name cut at its first dash, a version taken from the wrong side.
#   test_a_header_alone_is_nothing  -- the header alone and two blank lines give no update and no unknown line. Catches a header
#       counted as unknown.
#   test_lines_that_are_not_rows_are_counted  -- five lines counted (comparison not `<`, no release, no name, wrong width); the
#       one good row kept. Catches an equal-version row taken for an update.
#   test_security_scope_reports_only_kernels  -- only linux-lts under security, needing a reboot and not security; the refresh
#       runs before the listing with its exact arguments; hostkeeper's own package is not reported. Catches an update with no
#       security origin reported as security.
#   test_all_scope_reports_every_update_but_our_own  -- six labels in order, musl with its installed version; no hostkeeper.
#       Catches an own package reported, an installed version lost.
#   test_every_kernel_flavour_is_a_kernel_and_unknown_lines_are_counted  -- virt, edge, stable and rpi are kernels needing a
#       reboot, linux-lts-doc is not, the one unknown line is counted. Catches a flavour missed, a prefix match.
#   test_a_failed_refresh_fails_before_the_listing  -- code and first error line; the listing is not run. Catches a listing of a
#       stale index.
#   test_a_failed_or_timed_out_step_fails  -- a failed listing, a timed out listing and a timed out refresh each fail naming the
#       step. Catches a hung apk read as no updates.
#   test_the_collector_is_named_apk_and_runs_the_hosts_program  -- the name, the program, the two deadlines. Catches a changed
#       program or deadline.
#   test_a_held_database_lock_is_waited_for_and_the_look_goes_on  -- one held refresh then free: the section equals the unlocked
#       one, one wait of 2 seconds, calls refresh, refresh, listing. Catches a held lock that fails the look.
#   test_a_database_lock_held_past_the_bound_fails_the_look_naming_the_lock  -- the exact reason, waits 2 and 2 of 4, three
#       refreshes and no listing. Catches an unbounded wait.
#   test_a_listing_that_finds_the_lock_held_fails_at_once  -- the listing's own reason by exact equality, no wait, one refresh
#       and one listing. Catches a listing run through the lock wait.
#   test_a_lock_is_held_only_by_a_failed_run_that_says_so  -- `Unable to lock database` in a failed run, a signal; not a run
#       that exited 0 and not another failure; `ApkLockHeld.held` agrees. Catches a successful run judged held.
#   test_the_two_steps_run_with_their_programs_arguments_and_deadlines  -- `/sbin/apk update -q` for 600 seconds then `/sbin/apk
#       version -l <` for 300; the kernel flavours. Catches changed arguments, deadlines or kernel names.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.collect import Look, Section, linux_item
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_apk import (
    APK,
    APK_KERNELS,
    APK_LIST_DEADLINE_SECS,
    APK_REFRESH_DEADLINE_SECS,
    Apk,
    ApkListing,
    ApkLockHeld,
    ApkUpdate,
    look_apk_at_host,
    lock_held,
    parse_apk_version,
)
from hostkeeper_daemon_maintenance.testing_look import due_eq, due_section, section_eq
from hostkeeper_daemon_maintenance.testing_tool import BoundedWaits, KeyedToolRunner, RecordedWaits, exited, success
from hostkeeper_daemon_maintenance.tool_runner import ToolCall, ToolFailure
from hostkeeper_steps._sys import read_text

comptime FIXTURE_FILE = "fixtures/maintenance/apk/version.txt"
comptime EMPTY_FILE = "fixtures/maintenance/apk/version_none.txt"
comptime WAIT_SECS: UInt64 = 300

# What `apk update` (apk-tools 2.14) writes when another `apk` holds its database lock, as it exits 99.
comptime DATABASE_LOCKED = (
    "ERROR: Unable to lock database: temporary error (try again later)\n"
    "ERROR: Failed to open apk database: temporary error (try again later)\n"
)

comptime ApkOver = Apk[KeyedToolRunner, RecordedWaits]


def _refresh_args() -> List[String]:
    var out: List[String] = ["update", "-q"]
    return out^


def _version_args() -> List[String]:
    var out: List[String] = ["version", "-l", "<"]
    return out^


def _update(name: String, from_: String, to: String) -> ApkUpdate:
    return ApkUpdate(name, from_, to)


# An `apk` whose index refresh and version listing both succeed, the listing with `text`, and the collector over it.
struct Rig(Movable):
    var fake: KeyedToolRunner
    var waits: RecordedWaits
    var apk: ApkOver

    def __init__(out self, text: String):
        var fake = KeyedToolRunner()
        fake.always(APK, _refresh_args(), success(""))
        fake.always(APK, _version_args(), success(text))
        var bounded = BoundedWaits(WAIT_SECS)
        self.waits = bounded.waits.copy()
        self.apk = ApkOver(fake.copy(), bounded.lock.copy())
        self.fake = fake^


def _collect(apk: ApkOver, scope: Int) raises -> Section:
    var own: List[String] = ["hostkeeper"]
    return apk.collect(Look(LinuxScope(scope), own^))


def _failure(apk: ApkOver, scope: Int) raises -> String:
    try:
        _ = _collect(apk, scope)
    except e:
        return String(e)
    raise Error("the collector succeeded, a failure was expected")


def _labels(section: Section) -> List[String]:
    var out = List[String]()
    for i in range(len(section.due)):
        out.append(section.due[i].label)
    return out^


def _calls_are(fake: KeyedToolRunner, expected: List[List[String]]) -> Bool:
    var calls = fake.calls()
    if len(calls) != len(expected):
        return False
    for i in range(len(calls)):
        if calls[i].program != APK or calls[i].args != expected[i]:
            return False
    return True


# Proves the fixture gives each package's name, its installed version and release, and the version it would be updated to; a
# package name that has dashes and an underscore keeps them, and the header gives no row.
#
# Catches a name cut at its first dash, and a version taken from the wrong side of the comparison.
def test_fixture_gives_the_updates() raises:
    var updates = List[ApkUpdate]()
    updates.append(_update("busybox", "1.36.1-r29", "1.36.1-r31"))
    updates.append(_update("musl", "1.2.5-r0", "1.2.5-r1"))
    updates.append(_update("ssl_client", "1.36.1-r29", "1.36.1-r31"))
    updates.append(_update("linux-lts", "6.6.54-r0", "6.6.58-r0"))
    updates.append(_update("openssl", "3.3.2-r0", "3.3.2-r1"))
    updates.append(_update("hostkeeper", "1.8.0-r0", "1.9.0-r0"))
    updates.append(_update("libcrypto3", "3.3.2-r0", "3.3.2-r1"))
    assert_equal(parse_apk_version(read_text(FIXTURE_FILE)), ApkListing(updates^, 0))


# Proves a listing with only the header, or nothing, is no updates and no unknown lines.
#
# Catches a header counted as an unknown line.
def test_a_header_alone_is_nothing() raises:
    assert_equal(parse_apk_version(read_text(EMPTY_FILE)), ApkListing(List[ApkUpdate](), 0))
    assert_equal(parse_apk_version("\n\n"), ApkListing(List[ApkUpdate](), 0))


# Proves a line that is not a row is counted: a row whose comparison is not `<`, one with a package string that has no release or
# no name, and one of the wrong width.
#
# Catches an equal-version row taken for an update, and a row of the wrong width accepted.
def test_lines_that_are_not_rows_are_counted() raises:
    var text = String(
        "Installed:                                  Available:\n"
        "musl-1.2.5-r0 = 1.2.5-r0\n"
        "nodashes < 1.0-r1\n"
        "onlyone-r1 < 2\n"
        "-1.0-r1 < 1.0-r2\n"
        "busybox-1.36.1-r29 < 1.36.1-r31 extra\n"
        "curl-8.9.1-r2 < 8.10.1-r0\n"
    )
    var updates = List[ApkUpdate]()
    updates.append(_update("curl", "8.9.1-r2", "8.10.1-r0"))
    assert_equal(parse_apk_version(text), ApkListing(updates^, 5))


# Proves that under the security scope only a kernel is due on Alpine (which has no security origin), with a reboot needed and
# `security` false; the refresh runs first with exactly its arguments, and hostkeeper's own package is not reported.
#
# Catches an update with no security origin reported as security, and a listing run before the refresh.
def test_security_scope_reports_only_kernels() raises:
    var rig = Rig(read_text(FIXTURE_FILE))
    var section = _collect(rig.apk, LinuxScope.SECURITY)
    var expected = due_section([linux_item("linux-lts", "6.6.54-r0", "6.6.58-r0", False, True)])
    assert_true(section_eq(section, expected))
    assert_true(section.due[0].needs_reboot)
    assert_false(section.due[0].security)
    var calls: List[List[String]] = [_refresh_args(), _version_args()]
    assert_true(_calls_are(rig.fake, calls), "the calls of apk")


# Proves that under the all scope every update is reported with the installed version, except hostkeeper's own package.
#
# Catches an own package reported, and an installed version lost.
def test_all_scope_reports_every_update_but_our_own() raises:
    var rig = Rig(read_text(FIXTURE_FILE))
    var section = _collect(rig.apk, LinuxScope.ALL)
    var labels: List[String] = ["busybox", "musl", "ssl_client", "linux-lts", "openssl", "libcrypto3"]
    assert_equal(_labels(section), labels)
    assert_true(due_eq(section.due[1], linux_item("musl", "1.2.5-r0", "1.2.5-r1", False, False)))


# Proves every kernel flavour of Alpine is a kernel, and the unknown lines are counted in the section.
#
# Catches a flavour missed, and a kernel taken by prefix (linux-lts-doc is none).
def test_every_kernel_flavour_is_a_kernel_and_unknown_lines_are_counted() raises:
    var text = String(
        "linux-virt-6.6.54-r0 < 6.6.58-r0\n"
        "linux-edge-6.11.1-r0 < 6.11.5-r0\n"
        "linux-stable-6.11.1-r0 < 6.11.5-r0\n"
        "linux-rpi-6.6.54-r0 < 6.6.58-r0\n"
        "linux-lts-doc-6.6.54-r0 < 6.6.58-r0\n"
        "garbage\n"
    )
    var rig = Rig(text)
    var section = _collect(rig.apk, LinuxScope.SECURITY)
    var labels: List[String] = ["linux-virt", "linux-edge", "linux-stable", "linux-rpi"]
    assert_equal(_labels(section), labels)
    for i in range(len(section.due)):
        assert_true(section.due[i].needs_reboot, section.due[i].label)
    assert_equal(section.unparsed, UInt32(1))


# Proves a failed index refresh fails the collection with its step, code and the first line of its standard error, before the
# listing runs.
#
# Catches a listing of a stale index.
def test_a_failed_refresh_fails_before_the_listing() raises:
    var rig = Rig(read_text(FIXTURE_FILE))
    rig.fake.always(
        APK, _refresh_args(), exited(99, "", "ERROR: https://mirror.example/alpine/v3.20/main: temporary error\n")
    )
    assert_equal(
        _failure(rig.apk, LinuxScope.ALL),
        "apk update failed with exit code 99: ERROR: https://mirror.example/alpine/v3.20/main: temporary error",
    )
    var calls: List[List[String]] = [_refresh_args()]
    assert_true(_calls_are(rig.fake, calls), "only the refresh ran")


# Proves a failed listing, and a listing or refresh that does not end by its deadline, fail naming the step.
#
# Catches a hung apk read as no updates.
def test_a_failed_or_timed_out_step_fails() raises:
    var rig = Rig(read_text(FIXTURE_FILE))
    rig.fake.always(APK, _version_args(), exited(1, "", ""))
    assert_equal(_failure(rig.apk, LinuxScope.ALL), "apk version failed with exit code 1")
    rig.fake.always_failure(APK, _version_args(), ToolFailure.timed_out())
    assert_equal(_failure(rig.apk, LinuxScope.ALL), "apk version did not finish within its deadline")
    rig.fake.always_failure(APK, _refresh_args(), ToolFailure.timed_out())
    assert_equal(_failure(rig.apk, LinuxScope.ALL), "apk update did not finish within its deadline")


# Proves the collector is named `apk`, which a failed look's reason starts with, and that the collector of the host is built over
# the program and the deadlines the design names.
#
# Catches a changed name, program or deadline.
def test_the_collector_is_named_apk_and_runs_the_hosts_program() raises:
    assert_equal(look_apk_at_host(WAIT_SECS).name(), "apk")
    assert_equal(Rig("").apk.name(), "apk")
    assert_equal(String(APK), "/sbin/apk")
    assert_equal(APK_REFRESH_DEADLINE_SECS, UInt64(600))
    assert_equal(APK_LIST_DEADLINE_SECS, UInt64(300))


# Proves an `apk update` that finds the database lock held is run again every 2 seconds until the lock is free, and the look then
# lists the updates as it would have without the lock.
#
# Catches a held lock that fails the look.
def test_a_held_database_lock_is_waited_for_and_the_look_goes_on() raises:
    var plain = Rig(read_text(FIXTURE_FILE))
    var unlocked = _collect(plain.apk, LinuxScope.ALL)
    var rig = Rig(read_text(FIXTURE_FILE))
    rig.fake.then(APK, _refresh_args(), exited(99, "", DATABASE_LOCKED))
    var bounded = BoundedWaits(WAIT_SECS)
    var collector = ApkOver(rig.fake.copy(), bounded.lock.copy())
    assert_true(section_eq(_collect(collector, LinuxScope.ALL), unlocked))
    var expected_waits: List[UInt64] = [2]
    assert_equal(bounded.waits.waits(), expected_waits)
    var calls: List[List[String]] = [_refresh_args(), _refresh_args(), _version_args()]
    assert_true(_calls_are(rig.fake, calls), "the calls of apk")


# Proves a database lock still held once the bound is waited fails the look with a reason that names the wait and apk's line about
# the lock, by exact equality, and nothing is listed.
#
# Catches an unbounded wait, and a listing run after the refresh failed.
def test_a_database_lock_held_past_the_bound_fails_the_look_naming_the_lock() raises:
    var rig = Rig(read_text(FIXTURE_FILE))
    rig.fake.always(APK, _refresh_args(), exited(99, "", DATABASE_LOCKED))
    var bounded = BoundedWaits(4)
    var collector = ApkOver(rig.fake.copy(), bounded.lock.copy())
    assert_equal(
        _failure(collector, LinuxScope.ALL),
        "the package manager's lock was held for 4s of 4s: apk update failed with exit code 99: ERROR: Unable to lock database:"
        " temporary error (try again later)",
    )
    var expected_waits: List[UInt64] = [2, 2]
    assert_equal(bounded.waits.waits(), expected_waits)
    var calls: List[List[String]] = [_refresh_args(), _refresh_args(), _refresh_args()]
    assert_true(_calls_are(rig.fake, calls), "three refreshes and no listing")


# Proves the listing takes no lock and is not waited for: an `apk version` that says the database lock is held fails the look at
# once with its own step's reason, by exact equality, and nothing is waited.
#
# Catches a listing run through the lock wait, which holds a failed look for the bound and names the lock in its reason.
def test_a_listing_that_finds_the_lock_held_fails_at_once() raises:
    var rig = Rig(read_text(FIXTURE_FILE))
    rig.fake.then(APK, _version_args(), exited(99, "", DATABASE_LOCKED))
    var bounded = BoundedWaits(4)
    var collector = ApkOver(rig.fake.copy(), bounded.lock.copy())
    assert_equal(
        _failure(collector, LinuxScope.ALL),
        "apk version failed with exit code 99: ERROR: Unable to lock database: temporary error (try again later)",
    )
    assert_equal(len(bounded.waits.waits()), 0)
    var calls: List[List[String]] = [_refresh_args(), _version_args()]
    assert_true(_calls_are(rig.fake, calls), "one refresh and one listing")


# Proves a held lock is a run that did not exit 0 and says `Unable to lock database`; another failure, or those words in a run that
# exited 0, is not.
#
# Catches a successful run judged held, and a failure that does not say so judged held.
def test_a_lock_is_held_only_by_a_failed_run_that_says_so() raises:
    assert_true(lock_held(Optional[Int](99), DATABASE_LOCKED))
    assert_true(lock_held(Optional[Int](), DATABASE_LOCKED))
    assert_false(lock_held(Optional[Int](0), DATABASE_LOCKED))
    assert_false(lock_held(Optional[Int](1), "ERROR: unable to select packages"))
    assert_true(ApkLockHeld.held(Optional[Int](99), DATABASE_LOCKED))
    assert_false(ApkLockHeld.held(Optional[Int](0), DATABASE_LOCKED))


# Proves the two steps run as the design names them: `/sbin/apk update -q` for 600 seconds, then `/sbin/apk version -l <` for
# 300, and the kernel flavours are the five of Alpine.
#
# Catches changed arguments or deadlines, and a changed kernel name.
def test_the_two_steps_run_with_their_programs_arguments_and_deadlines() raises:
    var rig = Rig("")
    _ = _collect(rig.apk, LinuxScope.ALL)
    var expected = List[ToolCall]()
    expected.append(ToolCall("/sbin/apk", _refresh_args(), 600))
    expected.append(ToolCall("/sbin/apk", _version_args(), 300))
    assert_true(rig.fake.calls() == expected, "the calls of apk")
    var kernels: List[String] = ["linux-lts", "linux-virt", "linux-edge", "linux-stable", "linux-rpi"]
    assert_equal(APK_KERNELS(), kernels)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
