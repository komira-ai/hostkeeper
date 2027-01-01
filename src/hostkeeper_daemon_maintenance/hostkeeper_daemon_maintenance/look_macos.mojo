# =============================================================================
# look_macos.mojo -- the collector `macos` of the maintenance look: what a Mac runs, and which macOS updates are due.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_macos.rs. The collector reports what a Mac runs (`macOS`, its version and
# build from `sw_vers`, its hardware serial from `ioreg`) and which macOS updates are due, from `softwareupdate --list` and
# `softwareupdate --list-full-installers`, both read by `parse_softwareupdate_list` and judged by `macos_due`: the newest major
# upgrade either lists is reported whatever the host's group allows, which is the coordinator's to judge. Nothing is installed or
# downloaded: both listings only ask Apple's catalog. A program that does not run, does not end by its deadline or exits non-zero
# fails the look with the step's name; so does a `sw_vers` that names no version, and an `ioreg` whose serial is missing or
# malformed.
#
# Deviations from the Rust:
#   * One `ToolRunner` for the four programs (the program and the deadline go with each call), where the Rust holds four
#     `Launchctl` ports (`MacosPorts`) of one program each; `macos_at_host` is `Macos::at_host`.
#   * The serial is read by `ioreg_ids.parse_ioreg`, the part of `hostkeeper-enroll` the look needs (step H18 ports the rest).
#   * `parse_sw_vers` gives the pair as a `Tuple`.
#
# Not ported: nothing of the file.
# =============================================================================

from hostkeeper_install._text import lines, trim

from hostkeeper_daemon_mac.mac import IOREG, TOOL_DEADLINE_SECS, ioreg_args

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section, clip
from hostkeeper_daemon_maintenance.collect_listing import listing
from hostkeeper_daemon_maintenance.collect_proto import new_host
from hostkeeper_daemon_maintenance.ioreg_ids import parse_ioreg
from hostkeeper_daemon_maintenance.look_softwareupdate import macos_due, parse_softwareupdate_list
from hostkeeper_daemon_maintenance.mac_tools import LIST_DEADLINE_SECS, LOOK_DEADLINE_SECS, SOFTWAREUPDATE, SW_VERS
from hostkeeper_daemon_maintenance.report_bounds import MAX_OS_TEXT
from hostkeeper_daemon_maintenance.texts import sat_add_u32, split_once
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner

comptime MACOS_NAME = "macOS"
"""The name a Mac reports as its operating system's."""


def _list_args() -> List[String]:
    """The arguments of the listing of updates."""
    return [String("--list")]


def _full_args() -> List[String]:
    """The arguments of the listing of full installers."""
    return [String("--list-full-installers")]


def _ok() -> List[Int]:
    return [0]


struct Macos[T: ToolRunner](Collector, Copyable, Movable):
    """The collector `macos`."""

    var tool: Self.T
    """Runs `sw_vers`, `ioreg` and `softwareupdate`."""

    def __init__(out self, var tool: Self.T):
        self.tool = tool^

    def _serial(self) raises String -> String:
        """The hardware serial, as `ioreg` names it."""
        var text = listing(self.tool, "ioreg", IOREG, ioreg_args(), _ok(), TOOL_DEADLINE_SECS)[1]
        return parse_ioreg(text).serial

    def name(self) -> String:
        return "macos"

    def collect(self, look: Look) raises String -> Section:
        var text = listing(self.tool, "sw_vers", SW_VERS, List[String](), _ok(), LOOK_DEADLINE_SECS)[1]
        var read = parse_sw_vers(text)
        var version = read[0].copy()
        var build = read[1].copy()
        if version.byte_length() == 0:
            raise String("sw_vers named no ProductVersion")
        var serial = self._serial()
        var listed_text = listing(
            self.tool, "softwareupdate --list", SOFTWAREUPDATE, _list_args(), _ok(), LIST_DEADLINE_SECS
        )[1]
        var listed = parse_softwareupdate_list(listed_text)
        var full_text = listing(
            self.tool, "softwareupdate --list-full-installers", SOFTWAREUPDATE, _full_args(), _ok(), LIST_DEADLINE_SECS
        )[1]
        var full = parse_softwareupdate_list(full_text)
        for i in range(len(full.updates)):
            listed.updates.append(full.updates[i].copy())
        for i in range(len(full.installers)):
            listed.installers.append(full.installers[i].copy())
        listed.unparsed = sat_add_u32(listed.unparsed, full.unparsed)
        var section = Section.empty()
        section.host = new_host(
            MACOS_NAME,
            clip(version, MAX_OS_TEXT),
            clip(build, MAX_OS_TEXT),
            clip(serial, MAX_OS_TEXT),
        )
        section.due = macos_due(version, listed)
        section.unparsed = listed.unparsed
        return section^


def macos_at_host() -> Macos[ProcessToolRunner]:
    """The collector over the Mac's own programs, as the Command Line Tools' look runs them."""
    return Macos[ProcessToolRunner](ProcessToolRunner.in_c_locale())


def parse_sw_vers(text: String) -> Tuple[String, String]:
    """The `ProductVersion` and the `BuildVersion` of what `sw_vers` wrote (`ProductVersion:\\t26.1`), each trimmed, each empty when
    there is no such line."""
    return (_sw_vers_value(text, "ProductVersion"), _sw_vers_value(text, "BuildVersion"))


def _sw_vers_value(text: String, key: String) -> String:
    var all = lines(text)
    for i in range(len(all)):
        var parts = split_once(all[i], ":")
        if parts and trim(parts.value()[0]) == key:
            return trim(parts.value()[1])
    return String()
