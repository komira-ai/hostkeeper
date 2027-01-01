# =============================================================================
# test_look_xcode.mojo -- the collector `xcode` of the maintenance look: the Xcodes installed on a Mac and the one `xcode-select -p`
# names, over a scratch directory standing for a Mac's files with fixture version lists copied in and a scripted `xcode-select`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_xcode_tests.rs (thirteen tests). Files read, staged by the BUCK `test_data`
# of this file: `fixtures/maintenance/xcode/*` from //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: the scripted `xcode-select` is a `KeyedToolRunner`; the port that records the paths asked
# (`RecordingPlists`) is a `Plists` over the `Notes` of hostkeeper_steps; the sections are compared by encoding.
#
# Tests:
#   test_the_collector_is_named_xcode_and_is_built_over_the_host  -- the name. Catches a renamed collector.
#   test_two_xcodes_are_reported_and_the_selected_one_is_flagged  -- name order, version and build, the selected one flagged, `-p`
#       the one call. Catches Xcodes in directory order, or none selected.
#   test_a_directory_not_named_for_its_version_is_foreign  -- `Xcode.app` and `Xcode-beta.app` are foreign, `Xcode-27.2.app/` is
#       not. Catches an Xcode a person put there offered to a run's removal.
#   test_a_mac_with_no_xcode_reports_none_and_runs_nothing  -- no directory, a file named like an Xcode: none, `xcode-select` not
#       run. Catches a program run on a Mac with no Xcode.
#   test_no_developer_directory_selects_none  -- exit 2 selects none. Catches exit 2 as a failure.
#   test_the_command_line_tools_select_none  -- their directory and an empty answer select none. Catches the tools taken for Xcode.
#   test_a_directory_that_only_starts_with_the_path_does_not_select_it  -- `Xcode-27.2.app.old` does not select
#       `Xcode-27.2.app/`; the Xcode's own directory does. Catches a prefix match without the separator.
#   test_a_failing_xcode_select_fails_the_collector  -- another exit code, or a program that does not start. Catches a failure
#       read as no selection.
#   test_an_unreadable_version_list_fails_the_collector  -- garbage is `<path> is not a property list`. Catches a clean answer.
#   test_a_missing_version_list_fails_the_collector  -- `<path> is missing`. Catches an Xcode with no version reported.
#   test_a_version_list_without_a_text_key_fails_the_collector  -- no build, and a version that is no string, name the file and the
#       key. Catches a key read as empty.
#   test_seven_xcodes_fail_the_collector_before_reading_anything  -- more than six fail before any file is read or program run.
#       Catches a partial list reported.
#   test_six_xcodes_are_all_reported  -- six, each flagged foreign when not named for its version. Catches the bound off by one.
#   test_an_applications_that_cannot_be_listed_fails_the_collector  -- the listing's reason, `xcode-select` not run. Catches an
#       unlistable directory read as no Xcode.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from plist import PlistValue

from hostkeeper_proto.agent_maintenance import InstalledXcode
from hostkeeper_steps._sys import IoError, join, mkdir_p
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section
from hostkeeper_daemon_maintenance.collect_proto import new_xcode
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_plist import HostPlists, Plists
from hostkeeper_daemon_maintenance.look_xcode import Xcodes, xcodes_at_host
from hostkeeper_daemon_maintenance.mac_tools import XCODE_SELECT
from hostkeeper_daemon_maintenance.testing_look import put_empty, scratch, section_eq
from hostkeeper_daemon_maintenance.testing_mac import fixture_bytes, put_bytes
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, args, exited, success
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure

comptime DEVELOPER_27 = "/Applications/Xcode-27.2.app/Contents/Developer"


struct RecordingPlists(Plists, Copyable, Movable):
    """A port that records the paths asked and finds no file. A handle: copies share one record."""

    var asked: Notes

    def __init__(out self):
        self.asked = Notes()

    def dictionary(self, path: String) raises String -> Optional[PlistValue]:
        self.asked.add(path)
        return None


