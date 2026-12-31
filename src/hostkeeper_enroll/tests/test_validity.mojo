# =============================================================================
# test_validity.mojo -- the wall clock's three questions, and a certificate's
# time as seconds since the epoch.
# =============================================================================
#
# The unit tests of crates/hostkeeper-enroll/src/validity.rs, and the conversion
# of date.mojo, which the certificate readers stand on (komira has none): the
# civil date of a certificate's `DerTime` becomes the seconds the checks compare.
# Every clock here is a value the test sets, but one: the test of `SystemWallClock` reads the host's clock and checks it
# against komira's clock and a fixed lower bound.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from clock import now_unix_ms
from crypto.cert import DerTime

from hostkeeper_enroll.date import days_from_civil, unix_of
from hostkeeper_enroll.validity import (
    Site,
    SystemWallClock,
    WallClock,
    expired,
    leaf_valid_now,
    renewal_due,
    unix_secs,
)


struct _At(Copyable, Movable, WallClock):
    """A clock that reads one set time, whoever asks."""

    var now: UInt64

    def __init__(out self, now: UInt64):
        self.now = now

    def now_unix_secs(self, site: Site) -> UInt64:
        return self.now


def _time(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) -> DerTime:
    return DerTime(UInt16(year), UInt8(month), UInt8(day), UInt8(hour), UInt8(minute), UInt8(second))


# Proves a time before the epoch is 0 and a time after it is cut to whole seconds. Catches a time before the epoch
# wrapping to a huge number instead of 0.
def test_a_time_before_the_epoch_is_zero() raises:
    assert_equal(unix_secs(Int64(-5000)), UInt64(0))
    assert_equal(unix_secs(Int64(-1)), UInt64(0))
    assert_equal(unix_secs(Int64(7900)), UInt64(7))
    assert_equal(unix_secs(Int64(0)), UInt64(0))


# 2026-12-01T00:00:00Z as seconds since the unix epoch: a time before the host's clock of any run of this test.
comptime _NOT_BEFORE_UNIX_SECS = 1796083200


# Proves the system wall clock answers for each of the three sites in seconds since the epoch, within a day of komira's own
# reading of the host's clock and not before 2026-12-01. Catches an adapter that answers 0, milliseconds instead of seconds,
# or a clock other than the host's.
def test_the_system_wall_clock_reads() raises:
    var clock = SystemWallClock()
    var renewal = Int(clock.now_unix_secs(Site.RENEWAL_DUE))
    var expiry = Int(clock.now_unix_secs(Site.EXPIRED))
    var leaf = Int(clock.now_unix_secs(Site.LEAF_VALID_NOW))
    var host = Int(now_unix_ms()) // 1000
    var seen = String(" (renewal ", renewal, ", expiry ", expiry, ", leaf ", leaf, ", host ", host, ")")
    for read in [renewal, expiry, leaf]:
        assert_true(read - host < 86400 and host - read < 86400, "a site reads more than a day from the host's clock" + seen)
        assert_true(read >= _NOT_BEFORE_UNIX_SECS, "a site reads before 2026-12-01" + seen)


# Proves the window of a certificate includes both its ends and renewal is due from its middle on. Catches an off-by-one at
# either end of the validity window or at its middle.
def test_the_windows_include_their_ends() raises:
    assert_false(leaf_valid_now(_At(99), 100, 200))
    assert_true(leaf_valid_now(_At(100), 100, 200))
    assert_true(leaf_valid_now(_At(200), 100, 200))
    assert_false(leaf_valid_now(_At(201), 100, 200))
    assert_false(expired(_At(200), 200))
    assert_true(expired(_At(201), 200))
    assert_false(renewal_due(_At(149), 100, 200))
    assert_true(renewal_due(_At(150), 100, 200))
    # An inverted window has its middle at `not_before`.
    assert_true(renewal_due(_At(300), 300, 200))
    assert_false(renewal_due(_At(299), 300, 200))


# Proves each check asks the clock under its own name. Catches two checks sharing a site, which would hide which of them
# read the wall clock.
def test_each_check_has_its_name() raises:
    assert_equal(Site.RENEWAL_DUE.name(), "renewal_due")
    assert_equal(Site.EXPIRED.name(), "expired")
    assert_equal(Site.LEAF_VALID_NOW.name(), "leaf_valid_now")
    assert_equal(String(Site.EXPIRED), "expired")
    assert_true(Site.RENEWAL_DUE == Site.RENEWAL_DUE)
    assert_true(Site.RENEWAL_DUE != Site.EXPIRED)
    assert_true(Site.EXPIRED != Site.LEAF_VALID_NOW)


# Proves a certificate's date is the seconds since the epoch, at the epoch, in a leap year, at the end of a signed 32-bit
# count, in a GeneralizedTime year, at the fixture certificate's start and at the last second a certificate holds. Catches
# a calendar count that is off by a day around a leap day or a century.
def test_a_der_time_is_unix_seconds() raises:
    assert_equal(unix_of(_time(1970, 1, 1, 0, 0, 0)), UInt64(0))
    assert_equal(unix_of(_time(1970, 1, 2, 0, 0, 1)), UInt64(86401))
    assert_equal(unix_of(_time(2000, 2, 29, 12, 0, 0)), UInt64(951825600))
    assert_equal(unix_of(_time(2000, 3, 1, 0, 0, 0)), UInt64(951868800))
    assert_equal(unix_of(_time(2100, 3, 1, 0, 0, 0)), UInt64(4107542400))
    assert_equal(unix_of(_time(2038, 1, 19, 3, 14, 7)), UInt64(2147483647))
    assert_equal(unix_of(_time(2050, 1, 1, 0, 0, 0)), UInt64(2524608000))
    assert_equal(unix_of(_time(2027, 1, 15, 8, 0, 0)), UInt64(1800000000))
    assert_equal(unix_of(_time(2027, 1, 22, 8, 0, 0)), UInt64(1800604800))
    assert_equal(unix_of(_time(9999, 12, 31, 23, 59, 59)), UInt64(253402300799))


# Proves a certificate time before the epoch is 0, as the wall clock's is. Catches a negative count wrapping to a huge
# unsigned one that would make a certificate look valid for ever.
def test_a_der_time_before_the_epoch_is_zero() raises:
    assert_equal(unix_of(_time(1969, 12, 31, 23, 59, 59)), UInt64(0))
    assert_equal(unix_of(_time(1950, 6, 1, 0, 0, 0)), UInt64(0))


# Proves the day count is signed and continuous across the epoch and across a 400-year era. Catches an era computed with a
# truncating division, which is wrong for the years before the epoch's era.
def test_the_day_count_runs_on_both_sides_of_the_epoch() raises:
    assert_equal(days_from_civil(1970, 1, 1), Int64(0))
    assert_equal(days_from_civil(1969, 12, 31), Int64(-1))
    assert_equal(days_from_civil(1970, 3, 1), Int64(59))
    assert_equal(days_from_civil(1972, 3, 1), Int64(790))
    assert_equal(days_from_civil(1600, 1, 1), Int64(-135140))
    assert_equal(days_from_civil(2400, 1, 1), Int64(157054))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
