# =============================================================================
# test_look_macos.mojo -- the collector `macos` of the maintenance look: over a scripted `sw_vers`, `ioreg` and `softwareupdate`,
# what it reports of the Mac and which macOS updates are due, which programs it runs, and why it fails.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_macos_tests.rs (six tests). Files read, staged by the BUCK `test_data` of this
# file: `fixtures/maintenance/{mac,softwareupdate}/*.txt` from //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: the four scripted programs of the Rust (one `FakeLaunchctl` each) are one `KeyedToolRunner` answering
# by program and exact arguments, so the calls of each program are read with `calls_of`; the due items and the section are
# compared by encoding.
#
# Tests:
#   test_the_newest_major_upgrade_is_always_reported_after_the_minor_update  -- the host's name, version, build and serial, the
#       minor update then the newest major upgrade due, and each program called once with its arguments and deadline. Catches a
#       collector that leaves the major upgrade out, or never asks for the full installers.
#   test_a_major_upgrade_only_a_full_installer_offers_is_reported  -- `--list` with nothing and an installer of 27: due alone, named
#       by the installer's title. Catches a major upgrade missed when `--list` has none.
#   test_an_update_only_the_full_installer_listing_names_is_reported  -- an update the second listing alone names is due. Catches the
#       updates of the second listing dropped.
#   test_the_unknown_lines_of_both_listings_are_counted  -- the lines no parser knew, of both listings, added up. Catches the second
#       listing's count dropped.
#   test_a_listing_that_times_out_or_fails_fails_the_collector  -- a `--list` that does not finish fails naming the step and the
#       full installers are not asked for; a failing full listing fails; one that does not finish fails. Catches a hung listing
#       read as nothing due.
#   test_the_host_facts_that_cannot_be_read_fail_the_collector  -- a failing `sw_vers`, one with no version, an `ioreg` with no
#       serial and one that does not finish each fail with their reason, before any listing. Catches a Mac reported with no version
#       or serial.
#   test_sw_vers_is_read_by_its_keys  -- the keys, whatever the white space, and a key it lacks is empty. Catches a value taken by
#       position.
#   test_the_collector_is_named_macos_and_runs_the_macs_programs  -- the name, the programs and the deadlines. Catches a changed
#       program or deadline.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_mac.mac import IOREG, TOOL_DEADLINE_SECS, ioreg_args
from hostkeeper_proto.agent_maintenance import DueItem, MaintenanceKind

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section
from hostkeeper_daemon_maintenance.collect_proto import new_due, new_host
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_macos import MACOS_NAME, Macos, macos_at_host, parse_sw_vers
from hostkeeper_daemon_maintenance.mac_tools import LIST_DEADLINE_SECS, LOOK_DEADLINE_SECS, SOFTWAREUPDATE, SW_VERS
from hostkeeper_daemon_maintenance.testing_look import section_eq
from hostkeeper_daemon_maintenance.testing_mac import fixture_text
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, args, exited, success
from hostkeeper_daemon_maintenance.tool_runner import ToolCall, ToolFailure


def _look() -> Look:
    return Look(LinuxScope(LinuxScope.SECURITY), List[String]())


def _scripted(sw_vers: String, list: String, full: String) raises -> KeyedToolRunner:
    """The scripted programs of a Mac: `sw_vers` writes `sw_vers`, `ioreg` the fixture, and the two listings `list` and `full`."""
    var tool = KeyedToolRunner()
    tool.always(SW_VERS, List[String](), success(sw_vers))
    tool.always(IOREG, ioreg_args(), success(fixture_text("mac/ioreg.txt")))
    tool.always(SOFTWAREUPDATE, args("--list"), success(list))
    tool.always(SOFTWAREUPDATE, args("--list-full-installers"), success(full))
    return tool^


def _sw_vers_26() raises -> String:
    return fixture_text("mac/sw_vers_macos26.txt")