struct _Mac(Movable):
    """A Mac whose files are the Xcodes put in, and a scripted `xcode-select`."""

    var dir: String
    var tool: KeyedToolRunner

    def __init__(out self, name: String) raises:
        self.dir = scratch(name)
        self.tool = KeyedToolRunner()

    def xcode(self, dir: String, fixture: String) raises:
        """An Xcode at the host path `dir` whose version list is the fixture `fixture`."""
        put_bytes(self.dir, dir + "/Contents/version.plist", fixture_bytes("xcode/" + fixture))

    def selects(self, dir: String):
        """`xcode-select -p` answers with the developer directory `dir`."""
        self.tool.always(XCODE_SELECT, args("-p"), success(dir + "\n"))

    def collect(self) raises String -> Section:
        return Xcodes[KeyedToolRunner, HostPlists](
            self.tool.copy(), HostPlists(HostRoot.at(self.dir)), HostRoot.at(self.dir)
        ).collect(_look())

    def failure(self) raises -> String:
        try:
            _ = self.collect()
        except e:
            return e.copy()
        raise Error("the collector succeeded, a failure was expected")

    def selects_calls(self) -> List[List[String]]:
        var out = List[List[String]]()
        var calls = self.tool.calls_of(XCODE_SELECT)
        for i in range(len(calls)):
            out.append(calls[i].args.copy())
        return out^


def _look() -> Look:
    return Look(LinuxScope(LinuxScope.SECURITY), List[String]())


def _xcode(version: String, build: String, path: String, selected: Bool, foreign: Bool) -> InstalledXcode:
    return new_xcode(version, build, path, selected, foreign)


def _section(var xcodes: List[InstalledXcode]) -> Section:
    var section = Section.empty()
    section.xcodes = xcodes^
    return section^


def _one(var xcode: InstalledXcode) -> List[InstalledXcode]:
    var out = List[InstalledXcode]()
    out.append(xcode^)
    return out^


def _is_empty(section: Section) -> Bool:
    return len(section.xcodes) == 0 and section.unparsed == 0


# Proves the collector's name, which a failed look's reason starts with, and that the one over the host's own program, lists and
# files is built. Catches a renamed collector.
def test_the_collector_is_named_xcode_and_is_built_over_the_host() raises:
    assert_equal(xcodes_at_host().name(), "xcode")


# Proves two Xcodes are reported in name order with their version and build, the one `xcode-select -p` names is the selected one,
# and `-p` is the only call made. Catches Xcodes listed in directory order, or none flagged selected.
def test_two_xcodes_are_reported_and_the_selected_one_is_flagged() raises:
    var mac = _Mac("look_xcode_two")
    mac.xcode("/Applications/Xcode-27.2.app", "version-27.2.plist")
    mac.xcode("/Applications/Xcode-26.3.app", "version-26.3.plist")
    mac.selects(DEVELOPER_27)
    var expected = List[InstalledXcode]()
    expected.append(_xcode("26.3", "17C52", "/Applications/Xcode-26.3.app", False, False))
    expected.append(_xcode("27.2", "27B52", "/Applications/Xcode-27.2.app", True, False))
    assert_true(section_eq(mac.collect(), _section(expected^)))
    assert_true(mac.selects_calls() == [args("-p")])


# Proves a directory not named `Xcode-<version>.app` is reported and flagged foreign, whether it holds the version of another
# directory's name or not, while the one named for its version is not. Catches an Xcode a person put there offered to a run's removal.
def test_a_directory_not_named_for_its_version_is_foreign() raises:
    var mac = _Mac("look_xcode_foreign")
    mac.xcode("/Applications/Xcode.app", "version-27.2.plist")
    mac.xcode("/Applications/Xcode-beta.app", "version-27.2.plist")
    mac.xcode("/Applications/Xcode-27.2.app", "version-27.2.plist")
    mac.tool.always(XCODE_SELECT, args("-p"), exited(2, "", ""))
    var expected = List[InstalledXcode]()
    expected.append(_xcode("27.2", "27B52", "/Applications/Xcode-27.2.app", False, False))
    expected.append(_xcode("27.2", "27B52", "/Applications/Xcode-beta.app", False, True))
    expected.append(_xcode("27.2", "27B52", "/Applications/Xcode.app", False, True))
    assert_true(section_eq(mac.collect(), _section(expected^)))


