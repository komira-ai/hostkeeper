# =============================================================================
# test_stage_apk.mojo -- apk's part of the stage, over the fake host and the `apk version` listing the maintenance look's tests use: each run's
# program, way, arguments and deadline, the directory made and measured, the waits and the outcome.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/linux/apk_tests.rs, all nine of its tests. The listings are read from the test's
# `test_data` (fixtures/maintenance/apk/version.txt and version_none.txt, the second without a final newline). Nothing sleeps.
#
# - test_security_scope_fetches_the_kernel_alone: with room for exactly twice the download, the scope security fetches the kernel alone (apk has no
#   security origin), every run with exactly its arguments, way and deadline, into hostkeeper's staging directory, which is made and measured.
#   Catches a security stage that fetches every update, an apk upgrade in place of a fetch, or a fetch into a directory that is not there.
# - test_all_scope_fetches_every_update_but_hostkeepers_own: the scope all sizes and fetches every update but hostkeeper, the estimate the sum of
#   each package's size whichever version apk printed it for. Catches hostkeeper's own package fetched, or a package whose new version apk did not
#   size left out of the estimate.
# - test_a_failed_fetch_defers: a failed fetch defers stage_download_failed with apk's first error line. Catches a failed fetch taken as staged.
# - test_a_held_lock_is_waited_for_through_the_waiter: apk's lock held at the refresh is waited for through the waiter and the stage then succeeds;
#   held through the whole bound it defers package_manager_busy. Catches a held lock read as a failure, or a wait made by sleeping.
# - test_nothing_due_fetches_nothing: with nothing listed, and with only hostkeeper's own package due, the stage succeeds and sizes, makes, measures
#   and fetches nothing. Catches an apk fetch with no package, or hostkeeper's own package fetched alone.
# - test_a_size_it_cannot_read_defers: a package apk printed no size of, and a size listing with a line it does not know, each defer
#   stage_listing_failed and nothing is fetched. Catches a package without a size counted as 0, so the estimate comes out too small.
# - test_parse_apk_sizes_pairs_each_header_with_its_size: the size listing is read as headers each followed by its size; a size with no header, two
#   headers in a row and a header with no size after it are refused. Catches a size put on the wrong version, or a listing cut after a header read as whole.
# - test_parse_apk_sizes_passes_over_blank_lines: blank lines around a header and its size do not refuse the listing. Catches a blank line read as an
#   unknown line.
# - test_parse_apk_size_reads_apks_sizes: apk's sizes are whole numbers of B or a power of 1024, taken one unit up when the unit is larger than a
#   byte; any other text is refused. Catches a unit read as a power of 1000, or apk's rounding down passed on.
# - test_busy_is_a_failed_run_that_names_the_lock: apk's lock is held only for a run that did not exit 0 and says "Unable to lock database". Catches
#   any apk failure taken as busy.
# =============================================================================

from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install._text import lines
from hostkeeper_proto.agent_maintenance import LinuxScope as WireScope
from hostkeeper_daemon_maintenance.stage_apk import STAGE_DIR, parse_apk_size, parse_apk_sizes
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

comptime APK: String = "/sbin/apk"
comptime KIB: UInt64 = 1024
comptime MIB: UInt64 = 1024 * 1024
comptime LOCK_LINES: String = "ERROR: Unable to lock database: Resource temporarily unavailable\nERROR: Failed to open apk database: Resource temporarily unavailable\n"
comptime KERNEL_SIZES: String = "linux-lts-6.6.54-r0 installed size:\n120 MiB\nlinux-lts-6.6.58-r0 installed size:\n121 MiB\n"
"""What `apk info --size linux-lts` writes: the installed and the new version."""
comptime ALL_SIZES: String = (
    "busybox-1.36.1-r31 installed size:\n924 KiB\n"
    "musl-1.2.5-r0 installed size:\n383 KiB\n"
    "ssl_client-1.36.1-r31 installed size:\n26 KiB\n"
    "linux-lts-6.6.58-r0 installed size:\n121 MiB\n"
    "openssl-3.3.2-r1 installed size:\n1640 KiB\n"
    "libcrypto3-3.3.2-r1 installed size:\n4 MiB\n"
)
"""What `apk info --size` writes for every package of `_all()`: for some the new version alone, for some the installed alone."""
comptime KERNEL_BYTES: UInt64 = 122 * MIB
"""The kernel's estimate: its larger version, 121 MiB, one unit up for apk's rounding down."""


def _version_list() raises -> String:
    return Path("fixtures/maintenance/apk/version.txt").read_text()


def _version_none() raises -> String:
    return Path("fixtures/maintenance/apk/version_none.txt").read_text()


def _all() -> List[String]:
    """The packages the scope all makes due: every update listed but hostkeeper, in the listing's order."""
    return args("busybox", "musl", "ssl_client", "linux-lts", "openssl", "libcrypto3")


