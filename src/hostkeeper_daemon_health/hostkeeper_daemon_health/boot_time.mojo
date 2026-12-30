# =============================================================================
# boot_time.mojo -- when the boot began, from Linux's `/proc/stat`.
# =============================================================================
#
# The port of `parse_boot_time` of crates/hostkeeper-daemon/src/maintenance_host.rs, which the health keeper, rasdaemon's
# reader and the BMC's event log read the boot by. It is here, the package the maintenance look (step H22) builds on too, so
# one parse serves both.
#
# Deviations from the Rust: lines are split at `\n` and the number trimmed of ASCII white space (`/proc/stat` is ASCII);
# Rust's `str::trim` also trims Unicode white space, which this file never holds.
# =============================================================================

from hostkeeper_steps._text import trim


def parse_boot_time(text: String) -> UInt64:
    """The Unix time of the `btime` line of `/proc/stat`; 0 when there is none or it is not a number."""
    for line in text.split("\n"):
        if line.startswith("btime "):
            var seconds = trim(String(line[byte=6:]))
            if seconds.byte_length() == 0:
                return 0
            var value: UInt64 = 0
            for b in seconds.as_bytes():
                if b < UInt8(ord("0")) or b > UInt8(ord("9")):
                    return 0
                var digit = UInt64(b - UInt8(ord("0")))
                if value > (UInt64.MAX - digit) // 10:
                    return 0
                value = value * 10 + digit
            return value
    return 0