# Proves a Mac with no Xcode, with no `/Applications`, or with only a file named like one has none to report and `xcode-select` is
# not run. Catches a program run on a Mac with no Xcode.
def test_a_mac_with_no_xcode_reports_none_and_runs_nothing() raises:
    var mac = _Mac("look_xcode_none")
    assert_true(_is_empty(mac.collect()))
    put_empty(mac.dir, "/Applications/Xcode-1.app")
    assert_true(_is_empty(mac.collect()))
    assert_equal(len(mac.selects_calls()), 0)


# Proves `xcode-select -p` exiting 2 (no developer directory is set) selects none. Catches exit 2 taken as a failure.
def test_no_developer_directory_selects_none() raises:
    var mac = _Mac("look_xcode_exit2")
    mac.xcode("/Applications/Xcode-27.2.app", "version-27.2.plist")
    mac.tool.always(XCODE_SELECT, args("-p"), exited(2, "", "xcode-select: error: no developer tools\n"))
    assert_true(
        section_eq(
            mac.collect(), _section(_one(_xcode("27.2", "27B52", "/Applications/Xcode-27.2.app", False, False)))
        )
    )


# Proves the Command Line Tools' directory, and an empty answer, select no Xcode. Catches the tools taken for an Xcode.
def test_the_command_line_tools_select_none() raises:
    var mac = _Mac("look_xcode_clt")
    mac.xcode("/Applications/Xcode-27.2.app", "version-27.2.plist")
    var none = _xcode("27.2", "27B52", "/Applications/Xcode-27.2.app", False, False)
    mac.selects("/Library/Developer/CommandLineTools")
    assert_true(section_eq(mac.collect(), _section(_one(none.copy()))))
    mac.tool.always(XCODE_SELECT, args("-p"), success(""))
    assert_true(section_eq(mac.collect(), _section(_one(none^))))


# Proves a developer directory is under an Xcode only past a `/`: the directory of `/Applications/Xcode-27.2.app.old` does not select
# `/Applications/Xcode-27.2.app`, and the Xcode's own directory does. Catches a prefix match without the separator.
def test_a_directory_that_only_starts_with_the_path_does_not_select_it() raises:
    var mac = _Mac("look_xcode_prefix")
    mac.xcode("/Applications/Xcode-27.2.app", "version-27.2.plist")
    mac.selects("/Applications/Xcode-27.2.app.old/Contents/Developer")
    var not_selected = _xcode("27.2", "27B52", "/Applications/Xcode-27.2.app", False, False)
    assert_true(section_eq(mac.collect(), _section(_one(not_selected^))))
    mac.selects("/Applications/Xcode-27.2.app")
    var selected = _xcode("27.2", "27B52", "/Applications/Xcode-27.2.app", True, False)
    assert_true(section_eq(mac.collect(), _section(_one(selected^))))


# Proves `xcode-select` exiting with another code, or not starting, fails the collector with the step's reason. Catches a failure
# read as no selection.
def test_a_failing_xcode_select_fails_the_collector() raises:
    var mac = _Mac("look_xcode_select_fails")
    mac.xcode("/Applications/Xcode-27.2.app", "version-27.2.plist")
    mac.tool.then(XCODE_SELECT, args("-p"), exited(1, "", "xcode-select: bad\nmore\n"))
    assert_equal(mac.failure(), "xcode-select -p failed with exit code 1: xcode-select: bad")
    mac.tool.then_failure(XCODE_SELECT, args("-p"), ToolFailure.spawn("no such file"))
    assert_equal(mac.failure(), "xcode-select -p could not be run: no such file")


