# =============================================================================
# test_stage_apt.mojo -- apt's part of the stage, over the fake host and the Ubuntu 24.04 simulation the maintenance look's tests use: each run's
# program, way, arguments and deadline, the directory measured, the waits and the outcome.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/linux/apt_tests.rs, all fourteen of its tests. The simulation fixtures are read from
# the test's `test_data` (fixtures/maintenance/apt/ubuntu_2404.txt and nothing_to_do.txt). Nothing sleeps: the lock wait is the fake's recorded wait.
#
# - test_security_scope_downloads_the_security_updates_and_kernels: with room for exactly twice the download, the scope security refreshes, simulates,
#   sizes the security updates and kernels and downloads them alone, every run with exactly its arguments, way and deadline, the archives measured.
#   Catches an install in place of a download, a non-security update or hostkeeper's own package downloaded, the confold option lost, or a free-space
#   check that wants more than twice.
# - test_all_scope_downloads_every_update_but_hostkeepers_own: the scope all downloads every update the simulation lists but hostkeeper, which no
#   argument names. Catches hostkeeper's own package moved by a maintenance download, or all read as security.
# - test_short_space_defers_and_runs_no_download: one byte short of twice the download defers free_space_short naming the directory, the free bytes,
#   the download and what it needs, and runs no download. Catches a stage that downloads onto a disk it would fill.
# - test_a_failed_download_defers: a failed download defers stage_download_failed with the step, the exit code and apt's first error line. Catches a
#   failed download taken as staged, or read as a failure that halts the host.
# - test_a_held_lock_is_waited_for_through_the_waiter: a lock held at the refresh twice and at the download once is waited for through the waiter,
#   2 seconds a try, and the stage then succeeds, each run tried again with the same arguments. Catches a held lock read as a failure.
# - test_a_lock_held_past_the_bound_defers_busy: a lock held through a bound of 3 seconds (a wait of 2, then the 1 left) defers package_manager_busy
#   naming the seconds and the step, and nothing after the refresh runs. Catches a wait past the bound, or one that never ends.
# - test_nothing_due_downloads_nothing: with nothing due the stage ends after the simulation, sizing, measuring and downloading nothing. Catches an
#   empty install --only-upgrade.
# - test_archives_already_downloaded_download_nothing: when --print-uris lists no archive the stage succeeds and runs no download. Catches a stage
#   that measures or downloads for 0 bytes.
# - test_a_print_uris_line_it_does_not_know_defers: a --print-uris line that is not an archive defers stage_listing_failed and nothing is made.
#   Catches an estimate that passes over what it cannot read and so comes out too small.
# - test_a_failed_refresh_defers_with_its_first_error_line: a refresh that fails for another reason than the lock defers stage_listing_failed at once
#   with apt's first error line, and is not tried again. Catches every apt failure taken as a held lock and waited for.
# - test_a_failed_simulation_defers: a simulation that fails defers stage_listing_failed with its exit code. Catches a failed simulation read as
#   nothing due, which stages nothing and says so.
# - test_a_package_named_twice_is_downloaded_once: an Inst line repeated is given to apt once. Catches a package named twice on apt's command line.
# - test_busy_is_a_failed_run_that_names_the_lock: apt's lock is held only for a run that did not exit 0 and says so in one of apt's or dpkg's forms.
#   Catches a successful run that mentions a lock tried again, or any failure taken as busy.
# - test_download_bytes_sums_the_archive_sizes: the bytes are the sum of each --print-uris line's size, blank lines passed over; a line without the
#   quoted URI, without a size, with a size that is not a number, and a sum past u64 give none. Catches a size read from the wrong field or an
#   unreadable line counted as 0.
# =============================================================================

from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install._text import lines
from hostkeeper_proto.agent_maintenance import LinuxScope as WireScope
from hostkeeper_daemon_maintenance.collect import Look
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.stage_apt import ARCHIVES, download_bytes, due_packages
from hostkeeper_daemon_maintenance.stage_calls import Busy, REASON_BUSY, REASON_DOWNLOAD_FAILED, REASON_LISTING_FAILED, REASON_SPACE_SHORT
from hostkeeper_daemon_maintenance.testing_stage import (
    Answer,
    Call,
    FakeHost,
    Way,
    assert_deferred,
    assert_no_size,
    assert_size,
    assert_staged,
    host_with,
    joined,
    joined_calls,
    joined_lists,
    numbers,
    outcome_of,
    params,
)
from hostkeeper_daemon_maintenance.testing_tool import args

