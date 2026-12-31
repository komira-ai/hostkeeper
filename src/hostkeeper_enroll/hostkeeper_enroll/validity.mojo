# =============================================================================
# validity.mojo -- the wall clock, and the only three questions this package asks
# it: is renewal due, has the certificate expired, and is a certificate just
# issued valid now.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/validity.rs. Nothing else in the
# package reads the wall clock: retries are paced by the monotonic `StepClock` of
# hostkeeper_steps. A `WallClock` is asked through a `Site`, the name of the
# check that asks; in Rust only this module can make one, so a read anywhere else
# does not compile. Mojo cannot hide a constructor, so here the three sites are
# `Site.RENEWAL_DUE`, `Site.EXPIRED` and `Site.LEAF_VALID_NOW`, and the test of
# the wall clock (`the_wall_clock_is_read_only_for_validity` in test_acceptance)
# holds the sites a whole enrollment reads to those three.
#
# Times are whole seconds since the Unix epoch. A certificate is valid from
# `not_before` through `not_after`, both included (the Validity field of
# RFC 5280).
# =============================================================================

from clock import now_unix_ms


struct Site(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Who reads the wall clock: one of the three checks below."""

    var _id: Int

    comptime RENEWAL_DUE = Site(0)
    comptime EXPIRED = Site(1)
    comptime LEAF_VALID_NOW = Site(2)

    def __init__(out self, id: Int):
        self._id = id

    def name(self) -> String:
        """The name of the check: `renewal_due`, `expired` or `leaf_valid_now`."""
        if self._id == 0:
            return "renewal_due"
        if self._id == 1:
            return "expired"
        return "leaf_valid_now"

    def __eq__(self, other: Self) -> Bool:
        return self._id == other._id

    def __ne__(self, other: Self) -> Bool:
        return self._id != other._id

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


trait WallClock(Deinitable, Movable):
    """The wall clock: seconds since the Unix epoch, read for a site."""

    def now_unix_secs(self, site: Site) -> UInt64:
        """The seconds since the epoch, read for `site`."""
        ...


def unix_secs(ms: Int64) -> UInt64:
    """Whole seconds from the epoch to the time `ms` milliseconds after it; 0 for a time before the epoch."""
    if ms < 0:
        return 0
    return UInt64(ms) // 1000


struct SystemWallClock(Copyable, Movable, WallClock):
    """The host's wall clock, read through komira's `clock`."""

    def __init__(out self):
        pass

    def now_unix_secs(self, site: Site) -> UInt64:
        return unix_secs(Int64(now_unix_ms()))


def _sat_sub(a: UInt64, b: UInt64) -> UInt64:
    """`a - b`, 0 when `b` is the larger."""
    if a < b:
        return 0
    return a - b


def renewal_due[W: WallClock](wall: W, not_before: UInt64, not_after: UInt64) -> Bool:
    """Renewal is due from the middle of the validity on: `not_before + (not_after - not_before) / 2`. An inverted window has
    its middle at `not_before`."""
    var midpoint = not_before + _sat_sub(not_after, not_before) // 2
    return wall.now_unix_secs(Site.RENEWAL_DUE) >= midpoint


def expired[W: WallClock](wall: W, not_after: UInt64) -> Bool:
    """The certificate expired: the wall clock is past `not_after`, so the certificate cannot authenticate a renewal."""
    return wall.now_unix_secs(Site.EXPIRED) > not_after


def leaf_valid_now[W: WallClock](wall: W, not_before: UInt64, not_after: UInt64) -> Bool:
    """A certificate just issued is valid now: the wall clock is between `not_before` and `not_after`, both included."""
    var now = wall.now_unix_secs(Site.LEAF_VALID_NOW)
    return now >= not_before and now <= not_after
