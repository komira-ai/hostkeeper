# =============================================================================
# test_look_mac.mojo -- the collector `mac` of the maintenance look: over a scripted `fdesetup` and `pkgutil`, a fake data volume and
# a scratch directory standing for the Mac's files, FileVault's state, the authenticated restart, the free space and the Command
# Line Tools as reported, and why it fails.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_mac_tests.rs (nine tests). Files read, staged by the BUCK `test_data` of this
# file: `fixtures/maintenance/mac/{fdesetup_*,pkgutil_clt}.txt` from //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: the two scripted programs are one `KeyedToolRunner` answering by program and exact arguments; the data
# volume is a `FixedSpace`; the reason of a `statvfs` that fails is komira's errno text after `statvfs of <path> failed: `, which
# the test reads from komira's own call.
#
# Tests:
#   test_filevault_on_with_authrestart_is_reported_exactly  -- FileVault on, authenticated restart, the free bytes, the receipt, its
#       compiler and its version; the calls in order. Catches a fact read from the wrong program.
#   test_filevault_off_without_authrestart_is_reported_exactly  -- off, no restart, no receipt (exit 1), no compiler: no tools and
#       no version. Catches a version kept without a receipt.
#   test_tools_on_disk_without_a_receipt_are_files_alone  -- the compiler on disk, no receipt. Catches the files fact lost.
#   test_each_filevault_state_is_read  -- on, off, encrypting, decrypting, deferred, none; a conversion winning over the line
#       before it. Catches a conversion read as on.
#   test_unknown_fdesetup_answers_are_counted  -- an unknown line counted, no state line unspecified, the three answers of
#       `supportsauthrestart`, and both counts in a section. Catches an unknown answer read as a yes.
#   test_what_cannot_be_read_fails_the_collector  -- each failing program or volume fails with its reason and the later programs
#       are not run. Catches a failure read as a fact.
#   test_the_receipt_version_is_cut_to_its_bound  -- a version over 64 bytes is cut to 64. Catches a text over the wire's bound.
#   test_statvfs_reads_a_volume_and_names_a_missing_one  -- a scratch directory has free space, a missing path fails naming it, the
#       data volume is `/System/Volumes/Data`. Catches the wrong volume.
#   test_the_collector_is_named_mac_and_runs_the_macs_programs  -- the name and the programs. Catches a renamed collector.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from libc.path_calls import statvfs

from hostkeeper_proto.agent_maintenance import CommandLineToolsState, FileVaultState, MacUpdateFacts, UpdateAccountState
from hostkeeper_steps._sys import join

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_mac import (
    DATA_VOLUME,
    FDESETUP,
    MacReadiness,
    Statvfs,
    mac_readiness_at_host,
    parse_fdesetup_status,
    parse_supportsauthrestart,
)
from hostkeeper_daemon_maintenance.mac_tools import CLANG, CLT_PACKAGE, PKGUTIL
from hostkeeper_daemon_maintenance.report_bounds import MAX_MAC_TEXT
from hostkeeper_daemon_maintenance.testing_look import mac_eq, put_empty, repeat, scratch, section_eq
from hostkeeper_daemon_maintenance.testing_mac import FixedSpace, fixture_text, section_of_mac
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, args, exited, success
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure

comptime FREE: UInt64 = 123_456_789_012
"""The free bytes the fake data volume reports."""
comptime _VERSION = "26.4.0.0.1.1771234567"

comptime OFF = FileVaultState.FILE_VAULT_STATE_OFF
comptime ON = FileVaultState.FILE_VAULT_STATE_ON
comptime ENCRYPTING = FileVaultState.FILE_VAULT_STATE_ENCRYPTING
comptime DECRYPTING = FileVaultState.FILE_VAULT_STATE_DECRYPTING
comptime UNSPECIFIED = FileVaultState.FILE_VAULT_STATE_UNSPECIFIED


def _pkg_info_args() -> List[String]:
    return args(String("--pkg-info=") + CLT_PACKAGE)


def _look() -> Look:
    return Look(LinuxScope(LinuxScope.SECURITY), List[String]())


struct _Mac(Movable):
    """The scripted programs and files of a Mac: `fdesetup status` writes `status`, `supportsauthrestart` writes `authrestart`, and
    `pkgutil` knows the tools' receipt; the compiler is on disk when `clang` is."""

    var tool: KeyedToolRunner
    var dir: String

    def __init__(out self, name: String, status: String, authrestart: String, clang: Bool) raises:
        self.tool = KeyedToolRunner()
        self.dir = scratch(name)
        self.tool.always(FDESETUP, args("status"), success(status))
        self.tool.always(FDESETUP, args("supportsauthrestart"), success(authrestart))
        self.tool.always(PKGUTIL, _pkg_info_args(), success(fixture_text("mac/pkgutil_clt.txt")))
        if clang:
            put_empty(self.dir, CLANG)

    def collect_with(self, space: FixedSpace) raises String -> Section:
        return MacReadiness[KeyedToolRunner, FixedSpace](self.tool.copy(), space.copy(), HostRoot.at(self.dir)).collect(_look())

    def collect(self) raises String -> Section:
        return self.collect_with(FixedSpace(FREE))

    def failure_with(self, space: FixedSpace) raises -> String:
        try:
            _ = self.collect_with(space)
        except e:
            return e.copy()
        raise Error("the collector succeeded, a failure was expected")

    def failure(self) raises -> String:
        return self.failure_with(FixedSpace(FREE))