comptime APT: String = "/usr/bin/apt-get"
comptime LOCKED: String = "E: Could not get lock /var/lib/apt/lists/lock. It is held by process 4242 (apt-get)"
comptime URIS: String = (
    "'http://archive.ubuntu.com/ubuntu/pool/main/g/glibc/libc6_2.39-0ubuntu8.3_amd64.deb' libc6_2.39-0ubuntu8.3_amd64.deb 3000 SHA512:9f2c\n"
    "'http://archive.ubuntu.com/ubuntu/pool/main/o/openssl/openssl_3.0.13-0ubuntu3.4_amd64.deb' openssl_3.0.13-0ubuntu3.4_amd64.deb 4000 SHA512:41ab\n"
)


def _ubuntu() raises -> String:
    return Path("fixtures/maintenance/apt/ubuntu_2404.txt").read_text()


def _nothing() raises -> String:
    return Path("fixtures/maintenance/apt/nothing_to_do.txt").read_text()


def _security() -> List[String]:
    """The packages of the Ubuntu simulation the scope security makes due: its installed security updates and its kernel meta-package."""
    return args("libc6", "libc-bin", "openssl", "linux-generic")


def _all() -> List[String]:
    """The packages the scope all makes due: every one but hostkeeper."""
    return args(
        "libc6",
        "libc-bin",
        "openssl",
        "linux-image-6.8.0-45-generic",
        "linux-modules-6.8.0-45-generic",
        "linux-generic",
        "vim-tiny",
    )


def _update() -> List[String]:
    return args("update", "-qq")


def _simulate() -> List[String]:
    return args("--simulate", "-qq", "dist-upgrade")


def _print_uris(packages: List[String]) -> List[String]:
    var out = args("--print-uris", "-qq", "install", "--only-upgrade")
    out.extend(packages.copy())
    return out^


def _download(packages: List[String]) -> List[String]:
    var out = args("--download-only", "-y", "-qq", "-o", "Dpkg::Options::=--force-confold", "install", "--only-upgrade")
    out.extend(packages.copy())
    return out^


def _call(way: Way, arguments: List[String], secs: UInt64) -> Call:
    return Call(APT, way, arguments.copy(), secs)


def _apt_host(simulation: String, packages: List[String]) raises -> FakeHost:
    """A fake host whose apt-get refreshes, simulates `simulation`, lists URIS for `packages` and downloads them."""
    var fake = FakeHost()
    fake.always(_update(), Answer.ran(0, "", ""))
    fake.always(_simulate(), Answer.ran(0, simulation, ""))
    fake.always(_print_uris(packages), Answer.ran(0, URIS, ""))
    fake.always(_download(packages), Answer.ran(0, "", ""))
    return fake^


def _security_scope() -> WireScope:
    return WireScope(WireScope.LINUX_SCOPE_SECURITY)


def test_security_scope_downloads_the_security_updates_and_kernels() raises:
    var root = host_with("stage-apt-security", APT)
    var fake = _apt_host(_ubuntu(), _security())
    fake.free(14_000)
    assert_staged(outcome_of(fake, root, 300, params(_security_scope())))
    var expected = List[Call]()
    expected.append(_call(Way.command(), _update(), 600))
    expected.append(_call(Way.listing(), _simulate(), 600))
    expected.append(_call(Way.listing(), _print_uris(_security()), 600))
    expected.append(_call(Way.command(), _download(_security()), 3600))
    assert_equal(joined_calls(fake.calls()), joined_calls(expected))
    assert_equal(joined(fake.made()), ARCHIVES)
    assert_equal(joined(fake.measured()), "/var/cache/apt/archives")
    assert_equal(len(fake.waits()), 0)


