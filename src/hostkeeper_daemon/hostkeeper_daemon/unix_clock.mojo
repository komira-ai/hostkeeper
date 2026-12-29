# =============================================================================
# unix_clock.mojo -- the daemon's unix clock.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/unix_clock.rs: the second a deferral's retry time is counted from. The deferral file
# keeps it in unix seconds, the format kbf's agent shares, because a restart has no memory of the monotonic clock. This file is
# the daemon's one read of the wall clock (the Rust `crates/xtask/tests/wallclock/allowed.txt` names its file).
#
# Deviations from the Rust:
#   * `UnixClock` is declared here until step H18's `hostkeeper_link.UnixClock` lands, then it is re-pointed.
#   * The reading is komira's `clock.now_unix_ms()` divided down to seconds; a negative reading (a clock set before 1970) is 0.
# =============================================================================

from clock import now_unix_ms


trait UnixClock(Copyable, Movable, Deinitable):
    """The host's wall clock in unix seconds."""

    def unix_secs(self) -> UInt64:
        """The seconds since the unix epoch."""
        ...


struct SystemUnixClock(Copyable, Movable, UnixClock):
    """The host's wall clock in unix seconds; 0 for a clock set before 1970."""

    def __init__(out self):
        pass

    def unix_secs(self) -> UInt64:
        var ms = now_unix_ms()
        if ms < 0:
            return 0
        return UInt64(ms // 1000)