def _tools(receipt: Bool, files: Bool, version: String) -> CommandLineToolsState:
    return CommandLineToolsState(receipt, files, version)


def _facts(filevault: Int, authrestart: Bool, tools: CommandLineToolsState) -> MacUpdateFacts:
    return MacUpdateFacts(
        FileVaultState(filevault),
        authrestart,
        Optional[UInt64](FREE),
        Optional[UpdateAccountState](),
        Optional[CommandLineToolsState](tools.copy()),
        List[String](),
    )


def _the_calls(tool: KeyedToolRunner, program: String) -> List[List[String]]:
    var out = List[List[String]]()
    var calls = tool.calls_of(program)
    for i in range(len(calls)):
        out.append(calls[i].args.copy())
    return out^


# Proves a Mac with FileVault on that supports an authenticated restart, the tools' receipt and their compiler reports exactly that,
# the free bytes the data volume gives, and the receipt's version; no host fact and nothing due. Catches a fact read from the wrong
# program.
def test_filevault_on_with_authrestart_is_reported_exactly() raises:
    var mac = _Mac("look_mac_on", fixture_text("mac/fdesetup_on.txt"), "true\n", True)
    var expected = section_of_mac(Optional[MacUpdateFacts](_facts(ON, True, _tools(True, True, _VERSION))))
    assert_true(section_eq(mac.collect(), expected))
    assert_true(_the_calls(mac.tool, FDESETUP) == [args("status"), args("supportsauthrestart")])
    assert_true(_the_calls(mac.tool, PKGUTIL) == [_pkg_info_args()])


# Proves a Mac with FileVault off and no authenticated restart reports both off; a Mac with no receipt (`pkgutil` exits 1) and no
# compiler reports no tools and no version. Catches a version kept when there is no receipt.
def test_filevault_off_without_authrestart_is_reported_exactly() raises:
    var mac = _Mac("look_mac_off", fixture_text("mac/fdesetup_off.txt"), "false\n", False)
    mac.tool.always(
        PKGUTIL,
        _pkg_info_args(),
        exited(1, "", "No receipt for 'com.apple.pkg.CLTools_Executables' found at '/'.\n"),
    )
    var expected = section_of_mac(Optional[MacUpdateFacts](_facts(OFF, False, _tools(False, False, ""))))
    assert_true(section_eq(mac.collect(), expected))


# Proves the compiler on disk without a receipt is reported as files and no receipt. Catches the files fact lost with the receipt.
def test_tools_on_disk_without_a_receipt_are_files_alone() raises:
    var mac = _Mac("look_mac_files", fixture_text("mac/fdesetup_off.txt"), "false\n", True)
    mac.tool.always(PKGUTIL, _pkg_info_args(), exited(1, "", ""))
    var expected = section_of_mac(Optional[MacUpdateFacts](_facts(OFF, False, _tools(False, True, ""))))
    assert_true(section_eq(mac.collect(), expected))


# Proves each state `fdesetup status` writes is read, a conversion winning over the line before it, and the deferred enablement's
# lines known. Catches a conversion read as on.
def test_each_filevault_state_is_read() raises:
    var texts = [
        fixture_text("mac/fdesetup_on.txt"),
        fixture_text("mac/fdesetup_off.txt"),
        fixture_text("mac/fdesetup_encrypting.txt"),
        fixture_text("mac/fdesetup_decrypting.txt"),
        fixture_text("mac/fdesetup_deferred.txt"),
        String(""),
    ]
    var states = [ON, OFF, ENCRYPTING, DECRYPTING, OFF, UNSPECIFIED]
    for i in range(len(texts)):
        var read = parse_fdesetup_status(texts[i])
        assert_equal(read[0], states[i], texts[i])
        assert_equal(read[1], UInt32(0), texts[i])
    var first = parse_fdesetup_status("Decryption in progress: 3\nFileVault is On.\n")
    assert_equal(first[0], DECRYPTING)
    assert_equal(first[1], UInt32(0))