def test_all_scope_downloads_every_update_but_hostkeepers_own() raises:
    var root = host_with("stage-apt-all", APT)
    var fake = _apt_host(_ubuntu(), _all())
    assert_staged(outcome_of(fake, root, 300, params(WireScope(WireScope.LINUX_SCOPE_ALL))))
    var expected = List[List[String]]()
    expected.append(_update())
    expected.append(_simulate())
    expected.append(_print_uris(_all()))
    expected.append(_download(_all()))
    assert_equal(joined_lists(fake.arg_lists()), joined_lists(expected))
    var lists = fake.arg_lists()
    for i in range(len(lists)):
        assert_false("hostkeeper" in joined(lists[i]), joined(lists[i]))


def test_short_space_defers_and_runs_no_download() raises:
    var root = host_with("stage-apt-short", APT)
    var fake = _apt_host(_ubuntu(), _security())
    fake.free(13_999)
    var outcome = outcome_of(fake, root, 300, params(_security_scope()))
    assert_deferred(
        outcome,
        REASON_SPACE_SHORT,
        "/var/cache/apt/archives has 13999 bytes free; the download of 7000 bytes needs 14000",
    )
    var expected = List[List[String]]()
    expected.append(_update())
    expected.append(_simulate())
    expected.append(_print_uris(_security()))
    assert_equal(joined_lists(fake.arg_lists()), joined_lists(expected))


def test_a_failed_download_defers() raises:
    var root = host_with("stage-apt-fail", APT)
    var fake = _apt_host(_ubuntu(), _security())
    fake.always(
        _download(_security()),
        Answer.ran(
            100,
            "",
            "E: Failed to fetch http://archive.ubuntu.com/x.deb  404  Not Found\nE: Some files failed to download\n",
        ),
    )
    var outcome = outcome_of(fake, root, 300, params(_security_scope()))
    assert_deferred(
        outcome,
        REASON_DOWNLOAD_FAILED,
        "apt-get --download-only failed with exit code 100: E: Failed to fetch http://archive.ubuntu.com/x.deb  404  Not Found",
    )


def test_a_held_lock_is_waited_for_through_the_waiter() raises:
    var root = host_with("stage-apt-lock", APT)
    var fake = _apt_host(_ubuntu(), _security())
    fake.then(_update(), Answer.ran(100, "", LOCKED))
    fake.then(_update(), Answer.ran(100, "", LOCKED))
    fake.then(_download(_security()), Answer.ran(100, "", LOCKED))
    assert_staged(outcome_of(fake, root, 300, params(_security_scope())))
    assert_equal(numbers(fake.waits()), "2,2,2")
    var expected = List[List[String]]()
    expected.append(_update())
    expected.append(_update())
    expected.append(_update())
    expected.append(_simulate())
    expected.append(_print_uris(_security()))
    expected.append(_download(_security()))
    expected.append(_download(_security()))
    assert_equal(joined_lists(fake.arg_lists()), joined_lists(expected))


def test_a_lock_held_past_the_bound_defers_busy() raises:
    var root = host_with("stage-apt-busy", APT)
    var fake = _apt_host(_ubuntu(), _security())
    fake.always(_update(), Answer.ran(100, "", LOCKED))
    var outcome = outcome_of(fake, root, 3, params(_security_scope()))
    assert_deferred(outcome, REASON_BUSY, "the package manager's lock was held for 3s of 3s (apt-get update)")
    assert_equal(numbers(fake.waits()), "2,1")
    var expected = List[List[String]]()
    expected.append(_update())
    expected.append(_update())
    expected.append(_update())
    assert_equal(joined_lists(fake.arg_lists()), joined_lists(expected))


def test_nothing_due_downloads_nothing() raises:
    var root = host_with("stage-apt-nothing", APT)
    var fake = _apt_host(_nothing(), List[String]())
    assert_staged(outcome_of(fake, root, 300, params(_security_scope())))
    var expected = List[List[String]]()
    expected.append(_update())
    expected.append(_simulate())
    assert_equal(joined_lists(fake.arg_lists()), joined_lists(expected))
    assert_equal(len(fake.made()), 0)


