# =============================================================================
# validity.mojo -- certificate validity: the clock port, and the window a
# certificate is valid for.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/src/validity.rs. This is the one
# module of the package that reads the wall clock (`SystemClock`); everything
# else that needs the time takes a `UnixClock` or a `now` argument. A window's
# ends must be times a certificate holds: before the year 10000 (a certificate's
# GeneralizedTime has four digits of year) and within an i64.
# =============================================================================

from clock import now_unix_ms

comptime LAST_CERTIFICATE_SECOND = UInt64(253_402_300_799)
"""9999-12-31T23:59:59Z, the last second a certificate's time holds."""


trait UnixClock(Copyable, Deinitable, Movable):
    """The time, as unix seconds."""

    def now_unix(self) -> UInt64:
        """Seconds since the unix epoch."""
        ...


struct SystemClock(Copyable, Movable, UnixClock):
    """The system's wall clock. A clock before the epoch reads as 0."""

    def __init__(out self):
        pass

    def now_unix(self) -> UInt64:
        var ms = now_unix_ms()
        if ms < 0:
            return 0
        return UInt64(ms) // 1000


@fieldwise_init
struct Window(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The window a certificate is valid for, in unix seconds, both ends included."""

    var not_before: UInt64
    """The first second of validity: the clock's `now` at signing."""
    var not_after: UInt64
    """`not_before` plus the validity."""

    @staticmethod
    def from_now(now: UInt64, secs: UInt64) -> Optional[Window]:
        """The window of `secs` seconds from `now`, or `None` when its end does not fit a certificate's time (past the
        year 9999, or past `u64`).
        """
        var not_after = now + secs
        if not_after < now:
            return Optional[Window]()
        # Both ends must be times a certificate can hold; the last second of the year 9999 is within an i64.
        if now > LAST_CERTIFICATE_SECOND or not_after > LAST_CERTIFICATE_SECOND:
            return Optional[Window]()
        return Optional[Window](Window(now, not_after))

    def __eq__(self, other: Self) -> Bool:
        return self.not_before == other.not_before and self.not_after == other.not_after

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
