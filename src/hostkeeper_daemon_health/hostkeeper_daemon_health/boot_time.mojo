# =============================================================================
# boot_time.mojo -- when the boot began: Linux's `/proc/stat`, and a Mac's `sysctl -n kern.boottime`.
# =============================================================================
#
# The port of `parse_boot_time` of crates/hostkeeper-daemon/src/maintenance_host.rs, which the health keeper, rasdaemon's
# reader and the BMC's event log read the boot by, and of `SYSCTL`, `BOOTTIME_ARGS` and `parse_kern_boottime` of
# crates/hostkeeper-daemon/src/maintenance_boot.rs, which the keeper reads a Mac's boot time with (`BootFacts.read(...)`). It is
# here, the package the maintenance look (step H22) builds on too, so one parse serves both.
#
# Deviations from the Rust: lines are split at `\n` and the number trimmed of ASCII white space (`/proc/stat` is ASCII);
# Rust's `str::trim` also trims Unicode white space, which this file never holds. `BOOTTIME_ARGS` is `boottime_argv()`, which
# carries the program as its first word (the runner's argv), and the deadline `TOOL_DEADLINE_MS` is the Rust `mac::TOOL_DEADLINE`
# (30 seconds) in milliseconds.
# =============================================================================

from hostkeeper_steps._text import trim

from hostkeeper_daemon_health.kernel_text import parse_u64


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
                if value > (UInt64.max - digit) // 10:
                    return 0
                value = value * 10 + digit
            return value
    return 0


comptime SYSCTL = "/usr/sbin/sysctl"
"""The program that prints a Mac's boot time."""

comptime TOOL_DEADLINE_MS: UInt64 = 30 * 1000
"""How long one of a Mac's programs may run before it is killed, in milliseconds (the Rust `mac::TOOL_DEADLINE`)."""


def boottime_argv() -> List[String]:
    """`sysctl -n kern.boottime`, the program first."""
    var out = List[String]()
    out.append(String(SYSCTL))
    out.append("-n")
    out.append("kern.boottime")
    return out^


def parse_kern_boottime(text: String) -> UInt64:
    """The `sec` of what `sysctl -n kern.boottime` printed: the text inside the braces that start it, `{ sec = N, usec = M }`,
    split at commas, the first part whose name is `sec` and whose value reads as a number of seconds; 0 when the text does not
    start with a brace, has no closing brace, or has no such part."""
    var start = 0
    var all = text.as_bytes()
    while start < len(all) and (all[start] == 32 or (all[start] >= 9 and all[start] <= 13)):
        start += 1
    if start >= len(all) or all[start] != UInt8(ord("{")):
        return 0
    var inner = String(text[byte = start + 1 : text.byte_length()])
    var close = inner.find("}").or_else(-1)
    if close < 0:
        return 0
    for part in String(inner[byte=0:close]).split(","):
        var halves = part.split("=", 1)
        if len(halves) != 2 or trim(String(halves[0])) != "sec":
            continue
        var seconds = parse_u64(trim(String(halves[1])))
        if seconds:
            return seconds.value()
    return 0