# Proves a version list that is not a property list fails the collector with the port's reason, never a clean answer. Catches a
# clean answer for an Xcode whose list cannot be read.
def test_an_unreadable_version_list_fails_the_collector() raises:
    var mac = _Mac("look_xcode_garbage")
    mac.xcode("/Applications/Xcode-27.2.app", "garbage.bin")
    mac.selects(DEVELOPER_27)
    assert_equal(
        mac.failure(), "/Applications/Xcode-27.2.app/Contents/version.plist is not a property list"
    )


# Proves an Xcode with no version list fails the collector naming the file. Catches an Xcode with no version reported.
def test_a_missing_version_list_fails_the_collector() raises:
    var mac = _Mac("look_xcode_missing")
    mkdir_p(join(mac.dir, "Applications/Xcode-27.2.app"))
    assert_equal(mac.failure(), "/Applications/Xcode-27.2.app/Contents/version.plist is missing")


# Proves a version list with no build, and one whose version is not a string, fail the collector naming the file and the key.
# Catches a key read as empty.
def test_a_version_list_without_a_text_key_fails_the_collector() raises:
    var mac = _Mac("look_xcode_keys")
    mac.xcode("/Applications/Xcode-27.2.app", "version-no-build.plist")
    assert_equal(
        mac.failure(), "/Applications/Xcode-27.2.app/Contents/version.plist has no ProductBuildVersion"
    )
    mac.xcode("/Applications/Xcode-27.2.app", "version-integer.plist")
    assert_equal(
        mac.failure(), "/Applications/Xcode-27.2.app/Contents/version.plist has no CFBundleShortVersionString"
    )


# Proves more Xcodes than a report holds fail the collector before any list is read and before `xcode-select` is run. Catches a
# partial list reported, which the coordinator would read as an Xcode missing.
def test_seven_xcodes_fail_the_collector_before_reading_anything() raises:
    var dir = scratch("look_xcode_seven")
    for n in range(1, 8):
        mkdir_p(join(dir, "Applications/Xcode-" + String(n) + ".app"))
    var plists = RecordingPlists()
    var tool = KeyedToolRunner()
    var failure = String()
    try:
        _ = Xcodes[KeyedToolRunner, RecordingPlists](tool.copy(), plists.copy(), HostRoot.at(dir)).collect(_look())
    except e:
        failure = e.copy()
    assert_equal(failure, "7 Xcodes are in /Applications, more than 6")
    assert_equal(len(plists.asked.lines()), 0)
    assert_equal(len(tool.calls()), 0)


# Proves six Xcodes, as many as a report holds, are all reported, each read and flagged foreign when its directory is not named for
# its version. Catches the bound off by one.
def test_six_xcodes_are_all_reported() raises:
    var mac = _Mac("look_xcode_six")
    var expected = List[InstalledXcode]()
    for n in range(1, 7):
        var path = "/Applications/Xcode-" + String(n) + ".app"
        mac.xcode(path, "version-27.2.plist")
        expected.append(_xcode("27.2", "27B52", path, False, True))
    mac.selects("/Library/Developer/CommandLineTools")
    assert_true(section_eq(mac.collect(), _section(expected^)))
    assert_true(mac.selects_calls() == [args("-p")])


# Proves an `/Applications` that cannot be listed fails the collector naming it, and `xcode-select` is not run. Catches an unlistable
# directory read as no Xcode.
def test_an_applications_that_cannot_be_listed_fails_the_collector() raises:
    var mac = _Mac("look_xcode_applications_file")
    put_empty(mac.dir, "/Applications")
    assert_equal(mac.failure(), "/Applications could not be read: " + IoError.os(20).message)
    assert_equal(len(mac.selects_calls()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
