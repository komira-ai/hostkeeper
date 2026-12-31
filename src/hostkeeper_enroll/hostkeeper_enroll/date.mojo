# =============================================================================
# date.mojo -- a certificate's time as seconds since the Unix epoch.
# =============================================================================
#
# komira's `crypto.cert` reads a certificate's UTCTime or GeneralizedTime into a
# `DerTime` (year, month, day, hour, minute, second) and has no conversion to
# seconds; renewal is decided in seconds (validity.mojo), so it is made here by
# the days-from-civil count of the proleptic Gregorian calendar, with no table of
# months and no library.
# =============================================================================

from crypto.cert import DerTime


def days_from_civil(year: Int64, month: Int64, day: Int64) -> Int64:
    """The days from the first of January 1970 to the civil date of `year`, `month` and `day`, negative before it (months 1 to 12, days 1 to 31)."""
    var y = year
    if month <= 2:
        y -= 1
    # `//` rounds down, so the era of a year before 0 is right as it stands.
    var era = y // 400
    var yoe = y - era * 400
    var shifted = month - 3
    if month <= 2:
        shifted = month + 9
    var doy = (153 * shifted + 2) // 5 + day - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468


def unix_of(t: DerTime) -> UInt64:
    """The seconds from the epoch to the certificate time `t`; 0 for a time before the epoch."""
    var days = days_from_civil(Int64(Int(t.year)), Int64(Int(t.month)), Int64(Int(t.day)))
    var secs = days * 86400 + Int64(Int(t.hour)) * 3600 + Int64(Int(t.minute)) * 60 + Int64(Int(t.second))
    if secs < 0:
        return 0
    return UInt64(secs)