def _update() -> List[String]:
    return args("update", "-q")


def _version() -> List[String]:
    return args("version", "-l", "<")


def _info(packages: List[String]) -> List[String]:
    var out = args("info", "--size")
    out.extend(packages.copy())
    return out^


def _fetch(packages: List[String]) -> List[String]:
    var out = args("fetch", "--quiet", "--output", "/var/cache/hostkeeper/maintenance/apk")
    out.extend(packages.copy())
    return out^


def _call(way: Way, arguments: List[String], secs: UInt64) -> Call:
    return Call(APK, way, arguments.copy(), secs)


def _apk_host(packages: List[String], sizes: String) raises -> FakeHost:
    """A fake host whose apk refreshes, lists the version listing, sizes `packages` with `sizes` and fetches them."""
    var fake = FakeHost()
    fake.always(_update(), Answer.ran(0, "", ""))
    fake.always(_version(), Answer.ran(0, _version_list(), ""))
    fake.always(_info(packages), Answer.ran(0, sizes, ""))
    fake.always(_fetch(packages), Answer.ran(0, "", ""))
    return fake^


def _security() -> WireScope:
    return WireScope(WireScope.LINUX_SCOPE_SECURITY)


def test_security_scope_fetches_the_kernel_alone() raises:
    var root = host_with("stage-apk-security", APK)
    var kernel = args("linux-lts")
    var fake = _apk_host(kernel, KERNEL_SIZES)
    fake.free(2 * KERNEL_BYTES)
    assert_staged(outcome_of(fake, root, 300, params(_security())))
    var expected = List[Call]()
    expected.append(_call(Way.command(), _update(), 600))
    expected.append(_call(Way.listing(), _version(), 600))
    expected.append(_call(Way.listing(), _info(kernel), 600))
    expected.append(_call(Way.command(), _fetch(kernel), 3600))
    assert_equal(joined_calls(fake.calls()), joined_calls(expected))
    assert_equal(joined(fake.made()), STAGE_DIR)
    assert_equal(joined(fake.measured()), "/var/cache/hostkeeper/maintenance/apk")


def test_all_scope_fetches_every_update_but_hostkeepers_own() raises:
    var root = host_with("stage-apk-all", APK)
    var fake = _apk_host(_all(), ALL_SIZES)
    var bytes = (925 + 384 + 27 + 1641) * KIB + 122 * MIB + 5 * MIB
    fake.free(2 * bytes - 1)
    var scope = WireScope(WireScope.LINUX_SCOPE_ALL)
    var short = outcome_of(fake, root, 300, params(scope))
    assert_deferred(
        short,
        REASON_SPACE_SHORT,
        "/var/cache/hostkeeper/maintenance/apk has "
        + String(2 * bytes - 1)
        + " bytes free; the download of "
        + String(bytes)
        + " bytes needs "
        + String(2 * bytes),
    )
    fake.free(2 * bytes)
    assert_staged(outcome_of(fake, root, 300, params(scope)))
    var expected = List[List[String]]()
    expected.append(_update())
    expected.append(_version())
    expected.append(_info(_all()))
    expected.append(_update())
    expected.append(_version())
    expected.append(_info(_all()))
    expected.append(_fetch(_all()))
    assert_equal(joined_lists(fake.arg_lists()), joined_lists(expected))


def test_a_failed_fetch_defers() raises:
    var root = host_with("stage-apk-fail", APK)
    var kernel = args("linux-lts")
    var fake = _apk_host(kernel, KERNEL_SIZES)
    fake.always(_fetch(kernel), Answer.ran(1, "", "ERROR: linux-lts-6.6.58-r0: network error\n"))
    var outcome = outcome_of(fake, root, 300, params(_security()))
    assert_deferred(
        outcome,
        REASON_DOWNLOAD_FAILED,
        "apk fetch failed with exit code 1: ERROR: linux-lts-6.6.58-r0: network error",
    )


def test_a_held_lock_is_waited_for_through_the_waiter() raises:
    var root = host_with("stage-apk-lock", APK)
    var kernel = args("linux-lts")
    var fake = _apk_host(kernel, KERNEL_SIZES)
    fake.then(_update(), Answer.ran(99, "", LOCK_LINES))
    assert_staged(outcome_of(fake, root, 300, params(_security())))
    assert_equal(numbers(fake.waits()), "2")

    var busy_host = _apk_host(kernel, KERNEL_SIZES)
    busy_host.always(_update(), Answer.ran(99, "", LOCK_LINES))
    var outcome = outcome_of(busy_host, root, 1, params(_security()))
    assert_deferred(outcome, REASON_BUSY, "the package manager's lock was held for 1s of 1s (apk update)")
    var expected = List[List[String]]()
    expected.append(_update())
    expected.append(_update())
    assert_equal(joined_lists(busy_host.arg_lists()), joined_lists(expected))