def _major() raises -> String:
    return fixture_text("softwareupdate/macos26_list_major.txt")


def _full() raises -> String:
    return fixture_text("softwareupdate/macos26_full_installers.txt")


def _collect(tool: KeyedToolRunner) raises String -> Section:
    return Macos[KeyedToolRunner](tool.copy()).collect(_look())


def _failure(tool: KeyedToolRunner) raises -> String:
    try:
        _ = _collect(tool)
    except e:
        return e.copy()
    raise Error("the collector succeeded, a failure was expected")


def _host() -> Section:
    var section = Section.empty()
    section.host = new_host("macOS", "26.6", "25G62", "H7K2XQ9WLM")
    return section^


def _macos(to: String, label: String) -> DueItem:
    return new_due(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS), "26.6", to, True, label, False)


def _calls(program: String, deadline: UInt64, *lists: List[String]) -> List[ToolCall]:
    var out = List[ToolCall]()
    for i in range(len(lists)):
        out.append(ToolCall(program, lists[i].copy(), deadline))
    return out^


# Proves a Mac of macOS 26 whose `softwareupdate --list` names a minor update and a major upgrade reports `macOS`, its version,
# build and serial, lists the full installers too, and reports the minor update due and then the newest major upgrade, with no
# setting of its own: whether the major upgrade counts is the coordinator's, by the group. Catches a collector that leaves the major
# upgrade out of the report, or never asks for the full installers, so a group that allows a major upgrade never has one due.
def test_the_newest_major_upgrade_is_always_reported_after_the_minor_update() raises:
    var tool = _scripted(_sw_vers_26(), _major(), _full())
    var section = _collect(tool)
    var expected = _host()
    expected.due.append(_macos("26.7", "macOS Tahoe 26.7-25H62"))
    expected.due.append(_macos("27.1", "macOS 27.1-26B70"))
    assert_true(section_eq(section, expected))
    assert_true(tool.calls_of(SOFTWAREUPDATE) == _calls(SOFTWAREUPDATE, LIST_DEADLINE_SECS, args("--list"), args("--list-full-installers")))
    assert_true(tool.calls_of(IOREG) == _calls(IOREG, TOOL_DEADLINE_SECS, ioreg_args()))
    assert_true(tool.calls_of(SW_VERS) == _calls(SW_VERS, LOOK_DEADLINE_SECS, List[String]()))


# Proves a major upgrade offered only by `--list-full-installers` (the `--list` of a Mac that has its newest minor update) is
# reported due alone, named by the installer's title. Catches a major upgrade missed when `--list` names none.
def test_a_major_upgrade_only_a_full_installer_offers_is_reported() raises:
    var tool = _scripted(_sw_vers_26(), fixture_text("softwareupdate/macos26_list_none.txt"), _full())
    var expected = _host()
    expected.due.append(_macos("27.1", "macOS 27.1"))
    assert_true(section_eq(_collect(tool), expected))


# Proves an update that only the `--list-full-installers` output names (its text in the form of `--list`, with the `--list` of the Mac
# naming none) is reported due as one from `--list` is. Catches the updates of the second listing dropped when the first has none.
def test_an_update_only_the_full_installer_listing_names_is_reported() raises:
    var tool = _scripted(_sw_vers_26(), fixture_text("softwareupdate/macos26_list_none.txt"), _major())
    var expected = _host()
    expected.due.append(_macos("26.7", "macOS Tahoe 26.7-25H62"))
    expected.due.append(_macos("27.1", "macOS 27.1-26B70"))
    assert_true(section_eq(_collect(tool), expected))


# Proves the lines no parser knew, of both listings, are added up in the section. Catches the count of the second listing dropped.
def test_the_unknown_lines_of_both_listings_are_counted() raises:
    var tool = _scripted(_sw_vers_26(), fixture_text("softwareupdate/macos27_list_unknown_line.txt"), "Something new\n")
    assert_equal(_collect(tool).unparsed, 5)


