# =============================================================================
# test_stage_dnf.mojo -- dnf's part of the stage, over the fake host and what dnf 4's `upgrade --assumeno` writes: each run's program, way,
# arguments and deadline, the directory measured, the waits and the outcome.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/linux/dnf_tests.rs, all eleven of its tests. Nothing sleeps: the lock wait is the
# fake's recorded wait.
#
# - test_security_scope_downloads_with_security_and_the_own_packages_excluded: with room for exactly twice the download, the scope security estimates
#   and then downloads alone with --security, the lock option and an --exclude for each of hostkeeper's own packages, every run with exactly its
#   arguments, way and deadline, the download landing in dnf's cache, which is made and measured. Catches an upgrade without --downloadonly,
#   hostkeeper's own packages left in the transaction, or a dnf left to wait for its lock with no bound.
# - test_all_scope_downloads_every_update_but_hostkeepers_own: the scope all runs both without --security, the own packages still excluded. Catches
#   all read as security, or the exclusion tied to the scope.
# - test_short_space_defers_and_runs_no_download: one byte short of twice the download defers free_space_short and runs no download. Catches a
#   download onto a disk it would fill.
# - test_a_failed_download_defers: a failed download defers stage_download_failed with dnf's first error line. Catches a failed download taken as staged.
# - test_a_held_lock_is_waited_for_through_the_waiter: dnf's lock held at the estimate (exit 200, twice) and at the download (once) is waited for
#   through the waiter and the stage then succeeds. Catches exit 200 read as a failure, or a wait made by sleeping.
# - test_a_lock_held_past_the_bound_defers_busy: a lock held through the whole bound defers package_manager_busy. Catches a wait past the bound.
# - test_nothing_to_upgrade_downloads_nothing: nothing to upgrade (exit 0, no total) succeeds, measuring and downloading nothing. Catches "Nothing
#   to do." read as a failure.
# - test_everything_downloaded_downloads_nothing: a total of 0 succeeds with no download. Catches a download run for nothing.
# - test_an_estimate_it_cannot_read_defers: an estimate that exits 1 without a total, one that exits another code, and a total it cannot read each
#   defer stage_listing_failed and nothing is downloaded. Catches a failed resolve read as nothing to do, or an unreadable total read as 0.
# - test_parse_size_reads_dnfs_sizes: dnf's sizes are read as it prints them, powers of 1024, rounded up to a byte; any other unit or number is
#   refused. Catches a unit read as a power of 1000, a fraction dropped, or a size it cannot read taken as some number.
# - test_busy_is_exit_200: dnf's lock is held for exit 200 alone, whatever was written. Catches a failed resolve (exit 1) waited for as a held lock.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import LinuxScope as WireScope
from hostkeeper_daemon_maintenance.look_dnf import LOCK_HELD
from hostkeeper_daemon_maintenance.stage_calls import Busy, REASON_BUSY, REASON_DOWNLOAD_FAILED, REASON_LISTING_FAILED, REASON_SPACE_SHORT
from hostkeeper_daemon_maintenance.stage_dnf import CACHE, parse_size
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

comptime DNF: String = "/usr/bin/dnf"
comptime ESTIMATE: String = (
    "Dependencies resolved.\n"
    "================================================================================\n"
    " Package           Arch       Version                Repository           Size\n"
    "================================================================================\n"
    "Upgrading:\n"
    " openssl           x86_64     1:3.2.2-6.el9_5        baseos              1.4 M\n"
    " openssl-libs      x86_64     1:3.2.2-6.el9_5        baseos              2.2 M\n"
    "\n"
    "Transaction Summary\n"
    "================================================================================\n"
    "Upgrade  2 Packages\n"
    "\n"
    "Total download size: 3.6 M\n"
    "Operation aborted.\n"
)
"""What `dnf upgrade --assumeno` writes for two packages, 3.6 MiB to download (3774874 bytes, rounded up), before it answers no."""
comptime NOTHING: String = "Dependencies resolved.\nNothing to do.\nComplete!\n"
"""What it writes with nothing to upgrade, exit 0."""


