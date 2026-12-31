# =============================================================================
# look_xcode.mojo -- the collector `xcode` of the maintenance look: the Xcodes installed on a Mac and the one `xcode-select -p` names.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_xcode.rs. An Xcode is each directory `/Applications/Xcode*.app`; its version
# and build are the `CFBundleShortVersionString` and `ProductBuildVersion` of its `Contents/version.plist`, read through the
# `Plists` port. An Xcode whose directory is not named `Xcode-<version>.app` is reported `foreign`: one a person, the App Store or
# device management put there, which a run never removes.
#
# `xcode-select -p` is run only when an Xcode is installed. Its exit code 2 (no developer directory is set) is taken to be what a
# Mac without one answers; this is unverified on the farm's macOS, and any other code but 0 fails the collector. An Xcode is
# selected when the developer directory is its directory or is under it, so `Xcode-27.2.app/Contents/Developer` selects
# `/Applications/Xcode-27.2.app` and not `/Applications/Xcode-27.2.app.old`, and the Command Line Tools' directory selects none.
#
# The collector only reports; the coordinator decides what is due. A text is never cut: one over its bound makes the look's report
# check refuse the report and the look fail naming the field, since a cut version would name another Xcode. More Xcodes than the
# report holds fail the collector before any file is read, since a partial list would make the coordinator see one missing.
#
# Deviations from the Rust:
#   * One `ToolRunner` (the program and the deadline go with the call), generic over it and over the `Plists`, where the Rust holds
#     a `Launchctl` and a `Box<dyn Plists>`; `xcodes_at_host` is `Xcodes::at_host`.
#   * A key of the version list that is not a string is `<plist> has no <key>`, as in the Rust; komira's reader gives the kind.
#
# Not ported: nothing of the file.
# =============================================================================

from plist import PlistValue

from hostkeeper_install._text import lines, trim

from hostkeeper_daemon_maintenance.collect import APPLICATIONS, Collector, Look, Section, xcode_apps
from hostkeeper_daemon_maintenance.collect_listing import listing
from hostkeeper_daemon_maintenance.collect_proto import new_xcode
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.look_plist import HostPlists, Plists, string_of
from hostkeeper_daemon_maintenance.mac_tools import XCODE_SELECT, XCODE_SELECT_DEADLINE_SECS
from hostkeeper_daemon_maintenance.report_bounds import MAX_XCODES
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner
from hostkeeper_proto.agent_maintenance import InstalledXcode


struct Xcodes[T: ToolRunner, P: Plists](Collector, Copyable, Movable):
    """The collector `xcode`: the Xcodes installed and the one selected."""

    var tool: Self.T
    """Runs `xcode-select`."""
    var plists: Self.P
    """Reads the Xcodes' `version.plist`."""
    var root: HostRoot

    def __init__(out self, var tool: Self.T, var plists: Self.P, var root: HostRoot):
        self.tool = tool^
        self.plists = plists^
        self.root = root^

    def _text(self, plist: String, dictionary: PlistValue, key: String) raises String -> String:
        var value = string_of(dictionary, key)
        if not value:
            raise plist + " has no " + key
        return value.take()

    def _version_and_build(self, plist: String) raises String -> Tuple[String, String]:
        """The version and the build of the Xcode whose `Contents/version.plist` is `plist`."""
        var dictionary = self.plists.dictionary(plist)
        if not dictionary:
            raise plist + " is missing"
        var version = self._text(plist, dictionary.value(), "CFBundleShortVersionString")
        var build = self._text(plist, dictionary.value(), "ProductBuildVersion")
        return (version^, build^)

    def _developer_dir(self) raises String -> Optional[String]:
        """The developer directory `xcode-select -p` names, or none when none is set."""
        var read = listing(
            self.tool, "xcode-select -p", XCODE_SELECT, [String("-p")], [0, 2], XCODE_SELECT_DEADLINE_SECS
        )
        if read[0] == 2:
            return None
        var all = lines(read[1])
        if len(all) == 0:
            return None
        return Optional[String](trim(all[0]))

    def name(self) -> String:
        return "xcode"

    def collect(self, look: Look) raises String -> Section:
        var names = xcode_apps(self.root)
        if len(names) == 0:
            return Section.empty()
        if len(names) > MAX_XCODES:
            raise String(len(names)) + " Xcodes are in " + APPLICATIONS + ", more than " + String(MAX_XCODES)
        var found = List[InstalledXcode]()
        for i in range(len(names)):
            var path = String(APPLICATIONS) + "/" + names[i]
            var read = self._version_and_build(path + "/Contents/version.plist")
            var foreign = names[i] != "Xcode-" + read[0] + ".app"
            found.append(new_xcode(read[0], read[1], path, False, foreign))
        var developer = self._developer_dir()
        if developer:
            for i in range(len(found)):
                var path = found[i].path.copy()
                found[i].selected = developer.value() == path or developer.value().startswith(path + "/")
        var section = Section.empty()
        section.xcodes = found^
        return section^


def xcodes_at_host() -> Xcodes[ProcessToolRunner, HostPlists]:
    """The collector over the host's own `xcode-select`, property lists and files."""
    return Xcodes[ProcessToolRunner, HostPlists](
        ProcessToolRunner.in_c_locale(), HostPlists(HostRoot.host()), HostRoot.host()
    )
