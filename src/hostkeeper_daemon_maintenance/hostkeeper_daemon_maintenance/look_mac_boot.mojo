# =============================================================================
# look_mac_boot.mojo -- the collector `boot` of a Mac's maintenance look: the Mac's boot id and the second it booted.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_boot.rs, so that an operator reading the report sees a restart. Linux reads
# both in `host`. The boot id is `kern.bootsessionuuid`, read through a `BootIdSource`: on a Mac the step record's own,
# `hostkeeper_launchd.bootid.SysctlBootId`. The boot time is the `sec` of `sysctl -n kern.boottime` (`{ sec = 1795176765, usec =
# 482911 } Fri Nov 20 12:12:45 2026`, read by `parse_kern_boottime`), run through the `ToolRunner` as the other Mac collectors run
# their programs: with a deadline (`TOOL_DEADLINE_SECS`) and capped output.
#
# Neither fact fails the look. A boot id that cannot be read leaves `boot_id` empty; a `sysctl` that does not run, does not end by
# its deadline, exits non-zero or prints another shape leaves `boot_unix` 0. The rest of the report is the other collectors', as
# when this one is not there.
#
# Deviations from the Rust:
#   * One `ToolRunner` (the program and the deadline go with the call), generic over it and over the boot id source;
#     `mac_boot_at_host` is `MacBoot::at_host`, its boot id `SysctlBootId` over a `ProcessRunner` (the Rust's `host_boot_id` is
#     `hostkeeper_daemon.adapters`', a package above this one).
#   * `parse_kern_boottime` reads a `sec` of digits with an optional `+` as `u64::from_str` does; `boottime_args()` is the list the
#     Rust holds as the constant `BOOTTIME_ARGS`.
#
# Not ported: nothing of the file.
# =============================================================================

from hostkeeper_install._text import trim
from hostkeeper_launchd.bootid import SysctlBootId
from hostkeeper_observe.command import ProcessRunner
from hostkeeper_steps.clock import BootIdSource

from hostkeeper_daemon_mac.mac import TOOL_DEADLINE_SECS

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section, clip
from hostkeeper_daemon_maintenance.collect_listing import listing
from hostkeeper_daemon_maintenance.collect_proto import new_host
from hostkeeper_daemon_maintenance.mac_tools import SYSCTL
from hostkeeper_daemon_maintenance.report_bounds import MAX_KERNEL_TEXT
from hostkeeper_daemon_maintenance.texts import parse_u64, split_once, strip_prefix
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner

comptime BOOTTIME_STEP = "sysctl -n kern.boottime"
"""The step's name, as `listing` names it."""
comptime SYSCTL_OUTPUT_CAP: Int = 64 * 1024
"""How many bytes of `sysctl`'s standard output the boot id's reader keeps."""


def boottime_args() -> List[String]:
    """The arguments that print the boot time."""
    return [String("-n"), String("kern.boottime")]


struct MacBoot[B: BootIdSource, T: ToolRunner](Collector, Copyable, Movable):
    """The collector `boot`."""

    var boot_id: Self.B
    """The source of `kern.bootsessionuuid`."""
    var tool: Self.T
    """Runs `sysctl`, which prints `kern.boottime`."""

    def __init__(out self, var boot_id: Self.B, var tool: Self.T):
        self.boot_id = boot_id^
        self.tool = tool^

    def name(self) -> String:
        return "boot"

    def collect(self, look: Look) raises String -> Section:
        var boot_id = String()
        try:
            boot_id = clip(self.boot_id.read().as_str(), MAX_KERNEL_TEXT)
        except:
            boot_id = String()
        var boot_unix: UInt64 = 0
        try:
            var text = listing(self.tool, BOOTTIME_STEP, SYSCTL, boottime_args(), [0], TOOL_DEADLINE_SECS)[1]
            boot_unix = parse_kern_boottime(text)
        except:
            boot_unix = 0
        var section = Section.empty()
        section.host = new_host(boot_id=boot_id, boot_unix=boot_unix)
        return section^


def mac_boot_at_host() -> MacBoot[SysctlBootId[ProcessRunner], ProcessToolRunner]:
    """The collector over the host's own boot id and its own `sysctl`."""
    return MacBoot[SysctlBootId[ProcessRunner], ProcessToolRunner](
        SysctlBootId[ProcessRunner](ProcessRunner(SYSCTL_OUTPUT_CAP)), ProcessToolRunner.in_c_locale()
    )


def parse_kern_boottime(text: String) -> UInt64:
    """The `sec` of what `sysctl -n kern.boottime` printed: the text inside the braces that start it, `{ sec = N, usec = M }`, split
    at commas, the part whose name is `sec` read as a number of seconds; 0 when the text does not start with a brace, has no closing
    brace, no `sec` part, or a `sec` that is not a whole number of seconds."""
    var rest = strip_prefix(trim(text), "{")
    if not rest:
        return 0
    var braces = split_once(rest.value(), "}")
    if not braces:
        return 0
    for part_slice in braces.value()[0].split(","):
        var pair = split_once(String(part_slice), "=")
        if pair and trim(pair.value()[0]) == "sec":
            var seconds = parse_u64(trim(pair.value()[1]))
            if seconds:
                return seconds.value()
    return 0