# Proves a line `fdesetup` writes that is not known is counted, and with no state line the state is unspecified; an answer of
# `supportsauthrestart` that is neither `true` nor `false` is counted and read as no. Catches an unknown answer read as a yes.
def test_unknown_fdesetup_answers_are_counted() raises:
    var maybe = parse_fdesetup_status("FileVault is maybe.\n")
    assert_equal(maybe[0], UNSPECIFIED)
    assert_equal(maybe[1], UInt32(1))
    var other = parse_fdesetup_status("FileVault is On.\nSomething else.\n")
    assert_equal(other[0], ON)
    assert_equal(other[1], UInt32(1))
    var yes = parse_supportsauthrestart("true")
    assert_true(yes[0] and yes[1] == 0)
    var no = parse_supportsauthrestart(" false\n")
    assert_true(not no[0] and no[1] == 0)
    var odd = parse_supportsauthrestart("yes\n")
    assert_true(not odd[0] and odd[1] == 1)

    var mac = _Mac("look_mac_unknown", "FileVault is maybe.\n", "yes\n", False)
    var section = mac.collect()
    assert_equal(section.unparsed, UInt32(2))
    assert_equal(section.mac.value().filevault.value, UNSPECIFIED)
    assert_true(not section.mac.value().authrestart_supported)


# Proves an `fdesetup` that fails or does not finish by its deadline, a `pkgutil` that does not run, and a data volume whose free
# space cannot be read each fail the collector with its reason, and the programs after the failure are not run. Catches a failure
# read as a fact.
def test_what_cannot_be_read_fails_the_collector() raises:
    var mac = _Mac("look_mac_fail_status", fixture_text("mac/fdesetup_on.txt"), "true\n", True)
    mac.tool.always(FDESETUP, args("status"), exited(1, "", "Error: not root\n"))
    assert_equal(mac.failure(), "fdesetup status failed with exit code 1: Error: not root")

    mac = _Mac("look_mac_fail_authrestart", fixture_text("mac/fdesetup_on.txt"), "true\n", True)
    mac.tool.always_failure(FDESETUP, args("supportsauthrestart"), ToolFailure.timed_out())
    assert_equal(mac.failure(), "fdesetup supportsauthrestart did not finish within its deadline")

    mac = _Mac("look_mac_fail_space", fixture_text("mac/fdesetup_on.txt"), "true\n", True)
    assert_equal(
        mac.failure_with(FixedSpace(0, Optional[String]("statvfs of /System/Volumes/Data failed: gone"))),
        "statvfs of /System/Volumes/Data failed: gone",
    )
    assert_equal(len(mac.tool.calls_of(PKGUTIL)), 0)

    mac = _Mac("look_mac_fail_pkgutil", fixture_text("mac/fdesetup_on.txt"), "true\n", True)
    mac.tool.always_failure(PKGUTIL, _pkg_info_args(), ToolFailure.spawn("no such file"))
    assert_equal(mac.failure(), "pkgutil --pkg-info could not be run: no such file")


# Proves a receipt's version longer than the wire's bound is cut to it. Catches a text over the wire's bound, which the report check
# would refuse whole.
def test_the_receipt_version_is_cut_to_its_bound() raises:
    var mac = _Mac("look_mac_long_version", fixture_text("mac/fdesetup_on.txt"), "true\n", False)
    var long = repeat("9", MAX_MAC_TEXT + 5)
    mac.tool.always(PKGUTIL, _pkg_info_args(), success("version: " + long + "\n"))
    var tools = mac.collect().mac.value().command_line_tools.value().copy()
    assert_equal(tools.version, repeat("9", MAX_MAC_TEXT))


# Proves the free space of a real directory is read through `statvfs`, and a path that is not there fails, naming it; the data
# volume is the Mac's. Catches the wrong volume, or a failure with no path.
def test_statvfs_reads_a_volume_and_names_a_missing_one() raises:
    var dir = scratch("look_mac_statvfs")
    _ = Statvfs.at(dir).free_bytes()
    var missing = join(dir, "missing")
    var why = String()
    try:
        _ = statvfs(missing)
    except e:
        why = String(e)
    var failure = String()
    try:
        _ = Statvfs.at(missing).free_bytes()
    except e:
        failure = e.copy()
    assert_equal(failure, "statvfs of " + missing + " failed: " + why)
    assert_true(why.byte_length() > 0)
    assert_equal(Statvfs.data_volume().path, "/System/Volumes/Data")
    assert_equal(DATA_VOLUME, "/System/Volumes/Data")


# Proves the collector is named `mac`, which a failed look's reason starts with, and is made over the programs the module names.
# Catches a renamed collector, or a changed program.
def test_the_collector_is_named_mac_and_runs_the_macs_programs() raises:
    assert_equal(mac_readiness_at_host().name(), "mac")
    assert_equal(FDESETUP, "/usr/bin/fdesetup")
    assert_equal(PKGUTIL, "/usr/sbin/pkgutil")
    assert_equal(CLANG, "/Library/Developer/CommandLineTools/usr/bin/clang")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