def _security_options() -> List[String]:
    """The options of both runs under security, hostkeeper's own packages excluded by name."""
    return args("--setopt=exit_on_lock=True", "--security", "--exclude=hostkeeper", "--exclude=nginx")


def _all_options() -> List[String]:
    return args("--setopt=exit_on_lock=True", "--exclude=hostkeeper", "--exclude=nginx")


def _estimate(options: List[String]) -> List[String]:
    var out = args("upgrade", "--assumeno")
    out.extend(options.copy())
    return out^


def _download(options: List[String]) -> List[String]:
    var out = args("upgrade", "--downloadonly", "-y", "-q")
    out.extend(options.copy())
    return out^


def _call(way: Way, arguments: List[String], secs: UInt64) -> Call:
    return Call(DNF, way, arguments.copy(), secs)


def _dnf_host(options: List[String]) raises -> FakeHost:
    """A fake host whose dnf estimates ESTIMATE (exit 1, as --assumeno exits) and downloads, both with `options`."""
    var fake = FakeHost()
    fake.always(_estimate(options), Answer.ran(1, ESTIMATE, ""))
    fake.always(_download(options), Answer.ran(0, "", ""))
    return fake^


def _security() -> WireScope:
    return WireScope(WireScope.LINUX_SCOPE_SECURITY)


def test_security_scope_downloads_with_security_and_the_own_packages_excluded() raises:
    var root = host_with("stage-dnf-security", DNF)
    var fake = _dnf_host(_security_options())
    fake.free(7_549_748)
    assert_staged(outcome_of(fake, root, 300, params(_security())))
    var expected = List[Call]()
    expected.append(_call(Way.listing(), _estimate(_security_options()), 600))
    expected.append(_call(Way.command(), _download(_security_options()), 3600))
    assert_equal(joined_calls(fake.calls()), joined_calls(expected))
    assert_equal(joined(fake.made()), CACHE)
    assert_equal(joined(fake.measured()), "/var/cache/dnf")
    assert_equal(len(fake.waits()), 0)


def test_all_scope_downloads_every_update_but_hostkeepers_own() raises:
    var root = host_with("stage-dnf-all", DNF)
    var fake = _dnf_host(_all_options())
    assert_staged(outcome_of(fake, root, 300, params(WireScope(WireScope.LINUX_SCOPE_ALL))))
    var expected = List[List[String]]()
    expected.append(_estimate(_all_options()))
    expected.append(_download(_all_options()))
    assert_equal(joined_lists(fake.arg_lists()), joined_lists(expected))


def test_short_space_defers_and_runs_no_download() raises:
    var root = host_with("stage-dnf-short", DNF)
    var fake = _dnf_host(_security_options())
    fake.free(7_549_747)
    var outcome = outcome_of(fake, root, 300, params(_security()))
    assert_deferred(
        outcome,
        REASON_SPACE_SHORT,
        "/var/cache/dnf has 7549747 bytes free; the download of 3774874 bytes needs 7549748",
    )
    assert_equal(joined_lists(fake.arg_lists()), joined(_estimate(_security_options())))


def test_a_failed_download_defers() raises:
    var root = host_with("stage-dnf-fail", DNF)
    var fake = _dnf_host(_security_options())
    fake.always(_download(_security_options()), Answer.ran(1, "", "Error: Failed to download packages\n"))
    var outcome = outcome_of(fake, root, 300, params(_security()))
    assert_deferred(
        outcome,
        REASON_DOWNLOAD_FAILED,
        "dnf upgrade --downloadonly failed with exit code 1: Error: Failed to download packages",
    )