# Proves a `softwareupdate --list` that does not finish by its deadline fails the collector, naming the step, and the full
# installers are not asked for; a failing full listing fails it too, and so does one that does not finish by its deadline. Catches a
# hung listing read as nothing due.
def test_a_listing_that_times_out_or_fails_fails_the_collector() raises:
    var tool = _scripted(_sw_vers_26(), _major(), _full())
    tool.always_failure(SOFTWAREUPDATE, args("--list"), ToolFailure.timed_out())
    assert_equal(_failure(tool), "softwareupdate --list did not finish within its deadline")
    assert_equal(len(tool.calls_of(SOFTWAREUPDATE)), 1)

    tool = _scripted(_sw_vers_26(), _major(), _full())
    tool.always(SOFTWAREUPDATE, args("--list-full-installers"), exited(1, "", "Network unavailable\n"))
    assert_equal(_failure(tool), "softwareupdate --list-full-installers failed with exit code 1: Network unavailable")

    tool = _scripted(_sw_vers_26(), _major(), _full())
    tool.always_failure(SOFTWAREUPDATE, args("--list-full-installers"), ToolFailure.timed_out())
    assert_equal(_failure(tool), "softwareupdate --list-full-installers did not finish within its deadline")


# Proves a `sw_vers` that fails or names no version, and an `ioreg` that fails or names no serial, each fail the collector with
# its reason, before any listing. Catches a Mac reported with no version, or no serial.
def test_the_host_facts_that_cannot_be_read_fail_the_collector() raises:
    var tool = _scripted(_sw_vers_26(), _major(), _full())
    tool.always(SW_VERS, List[String](), exited(1, "", "sw_vers: broken\n"))
    assert_equal(_failure(tool), "sw_vers failed with exit code 1: sw_vers: broken")

    tool = _scripted("BuildVersion:\t25G62\n", _major(), _full())
    assert_equal(_failure(tool), "sw_vers named no ProductVersion")

    tool = _scripted(_sw_vers_26(), _major(), _full())
    tool.always(IOREG, ioreg_args(), success("    \"IOPlatformUUID\" = \"x\"\n"))
    assert_equal(_failure(tool), "ioreg output has no IOPlatformSerialNumber")

    tool = _scripted(_sw_vers_26(), _major(), _full())
    tool.always_failure(IOREG, ioreg_args(), ToolFailure.timed_out())
    assert_equal(_failure(tool), "ioreg did not finish within its deadline")
    assert_equal(len(tool.calls_of(SOFTWAREUPDATE)), 0)


# Proves `sw_vers` is read by its keys, whatever the white space, and a key it lacks is empty. Catches a value taken by position.
def test_sw_vers_is_read_by_its_keys() raises:
    var read = parse_sw_vers(_sw_vers_26())
    assert_equal(read[0], "26.6")
    assert_equal(read[1], "25G62")
    var one = parse_sw_vers("ProductVersion: 27.1\n")
    assert_equal(one[0], "27.1")
    assert_equal(one[1], "")
    var none = parse_sw_vers("")
    assert_equal(none[0], "")
    assert_equal(none[1], "")


# Proves the collector is named `macos`, which a failed look's reason starts with, and is made over the programs and deadlines the
# module names. Catches a renamed collector, or a changed program or deadline.
def test_the_collector_is_named_macos_and_runs_the_macs_programs() raises:
    assert_equal(macos_at_host().name(), "macos")
    assert_equal(MACOS_NAME, "macOS")
    assert_equal(SW_VERS, "/usr/bin/sw_vers")
    assert_equal(SOFTWAREUPDATE, "/usr/sbin/softwareupdate")
    assert_equal(IOREG, "/usr/sbin/ioreg")
    assert_equal(LIST_DEADLINE_SECS, UInt64(15 * 60))
    assert_equal(LOOK_DEADLINE_SECS, UInt64(60))
    assert_equal(TOOL_DEADLINE_SECS, UInt64(30))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
