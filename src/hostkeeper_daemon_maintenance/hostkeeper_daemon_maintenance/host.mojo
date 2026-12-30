# =============================================================================
# host.mojo -- the collector `host` of the maintenance look.
# =============================================================================
#
# Ports crates/hostkeeper-daemon/src/maintenance_host.rs: the collector `host` of the maintenance look: what a Linux host runs (its
# os-release, the running kernel, the newest kernel installed), when it booted, and the reboot a newer installed kernel makes due
# (docs/design/maintenance-updates.md, section 1).
#
# Deviations from the Rust:
#   * `HostFacts[T: ToolRunner]` holds one tool and gives `UNAME` and `UNAME_DEADLINE_SECS` with each call (the Rust `Launchctl`
#     holds them); `HostFacts::at_host()` is the free function `host_facts_at_host()`, over `ProcessToolRunner.in_c_locale()`
#     (`uname -r` is parsed, so its locale is fixed).
#   * The newest kernel is the greatest by `compare_versions` and, as `Iterator::max_by`, the LAST of equal ones in byte-sorted
#     directory order (the Rust `dirs_in` has no order; `HostRoot.dirs_in` here is sorted).
#   * `parse_os_release` returns a tuple; counts are `UInt32` and `UInt64`.
# =============================================================================

from hostkeeper_install._text import lines, trim

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section, clip, reboot_item
from hostkeeper_daemon_maintenance.collect_listing import listing
from hostkeeper_daemon_maintenance.collect_proto import new_section_host
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.report_bounds import MAX_KERNEL_TEXT, MAX_OS_TEXT
from hostkeeper_daemon_maintenance.texts import parse_u64, strip_prefix, strip_suffix
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner
from hostkeeper_daemon_maintenance.versions import compare_versions
from hostkeeper_proto.agent_maintenance import DueItem


comptime UNAME: String = "/bin/uname"
"""The program that names the running kernel's release."""

comptime UNAME_DEADLINE_SECS: UInt64 = 60
"""How long `uname` is given."""

comptime _UNAME_STEP: String = "uname -r"
"""The step's name in a failed look's reason."""

comptime _OS_RELEASE: String = "/etc/os-release"
"""The file that names the operating system."""

comptime _MODULES: String = "/lib/modules"
"""The directory with one directory per kernel installed."""

comptime _BOOT_ID: String = "/proc/sys/kernel/random/boot_id"
"""The kernel's boot id."""

comptime _PROC_STAT: String = "/proc/stat"
"""The kernel's counters, among them the boot time."""


def _uname_args() -> List[String]:
    var out = List[String]()
    out.append("-r")
    return out^


def _accepted() -> List[Int]:
    var out = List[Int]()
    out.append(0)
    return out^


struct HostFacts[T: ToolRunner](Collector, Copyable, Movable):
    """The collector `host`: the facts of the host and the reboot a newer kernel makes due."""

    var uname: Self.T
    var root: HostRoot

    def __init__(out self, var uname: Self.T, var root: HostRoot):
        """The collector over `uname` (the tool that names the running kernel) and the files under `root`."""
        self.uname = uname^
        self.root = root^

    def name(self) -> String:
        return "host"

    def _running_kernel(self) raises String -> String:
        """The release of the running kernel, as `uname -r` prints it."""
        var found = listing(self.uname, _UNAME_STEP, UNAME, _uname_args(), _accepted(), UNAME_DEADLINE_SECS)
        var release = trim(found[1])
        if release.byte_length() == 0:
            raise String(_UNAME_STEP) + " printed nothing"
        return release^

    def _newest_kernel(self, running: String) raises String -> String:
        """The greatest release among the kernels installed (the directories of `/lib/modules` that hold a `kernel` entry), or
        `running` when there is none; of equal ones the last."""
        var names = self.root.dirs_in(_MODULES)
        var best = Optional[String]()
        for i in range(len(names)):
            if not self.root.exists(String(_MODULES) + "/" + names[i] + "/kernel"):
                continue
            if not best or compare_versions(best.value(), names[i]) <= 0:
                best = Optional[String](names[i].copy())
        if best:
            return best.value()
        return running

    def collect(self, look: Look) raises String -> Section:
        var os = parse_os_release(self.root.read(_OS_RELEASE))
        var running = self._running_kernel()
        var newest = self._newest_kernel(running)
        var boot_id = self.root.read(_BOOT_ID)
        var boot_unix: UInt64 = 0
        var stat = self.root.read_if_there(_PROC_STAT)
        if stat:
            boot_unix = parse_boot_time(stat.value())
        var due = List[DueItem]()
        if compare_versions(newest, running) > 0:
            due.append(reboot_item("kernel", running))
        var section = Section.empty()
        section.host = new_section_host(
            clip(os[0], MAX_OS_TEXT),
            clip(os[1], MAX_OS_TEXT),
            clip(running, MAX_KERNEL_TEXT),
            clip(newest, MAX_KERNEL_TEXT),
            clip(trim(boot_id), MAX_KERNEL_TEXT),
            boot_unix,
        )
        section.due = due^
        return section^


def host_facts_at_host() -> HostFacts[ProcessToolRunner]:
    """The collector over the host's own `uname` (`UNAME`, bounded by `UNAME_DEADLINE_SECS`) and its own files."""
    return HostFacts[ProcessToolRunner](ProcessToolRunner.in_c_locale(), HostRoot.host())


def _unquote(value: String) -> String:
    """`value` without one pair of double or single quotes around it."""
    var text = trim(value)
    var double = strip_prefix(text, '"')
    if double:
        var inner = strip_suffix(double.value(), '"')
        if inner:
            return inner.value()
    var single = strip_prefix(text, "'")
    if single:
        var inner = strip_suffix(single.value(), "'")
        if inner:
            return inner.value()
    return text^


def _os_value(text: String, key: String) -> String:
    """The value of the first line `key=value` of `text` (each line trimmed); empty when there is none."""
    var all = lines(text)
    for i in range(len(all)):
        var rest = strip_prefix(trim(all[i]), key)
        if not rest:
            continue
        var value = strip_prefix(rest.value(), "=")
        if value:
            return _unquote(value.value())
    return String()


def parse_os_release(text: String) -> Tuple[String, String]:
    """The `ID` and the `VERSION_ID` of an `os-release` file, each empty when the file has no such line; a value may be in
    double or single quotes, which are taken off."""
    return (_os_value(text, "ID"), _os_value(text, "VERSION_ID"))


def parse_boot_time(text: String) -> UInt64:
    """The Unix time of the `btime` line of `/proc/stat`; 0 when there is none or it is not a number."""
    var all = lines(text)
    for i in range(len(all)):
        var seconds = strip_prefix(all[i], "btime ")
        if seconds:
            var parsed = parse_u64(trim(seconds.value()))
            if parsed:
                return parsed.value()
            return 0
    return 0