def test_a_held_lock_is_waited_for_through_the_waiter() raises:
    var root = host_with("stage-dnf-lock", DNF)
    var fake = _dnf_host(_security_options())
    fake.then(_estimate(_security_options()), Answer.ran(LOCK_HELD, "", ""))
    fake.then(_estimate(_security_options()), Answer.ran(LOCK_HELD, "", ""))
    fake.then(_download(_security_options()), Answer.ran(200, "", "Error: locked"))
    assert_staged(outcome_of(fake, root, 300, params(_security())))
    assert_equal(numbers(fake.waits()), "2,2,2")
    assert_equal(len(fake.arg_lists()), 5)


def test_a_lock_held_past_the_bound_defers_busy() raises:
    var root = host_with("stage-dnf-busy", DNF)
    var fake = _dnf_host(_security_options())
    fake.always(_estimate(_security_options()), Answer.ran(LOCK_HELD, "", ""))
    var outcome = outcome_of(fake, root, 2, params(_security()))
    assert_deferred(outcome, REASON_BUSY, "the package manager's lock was held for 2s of 2s (dnf upgrade --assumeno)")
    assert_equal(numbers(fake.waits()), "2")


def test_nothing_to_upgrade_downloads_nothing() raises:
    var root = host_with("stage-dnf-nothing", DNF)
    var fake = _dnf_host(_security_options())
    fake.always(_estimate(_security_options()), Answer.ran(0, NOTHING, ""))
    assert_staged(outcome_of(fake, root, 300, params(_security())))
    assert_equal(joined_lists(fake.arg_lists()), joined(_estimate(_security_options())))
    assert_equal(len(fake.made()), 0)


def test_everything_downloaded_downloads_nothing() raises:
    var root = host_with("stage-dnf-cached", DNF)
    var fake = _dnf_host(_security_options())
    fake.always(_estimate(_security_options()), Answer.ran(1, "Total size: 3.6 M\nTotal download size: 0\n", ""))
    assert_staged(outcome_of(fake, root, 300, params(_security())))
    assert_equal(joined_lists(fake.arg_lists()), joined(_estimate(_security_options())))


def _unread_answer(which: Int) -> Answer:
    if which == 0:
        return Answer.ran(1, "Error: Failed to download metadata for repo 'baseos'\n", "")
    if which == 1:
        return Answer.ran(3, "", "")
    return Answer.ran(1, "Total download size: 3.6 Q\n", "")


def _unread_detail(which: Int) -> String:
    if which == 0:
        return "dnf upgrade --assumeno exited 1 and printed no download size"
    if which == 1:
        return "dnf upgrade --assumeno failed with exit code 3"
    return "dnf upgrade --assumeno printed a size it does not know"


def test_an_estimate_it_cannot_read_defers() raises:
    for which in range(3):
        var root = host_with("stage-dnf-unread", DNF)
        var fake = _dnf_host(_security_options())
        fake.always(_estimate(_security_options()), _unread_answer(which))
        var outcome = outcome_of(fake, root, 300, params(_security()))
        assert_deferred(outcome, REASON_LISTING_FAILED, _unread_detail(which))
        assert_equal(joined_lists(fake.arg_lists()), joined(_estimate(_security_options())), "case " + String(which))


def test_parse_size_reads_dnfs_sizes() raises:
    assert_size(parse_size("512"), 512, "512")
    assert_size(parse_size("0"), 0, "0")
    assert_size(parse_size("345 k"), 345 * 1024, "345 k")
    assert_size(parse_size("3.6 M"), 3_774_874, "3.6 M")
    assert_size(parse_size("12 G"), 12 * 1024 * 1024 * 1024, "12 G")
    assert_size(parse_size("1.5 T"), 1_649_267_441_664, "1.5 T")
    var refused = args("", "M", "3.6 Q", "3.6M", "x k", "1.2.3 M", "-1 k")
    for i in range(len(refused)):
        assert_no_size(parse_size(refused[i]), refused[i])


def test_busy_is_exit_200() raises:
    assert_true(Busy.dnf().held(Optional[Int](200), ""))
    assert_false(Busy.dnf().held(Optional[Int](1), "Error: locked"))
    assert_false(Busy.dnf().held(Optional[Int](), ""))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
