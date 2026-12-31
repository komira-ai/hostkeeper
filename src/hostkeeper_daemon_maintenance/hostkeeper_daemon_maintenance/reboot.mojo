# =============================================================================
# reboot.mojo -- the collector `reboot` of the maintenance look.
# =============================================================================
#
# Ports crates/hostkeeper-daemon/src/maintenance_reboot.rs: the collector `reboot` of the maintenance look: the reboots the host
# itself says it needs, by the file /run/reboot-required (Debian and Ubuntu), `needrestart -b` and `needs-restarting -r`
# (docs/design/maintenance-updates.md, section 1). A service that needs a restart is not a reboot: only a kernel is.
#
# Deviations from the Rust:
#   * `RebootNeed[T: ToolRunner]` holds two tools of one type (`needrestart`, `needs_restarting`) and passes the program and
#     `DEADLINE_SECS` with each call (the Rust `Launchctl` holds them).
#   * `at_host()` is `reboot_need_at_host()`, over `ProcessToolRunner.in_c_locale()` for both (the output of `needrestart -b` is
#     parsed).
#   * `NEEDRESTART_KNOWN` is the private function `_needrestart_known()`; `unparsed` is a `UInt32`.
# =============================================================================

from hostkeeper_install._text import lines, trim

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section, reboot_item
from hostkeeper_daemon_maintenance.collect_listing import listing
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.texts import contains_name, parse_u8, sat_add_u32, split_once
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner


comptime NEEDRESTART: String = "/usr/sbin/needrestart"
"""The program of Debian's and Ubuntu's `needrestart`."""

comptime NEEDS_RESTARTING: String = "/usr/bin/needs-restarting"
"""The program of the Red Hat family's `needs-restarting`."""

comptime DEADLINE_SECS: UInt64 = 60
"""How long each of the two programs is given."""

comptime _REBOOT_REQUIRED: String = "/run/reboot-required"
"""The file a package leaves behind when it needs a reboot."""


def _needrestart_known() -> List[String]:
    """The lines `needrestart -b` prints that name something other than the kernel's state: known, and not a reason to reboot."""
    var out = List[String]()
    out.append("NEEDRESTART-VER")
    out.append("NEEDRESTART-KCUR")
    out.append("NEEDRESTART-KEXP")
    out.append("NEEDRESTART-SVC")
    out.append("NEEDRESTART-CONT")
    out.append("NEEDRESTART-SESS")
    out.append("NEEDRESTART-UCSTA")
    out.append("NEEDRESTART-UCCUR")
    out.append("NEEDRESTART-UCEXP")
    return out^


def _one(flag: String) -> List[String]:
    var out = List[String]()
    out.append(flag)
    return out^


def _codes(first: Int, second: Int = -1) -> List[Int]:
    var out = List[Int]()
    out.append(first)
    if second >= 0:
        out.append(second)
    return out^


struct NeedrestartListing(Copyable, Equatable, Movable, Writable):
    """What `needrestart -b` said."""

    var reboot: Bool
    """Whether the kernel's state (`NEEDRESTART-KSTA`) says a reboot is needed: 2 (the kernel's ABI changed) or 3 (a newer version
    is installed)."""
    var unparsed: UInt32
    """How many lines were none that `needrestart -b` is known to print, or a `NEEDRESTART-KSTA` that is not a number."""

    def __init__(out self, reboot: Bool, unparsed: UInt32):
        self.reboot = reboot
        self.unparsed = unparsed

    def __eq__(self, other: Self) -> Bool:
        return self.reboot == other.reboot and self.unparsed == other.unparsed

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("NeedrestartListing { reboot: ", self.reboot, ", unparsed: ", self.unparsed, " }")


struct RebootNeed[T: ToolRunner](Collector, Copyable, Movable):
    """The collector `reboot`: the reboots the host says it needs."""

    var needrestart: Self.T
    var needs_restarting: Self.T
    var root: HostRoot

    def __init__(out self, var needrestart: Self.T, var needs_restarting: Self.T, var root: HostRoot):
        """The collector over `needrestart` and `needs_restarting` (each run only when its program is a file under `root`, at
        `NEEDRESTART` and `NEEDS_RESTARTING`) and the files under `root`."""
        self.needrestart = needrestart^
        self.needs_restarting = needs_restarting^
        self.root = root^

    def name(self) -> String:
        return "reboot"

    def collect(self, look: Look) raises String -> Section:
        var section = Section.empty()
        if self.root.exists(_REBOOT_REQUIRED):
            section.due.append(reboot_item("reboot-required", ""))
        if self.root.is_file(NEEDRESTART):
            var found = listing(self.needrestart, "needrestart -b", NEEDRESTART, _one("-b"), _codes(0), DEADLINE_SECS)
            var parsed = parse_needrestart(found[1])
            section.unparsed = parsed.unparsed
            if parsed.reboot:
                section.due.append(reboot_item("needrestart", ""))
        if self.root.is_file(NEEDS_RESTARTING):
            var found = listing(
                self.needs_restarting, "needs-restarting -r", NEEDS_RESTARTING, _one("-r"), _codes(0, 1), DEADLINE_SECS
            )
            if found[0] == 1:
                section.due.append(reboot_item("needs-restarting", ""))
        return section^


def reboot_need_at_host() -> RebootNeed[ProcessToolRunner]:
    """The collector over the host's own programs, each bounded by `DEADLINE_SECS`, and its own files."""
    return RebootNeed[ProcessToolRunner](
        ProcessToolRunner.in_c_locale(), ProcessToolRunner.in_c_locale(), HostRoot.host()
    )


def parse_needrestart(text: String) -> NeedrestartListing:
    """The kernel's state and the unparsed lines of the output of `needrestart -b`."""
    var reboot = False
    var unparsed = UInt32(0)
    var known = _needrestart_known()
    var all = lines(text)
    for i in range(len(all)):
        var line = trim(all[i])
        if line.byte_length() == 0:
            continue
        var pair = split_once(line, ":")
        if pair and pair.value()[0] == "NEEDRESTART-KSTA":
            var state = parse_u8(trim(pair.value()[1]))
            if state:
                if state.value() == 2 or state.value() == 3:
                    reboot = True
            else:
                unparsed = sat_add_u32(unparsed, 1)
        elif pair and contains_name(known, pair.value()[0]):
            pass
        else:
            unparsed = sat_add_u32(unparsed, 1)
    return NeedrestartListing(reboot, unparsed)