def test_nothing_due_fetches_nothing() raises:
    var root = host_with("stage-apk-nothing", APK)
    var fake = _apk_host(List[String](), "")
    fake.always(_version(), Answer.ran(0, _version_none(), ""))
    assert_staged(outcome_of(fake, root, 300, params(WireScope(WireScope.LINUX_SCOPE_ALL))))
    var expected = List[List[String]]()
    expected.append(_update())
    expected.append(_version())
    assert_equal(joined_lists(fake.arg_lists()), joined_lists(expected))

    var own_only = _apk_host(List[String](), "")
    own_only.always(_version(), Answer.ran(0, "hostkeeper-1.8.0-r0 < 1.9.0-r0\n", ""))
    assert_staged(outcome_of(own_only, root, 300, params(WireScope(WireScope.LINUX_SCOPE_ALL))))
    assert_equal(joined_lists(own_only.arg_lists()), joined_lists(expected))
    assert_equal(len(own_only.made()), 0)


def test_a_size_it_cannot_read_defers() raises:
    var sizes = List[String]()
    sizes.append("linux-lts-6.6.40-r0 installed size:\n100 MiB\n")
    sizes.append("linux-lts-6.6.58-r0 installed size:\nabout 121 MiB\n")
    var details = List[String]()
    details.append("apk info --size gave no size of linux-lts")
    details.append("apk info --size wrote a line it does not know")
    var kernel = args("linux-lts")
    for i in range(len(sizes)):
        var root = host_with("stage-apk-unread", APK)
        var fake = _apk_host(kernel, sizes[i])
        var outcome = outcome_of(fake, root, 300, params(_security()))
        assert_deferred(outcome, REASON_LISTING_FAILED, details[i])
        var expected = List[List[String]]()
        expected.append(_update())
        expected.append(_version())
        expected.append(_info(kernel))
        assert_equal(joined_lists(fake.arg_lists()), joined_lists(expected))


def test_parse_apk_sizes_pairs_each_header_with_its_size() raises:
    var sizes = parse_apk_sizes(lines(KERNEL_SIZES))
    assert_true(Bool(sizes), "the kernel's sizes were not read")
    var read = sizes.take()
    assert_equal(len(read), 2)
    assert_equal(read["linux-lts-6.6.54-r0"], 121 * MIB)
    assert_equal(read["linux-lts-6.6.58-r0"], 122 * MIB)
    var empty = parse_apk_sizes(lines(""))
    assert_true(Bool(empty), "an empty listing is whole")
    assert_equal(len(empty.take()), 0)
    assert_false(Bool(parse_apk_sizes(lines("12 KiB\n"))), "a size with no header")
    assert_false(
        Bool(parse_apk_sizes(lines("a-1-r0 installed size:\nb-1-r0 installed size:\n1 B\n"))), "two headers in a row"
    )
    assert_false(Bool(parse_apk_sizes(lines("a-1-r0 installed size:\n"))), "a header with no size")


# Proves blank lines between a header and its size, and after a size, are passed over and the pair is still read. Catches a blank
# line taken for a line apk printed that no rule knows, which refuses a whole listing.
def test_parse_apk_sizes_passes_over_blank_lines() raises:
    var listing = List[String]()
    listing.append("a-1-r0 installed size:")
    listing.append("")
    listing.append("1 B")
    listing.append("  ")
    var sizes = parse_apk_sizes(listing)
    assert_true(Bool(sizes), "blank lines refused the listing")
    var read = sizes.take()
    assert_equal(len(read), 1)
    assert_equal(read["a-1-r0"], UInt64(1))


def test_parse_apk_size_reads_apks_sizes() raises:
    assert_size(parse_apk_size("512 B"), 512, "512 B")
    assert_size(parse_apk_size("924 KiB"), 925 * KIB, "924 KiB")
    assert_size(parse_apk_size("121 MiB"), 122 * MIB, "121 MiB")
    assert_size(parse_apk_size("2 GiB"), 3 * 1024 * MIB, "2 GiB")
    assert_size(parse_apk_size("1 TiB"), 2 * 1024 * 1024 * MIB, "1 TiB")
    var refused = args("", "12", "12 kB", "1.5 MiB", "x MiB", String(UInt64.max) + " KiB")
    for i in range(len(refused)):
        assert_no_size(parse_apk_size(refused[i]), refused[i])


def test_busy_is_a_failed_run_that_names_the_lock() raises:
    assert_true(Busy.apk().held(Optional[Int](99), LOCK_LINES))
    assert_false(Busy.apk().held(Optional[Int](0), LOCK_LINES))
    assert_false(Busy.apk().held(Optional[Int](1), "ERROR: unable to select packages"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