def test_archives_already_downloaded_download_nothing() raises:
    var root = host_with("stage-apt-cached", APT)
    var fake = _apt_host(_ubuntu(), _security())
    fake.always(_print_uris(_security()), Answer.ran(0, "\n", ""))
    assert_staged(outcome_of(fake, root, 300, params(_security_scope())))
    var expected = List[List[String]]()
    expected.append(_update())
    expected.append(_simulate())
    expected.append(_print_uris(_security()))
    assert_equal(joined_lists(fake.arg_lists()), joined_lists(expected))
    assert_equal(len(fake.measured()), 0)


def test_a_print_uris_line_it_does_not_know_defers() raises:
    var root = host_with("stage-apt-unknown", APT)
    var fake = _apt_host(_ubuntu(), _security())
    fake.always(_print_uris(_security()), Answer.ran(0, "W: something else\n", ""))
    var outcome = outcome_of(fake, root, 300, params(_security_scope()))
    assert_deferred(outcome, REASON_LISTING_FAILED, "apt-get --print-uris wrote a line that is not an archive")
    assert_equal(len(fake.made()), 0)


def test_a_failed_refresh_defers_with_its_first_error_line() raises:
    var root = host_with("stage-apt-refresh", APT)
    var fake = _apt_host(_ubuntu(), _security())
    fake.always(
        _update(),
        Answer.ran(100, "", "E: The repository 'http://archive.example.com noble Release' is not signed.\n"),
    )
    var outcome = outcome_of(fake, root, 300, params(_security_scope()))
    assert_deferred(
        outcome,
        REASON_LISTING_FAILED,
        "apt-get update failed with exit code 100: E: The repository 'http://archive.example.com noble Release' is not signed.",
    )
    assert_equal(joined_lists(fake.arg_lists()), joined(_update()))
    assert_equal(len(fake.waits()), 0)


def test_a_failed_simulation_defers() raises:
    var root = host_with("stage-apt-simulation", APT)
    var fake = _apt_host(_ubuntu(), _security())
    fake.always(_simulate(), Answer.ran(100, "", "E: Broken packages\n"))
    var outcome = outcome_of(fake, root, 300, params(_security_scope()))
    assert_deferred(outcome, REASON_LISTING_FAILED, "apt-get dist-upgrade simulation failed with exit code 100")


def test_a_package_named_twice_is_downloaded_once() raises:
    var look = Look(LinuxScope(LinuxScope.ALL), args("hostkeeper"))
    var line = "Inst vim-tiny [2:9.1-1ubuntu7.2] (2:9.1-1ubuntu7.3 Ubuntu:24.04/noble-updates [amd64])"
    var due = due_packages(line + "\n" + line + "\n", look)
    assert_equal(joined(due), "vim-tiny")
    assert_equal(len(due), 1)


def test_busy_is_a_failed_run_that_names_the_lock() raises:
    var busy = Busy.apt()
    assert_true(busy.held(Optional[Int](100), LOCKED))
    assert_true(busy.held(Optional[Int](2), "dpkg: error: dpkg frontend lock was locked by another process with pid 7"))
    assert_true(busy.held(Optional[Int](), "E: Could not get lock /var/cache/apt/archives/lock"))
    assert_false(busy.held(Optional[Int](0), LOCKED))
    assert_false(busy.held(Optional[Int](100), "E: Unable to locate package x"))


def test_download_bytes_sums_the_archive_sizes() raises:
    assert_size(download_bytes(lines(URIS)), 7000, "the two archives")
    assert_size(download_bytes(lines("\n  \n")), 0, "blank lines")
    assert_no_size(download_bytes(lines("http://archive.example.com/a.deb a.deb 10 SHA512:1")), "no quoted uri")
    assert_no_size(download_bytes(lines("'http://archive.example.com/a.deb' a.deb")), "no size")
    assert_no_size(download_bytes(lines("'http://archive.example.com/a.deb' a.deb ten SHA512:1")), "a size that is not a number")
    assert_no_size(download_bytes(lines("'http://archive.example.com/a.deb a.deb 10")), "an unclosed quote")
    var past = "'u' a.deb " + String(UInt64.MAX) + " h\n'u' b.deb 1 h"
    assert_no_size(download_bytes(lines(past)), "a sum past u64")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
