# =============================================================================
# test_xcode_clt.mojo -- the Command Line Tools of a Mac: the programs as scripted ports that count their calls, a scripted disk
# behind the file port and a marker file in the scratch directory.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/xcode_clt_tests.rs: the exact arguments of each step, the label chosen, the look's three
# ways to find the tools and the errors, reasons by equality. Where the Rust ran a closure as a program (the marker's removal), a
# witness program does the same.
# =============================================================================

from runtime_paths import test_tmpdir
from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_mac.say import KeptSay
from hostkeeper_daemon_mac.testing import output
from hostkeeper_daemon_mac.xcode_clt import (
    CLANG,
    CommandLineTools,
    FileCheck,
    HostFiles,
    MAX_PREREQUISITE_REASON,
    at_host,
    compare_dotted,
    cut,
    highest_label,
    is_xcode,
    tools_version,
    version_of,
)
from hostkeeper_launchd.launchctl import Launchctl, LaunchctlError, LaunchctlOutput
from hostkeeper_launchd.testing import FakeLaunchctl, words
from hostkeeper_steps._sys import join, lstat, mkdir, read_file, symlink, unlink, write_atomic
from hostkeeper_steps.fakes import scratch
from sync import SpinMutex

comptime INFO = "package-id: com.apple.pkg.CLTools_Executables\nversion: 15.3.0.0.1.1708646388\nvolume: /\n"
comptime VERSION = "15.3.0.0.1.1708646388"
comptime SW_VERS_OUT = "ProductName:\t\tmacOS\nProductVersion:\t\t15.1\nBuildVersion:\t\t24B83\n"
comptime XCODE_DIR = "/Applications/Xcode.app/Contents/Developer"
comptime NONE_OFFERED = "softwareupdate --list offered no Command Line Tools for Xcode"
comptime PKG_INFO = "--pkg-info=com.apple.pkg.CLTools_Executables"


struct _Disk(Movable):
    var lock: SpinMutex
    var files: List[String]
    var asked: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.files = List[String]()
        self.asked = List[String]()


struct Disk(FileCheck, Copyable, Movable):
    """A scripted disk: the paths that are files, and every path asked about, in order."""

    var _state: ArcPointer[_Disk]

    def __init__(out self):
        self._state = ArcPointer[_Disk](_Disk())

    def put(self, path: String):
        self._state[].files.append(path.copy())

    def asked(self) -> List[String]:
        return self._state[].asked.copy()

    def is_file(self, path: String) -> Bool:
        self._state[].asked.append(path.copy())
        for i in range(len(self._state[].files)):
            if self._state[].files[i] == path:
                return True
        return False


struct _Witnessed(Movable):
    var lock: SpinMutex
    var calls: Int
    var marker_there: Bool

    def __init__(out self):
        self.lock = SpinMutex()
        self.calls = 0
        self.marker_there = False


struct Witness(Launchctl, Copyable, Movable):
    """A program that, when it is run, looks whether the marker is there and, by its mode, takes the marker away or puts a directory in
    the marker's place."""

    comptime LOOKS = 0
    comptime REMOVES = 1
    comptime REPLACES = 2
    var marker: String
    var mode: Int
    var _state: ArcPointer[_Witnessed]

    def __init__(out self, marker: String, mode: Int):
        self.marker = marker.copy()
        self.mode = mode
        self._state = ArcPointer[_Witnessed](_Witnessed())

    def calls(self) -> Int:
        return self._state[].calls

    def marker_there(self) -> Bool:
        return self._state[].marker_there

    def run(self, args: List[String]) raises LaunchctlError -> LaunchctlOutput:
        self._state[].calls += 1
        try:
            self._state[].marker_there = Bool(lstat(self.marker))
            if self.mode != Self.LOOKS:
                unlink(self.marker)
            if self.mode == Self.REPLACES:
                mkdir(self.marker)
        except e:
            raise LaunchctlError.spawn("witness", String(e))
        return LaunchctlOutput.success("")


struct Rig(Movable):
    var pkgutil: FakeLaunchctl
    var select: FakeLaunchctl
    var xcodebuild: FakeLaunchctl
    var sw_vers: FakeLaunchctl
    var list: FakeLaunchctl
    var install: FakeLaunchctl
    var disk: Disk
    var dir: String
    var marker: String
    var say: KeptSay

    def __init__(out self, name: String) raises:
        var dir = scratch(test_tmpdir(), "xcode_clt_" + name)
        self.dir = dir.copy()
        self.marker = join(dir, "marker")
        self.pkgutil = FakeLaunchctl()
        self.select = FakeLaunchctl()
        self.xcodebuild = FakeLaunchctl()
        self.sw_vers = FakeLaunchctl()
        self.sw_vers.always(List[String](), LaunchctlOutput.success(SW_VERS_OUT))
        self.list = FakeLaunchctl()
        self.install = FakeLaunchctl()
        self.disk = Disk()
        self.say = KeptSay()

    def tools(self) -> CommandLineTools[FakeLaunchctl, Disk]:
        return CommandLineTools[FakeLaunchctl, Disk](
            self.pkgutil.copy(),
            self.select.copy(),
            self.xcodebuild.copy(),
            self.sw_vers.copy(),
            self.list.copy(),
            self.install.copy(),
            self.disk.copy(),
            self.marker,
        )

    def no_receipt(self):
        self.pkgutil.always(words(PKG_INFO), LaunchctlOutput.exit(1, "No receipt for 'com.apple.pkg.CLTools_Executables' found"))

    def selects(self, directory: String):
        self.select.always(words("-p"), LaunchctlOutput.success(directory + "\n"))

    def xcode(self, licence: Int, first_launch: Int, version: Int):
        self.xcodebuild.always(words("-license check"), output(Optional[Int](licence), "", ""))
        self.xcodebuild.always(words("-checkFirstLaunchStatus"), output(Optional[Int](first_launch), "", ""))
        self.xcodebuild.always(words("-version"), output(Optional[Int](version), "Xcode 16.1\nBuild version 16B40\n", ""))

    def present(self):
        self.pkgutil.always(words(PKG_INFO), LaunchctlOutput.success(INFO))
        self.select.always(words("-p"), LaunchctlOutput.success("/Library/Developer/CommandLineTools\n"))

    def offers(self, listing: String):
        self.list.always(words("--list"), LaunchctlOutput.success(listing))

    def installs(self, label: String):
        var args = List[String]()
        args.append("--install")
        args.append(label)
        self.install.always(args^, LaunchctlOutput.success("Done.\n"))


def _fails[T: Launchctl, F: FileCheck](tools: CommandLineTools[T, F]) -> String:
    """Why the look fails."""
    try:
        _ = tools.check()
    except e:
        return String(e)
    return "the look did not fail"


def _install_fails[T: Launchctl, F: FileCheck](tools: CommandLineTools[T, F], say: KeptSay) -> String:
    try:
        _ = tools.install(say)
    except e:
        return String(e)
    return "the install did not fail"


def _rep(text: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _label(version: String) -> String:
    return "Command Line Tools for Xcode-" + version


# --- the look with a receipt ---------------------------------------------------------------------------------------------------


# Proves a receipt and a selected developer directory are the tools, at the receipt's version, with one call to each program. Catches
# a version read from a wrong line, or a program asked twice.
def test_a_receipt_and_a_developer_directory_are_the_tools() raises:
    var rig = Rig("receipt")
    rig.present()
    var found = rig.tools().check()
    assert_equal(found.value(), VERSION)
    assert_equal(len(rig.pkgutil.calls()), 1)
    assert_equal(len(rig.select.calls()), 1)
    assert_equal(len(rig.xcodebuild.calls()), 0)
    assert_equal(len(rig.disk.asked()), 0)


# Proves a receipt with no developer directory is switched to the tools' own and looked at again, each once, and that the second
# `-p` decides. Catches a missing switch, or a switch made with no first look.
def test_a_receipt_with_no_developer_directory_is_switched_and_looked_at_again() raises:
    var rig = Rig("switch")
    rig.pkgutil.always(words(PKG_INFO), LaunchctlOutput.success(INFO))
    rig.select.then(words("-p"), LaunchctlOutput.exit(1, "xcode-select: error: no developer tools were found"))
    rig.select.then(words("-p"), LaunchctlOutput.success("/Library/Developer/CommandLineTools\n"))
    rig.select.always(words("--switch /Library/Developer/CommandLineTools"), LaunchctlOutput.success(""))
    assert_equal(rig.tools().check().value(), VERSION)
    var calls = rig.select.calls()
    assert_equal(len(calls), 3)
    assert_equal(" ".join(calls[1]), "--switch /Library/Developer/CommandLineTools")


# Proves a developer directory still missing after the switch is an error, and a switch that fails is an error naming its exit code
# and error line. Catches a package taken as installed with no directory.
def test_a_developer_directory_still_missing_after_the_switch_is_an_error() raises:
    var rig = Rig("switch_fails")
    rig.pkgutil.always(words(PKG_INFO), LaunchctlOutput.success(INFO))
    rig.select.always(words("-p"), LaunchctlOutput.exit(1, "none"))
    rig.select.always(words("--switch /Library/Developer/CommandLineTools"), LaunchctlOutput.success(""))
    assert_equal(_fails(rig.tools()), "xcode-select -p names no developer directory after its switch")
    var other = Rig("switch_refused")
    other.pkgutil.always(words(PKG_INFO), LaunchctlOutput.success(INFO))
    other.select.always(words("-p"), LaunchctlOutput.exit(1, "none"))
    other.select.always(words("--switch /Library/Developer/CommandLineTools"), LaunchctlOutput.exit(5, "denied\nmore"))
    assert_equal(_fails(other.tools()), "xcode-select --switch failed with exit code 5: denied")


# Proves a program that cannot be started, or that ran past its deadline, is an error naming the step, at each step of a look with a
# receipt. Catches a failure to run taken for an absent package.
def test_a_program_that_does_not_run_is_an_error_naming_its_step() raises:
    var rig = Rig("no_run_a")
    rig.pkgutil.then_error(words(PKG_INFO), LaunchctlError.spawn("x", "No such file"))
    assert_equal(_fails(rig.tools()), "pkgutil --pkg-info could not be run: No such file")
    var b = Rig("no_run_b")
    b.pkgutil.always(words(PKG_INFO), LaunchctlOutput.success(INFO))
    b.select.then_error(words("-p"), LaunchctlError.timed_out("-p"))
    assert_equal(_fails(b.tools()), "xcode-select -p did not finish within its deadline")
    var c = Rig("no_run_c")
    c.pkgutil.always(words(PKG_INFO), LaunchctlOutput.success(INFO))
    c.select.then(words("-p"), LaunchctlOutput.exit(1, ""))
    c.select.then_error(words("--switch /Library/Developer/CommandLineTools"), LaunchctlError.spawn("x", "gone"))
    assert_equal(_fails(c.tools()), "xcode-select --switch could not be run: gone")
    var d = Rig("no_run_d")
    d.pkgutil.always(words(PKG_INFO), LaunchctlOutput.success(INFO))
    d.select.then(words("-p"), LaunchctlOutput.exit(1, ""))
    d.select.always(words("--switch /Library/Developer/CommandLineTools"), LaunchctlOutput.success(""))
    d.select.then_error(words("-p"), LaunchctlError.timed_out("-p"))
    assert_equal(_fails(d.tools()), "xcode-select -p after its switch did not finish within its deadline")


# --- the look without a receipt ------------------------------------------------------------------------------------------------


# Proves the tools on disk with no receipt (the compiler there, `xcode-select -p` exiting 0) are present with no version, and
# nothing is asked of `xcodebuild`. Catches a look that knows only the receipt.
def test_tools_on_disk_without_a_receipt_are_present_with_no_version() raises:
    var rig = Rig("on_disk")
    rig.no_receipt()
    rig.disk.put(CLANG)
    rig.selects("/Library/Developer/CommandLineTools")
    var found = rig.tools().check()
    assert_true(Bool(found))
    assert_equal(found.value(), "")
    assert_equal(len(rig.xcodebuild.calls()), 0)
    assert_equal(len(rig.disk.asked()), 1)
    assert_equal(rig.disk.asked()[0], CLANG)


# Proves the compiler on disk is absent when `xcode-select -p` does not exit 0, and no switch is made. Catches a switch without a
# receipt.
def test_tools_on_disk_with_no_developer_directory_are_absent() raises:
    var rig = Rig("on_disk_no_dir")
    rig.no_receipt()
    rig.disk.put(CLANG)
    rig.select.always(words("-p"), LaunchctlOutput.exit(1, ""))
    assert_false(Bool(rig.tools().check()))
    assert_equal(len(rig.select.calls()), 1)


# Proves a selected Xcode whose licence is accepted and whose first launch ran is present with the first line of `xcodebuild
# -version`, the three steps in order. Catches a look that counts any selected Xcode.
def test_a_ready_selected_xcode_is_present() raises:
    var rig = Rig("ready_xcode")
    rig.no_receipt()
    rig.selects(XCODE_DIR)
    rig.xcode(0, 0, 0)
    assert_equal(rig.tools().check().value(), "Xcode 16.1")
    var calls = rig.xcodebuild.calls()
    assert_equal(len(calls), 3)
    assert_equal(" ".join(calls[0]), "-license check")
    assert_equal(" ".join(calls[1]), "-checkFirstLaunchStatus")
    assert_equal(" ".join(calls[2]), "-version")
    assert_equal(len(rig.list.calls()), 0)


# Proves a selected Xcode is absent when its licence is not accepted, its first launch did not run or it gives no version, and each
# step after the one that failed is not run.
def test_an_xcode_not_ready_is_absent() raises:
    var a = Rig("not_ready_a")
    a.no_receipt()
    a.selects(XCODE_DIR)
    a.xcode(1, 0, 0)
    assert_false(Bool(a.tools().check()))
    assert_equal(len(a.xcodebuild.calls()), 1)
    var b = Rig("not_ready_b")
    b.no_receipt()
    b.selects(XCODE_DIR)
    b.xcode(0, 1, 0)
    assert_false(Bool(b.tools().check()))
    assert_equal(len(b.xcodebuild.calls()), 2)
    var c = Rig("not_ready_c")
    c.no_receipt()
    c.selects(XCODE_DIR)
    c.xcode(0, 0, 1)
    assert_false(Bool(c.tools().check()))
    assert_equal(len(c.xcodebuild.calls()), 3)


# Proves a selected directory that is no Xcode's is absent and `xcodebuild` is never asked: the tools' own directory, an empty
# answer and a directory that only holds the word.
def test_a_selected_directory_that_is_no_xcode_is_absent() raises:
    var directories = List[String]()
    directories.append("/Library/Developer/CommandLineTools")
    directories.append("")
    directories.append("/Applications/Xcode.app/Contents/Developer/usr")
    directories.append("/Applications/Xcode.app")
    for i in range(len(directories)):
        var rig = Rig("no_xcode_" + String(i))
        rig.no_receipt()
        rig.selects(directories[i])
        rig.xcode(0, 0, 0)
        assert_false(Bool(rig.tools().check()))
        assert_equal(len(rig.xcodebuild.calls()), 0)
    assert_true(is_xcode(XCODE_DIR + "/"))
    assert_true(is_xcode(XCODE_DIR))
    assert_false(is_xcode(".app/Contents/Developer/x"))


# Proves the steps of a look with no receipt that cannot run are errors naming the step: `xcode-select -p` and `xcodebuild`.
def test_a_look_without_a_receipt_that_cannot_run_is_an_error_naming_its_step() raises:
    var a = Rig("no_receipt_a")
    a.no_receipt()
    a.select.then_error(words("-p"), LaunchctlError.spawn("x", "gone"))
    assert_equal(_fails(a.tools()), "xcode-select -p could not be run: gone")
    var b = Rig("no_receipt_b")
    b.no_receipt()
    b.selects(XCODE_DIR)
    b.xcodebuild.then_error(words("-license check"), LaunchctlError.timed_out("x"))
    assert_equal(_fails(b.tools()), "xcodebuild -license check did not finish within its deadline")


# --- the install --------------------------------------------------------------------------------------------------------------


# Proves the install makes the marker, lists, installs the label, removes the marker and looks again, each program asked once, and
# says the version it then found. Catches a marker left behind or an install never looked at again.
def test_an_install_lists_installs_and_looks_again() raises:
    var rig = Rig("install")
    rig.present()
    rig.offers("* Label: " + _label("15.3") + "\n")
    rig.installs(_label("15.3"))
    assert_equal(rig.tools().install(rig.say), VERSION)
    assert_equal(len(rig.list.calls()), 1)
    assert_equal(len(rig.install.calls()), 1)
    assert_equal(len(rig.pkgutil.calls()), 1)
    assert_false(Bool(lstat(rig.marker)))
    assert_equal(len(rig.say.lines()), 0)


# Proves the marker is there when `softwareupdate --list` runs, and gone when the install ends. Catches an install that runs before
# the marker is made, or leaves it behind.
def test_the_marker_is_there_while_softwareupdate_runs() raises:
    var rig = Rig("marker_there")
    var witness = Witness(rig.marker, Witness.LOOKS)
    var other = Witness(rig.marker, Witness.LOOKS)
    var tools = CommandLineTools[Witness, Disk](
        other.copy(), other.copy(), other.copy(), other.copy(), witness.copy(), other.copy(), rig.disk.copy(), rig.marker
    )
    # No program answers anything: the listing names no tools, which is all this test needs.
    assert_true(_install_fails(tools, rig.say).startswith(NONE_OFFERED))
    assert_true(witness.marker_there())
    assert_equal(witness.calls(), 1)
    assert_false(Bool(lstat(rig.marker)))


# Proves the label of the highest version is installed, versions compared by number part by part (15.10 above 15.9, 15.3.1 above
# 15.3 in either order), a part that is not a number compared as text, labels of other software ignored, and the first of equal
# versions taken.
def test_the_highest_version_among_the_labels_is_installed() raises:
    var listing = String("* Label: ") + _label("15.9") + "\n* Label: " + _label("15.10") + "\n* Label: " + _label("15.3") + "\n"
    assert_equal(highest_label(listing).value(), _label("15.10"))
    assert_equal(highest_label("* Label: " + _label("15.3") + "\n* Label: " + _label("15.3.1") + "\n").value(), _label("15.3.1"))
    assert_equal(highest_label("* Label: " + _label("15.3.1") + "\n* Label: " + _label("15.3") + "\n").value(), _label("15.3.1"))
    assert_equal(highest_label("* Label: " + _label("15.3a") + "\n* Label: " + _label("15.3b") + "\n").value(), _label("15.3b"))
    assert_equal(highest_label("* Label: macOS 99\n* Label: " + _label("1.0") + "\n").value(), _label("1.0"))
    assert_equal(highest_label("* Label: " + _label("2.0") + "\n* Label: " + _label("2.0") + "\n").value(), _label("2.0"))
    assert_false(Bool(highest_label("no labels here\n")))
    assert_equal(compare_dotted("15.10", "15.9"), 1)
    assert_equal(compare_dotted("15", "15.0"), -1)
    assert_equal(compare_dotted("15.0", "15"), 1)
    assert_equal(compare_dotted("15.0", "15.0"), 0)
    assert_equal(compare_dotted("1.a", "1.b"), -1)
    assert_equal(compare_dotted("1.b", "1.a"), 1)


# Proves both forms of the label are compared by the tools' version (the last of `<version>-<version>`, all of the old form), and
# that a label with no `-` or space after the name, one with no version, and one of other software are no label of the tools.
def test_both_label_forms_are_compared_and_near_misses_are_ignored() raises:
    assert_equal(tools_version("Command Line Tools for Xcode-15.3").value(), "15.3")
    assert_equal(tools_version("Command Line Tools for Xcode 16.2-16.2").value(), "16.2")
    assert_equal(tools_version("Command Line Tools for Xcode 16.2").value(), "16.2")
    assert_equal(tools_version("Command Line Tools for Xcode 16.1-16.2").value(), "16.2")
    assert_false(Bool(tools_version("Command Line Tools for Xcode")))
    assert_false(Bool(tools_version("Command Line Tools for Xcode-")))
    assert_false(Bool(tools_version("Command Line Tools for Xcode ")))
    assert_false(Bool(tools_version("Command Line Tools for Xcodes 15")))
    assert_false(Bool(tools_version("macOS Sequoia 15.2")))
    var current = "* Label: Command Line Tools for Xcode 16.2-16.2\n* Label: Command Line Tools for Xcode 16.1-16.1\n"
    assert_equal(highest_label(current).value(), "Command Line Tools for Xcode 16.2-16.2")


# Proves a label of the current catalog is installed as it is listed, with the listing's other lines and labels of other software
# around it.
def test_a_label_of_the_current_form_is_installed() raises:
    var rig = Rig("current_form")
    rig.present()
    var label = "Command Line Tools for Xcode 16.2-16.2"
    rig.offers(
        "Software Update Tool\n\n* Label: macOS Sequoia 15.2-24C101\n\tTitle: macOS Sequoia 15.2, Version: 15.2\n* Label: "
        + label
        + "\n\tTitle: Command Line Tools for Xcode 16.2, Version: 16.2, Size: 700000KiB\n"
    )
    rig.installs(label)
    assert_equal(rig.tools().install(rig.say), VERSION)
    assert_equal(" ".join(rig.install.calls()[0]), "--install " + label)


# Proves a listing with labels of no tools fails with a reason that names every label it listed, in its order, and `softwareupdate
# --install` is never run, and the marker is gone.
def test_a_listing_with_no_tools_fails_the_install_and_names_the_labels() raises:
    var rig = Rig("no_tools")
    rig.present()
    rig.offers("Software Update Tool\n\nFinding available software\n* Label: macOS Sequoia 15.2-24C101\n* Label: Safari18.2\n")
    assert_equal(
        _install_fails(rig.tools(), rig.say),
        NONE_OFFERED
        + "; macOS 15.1 24B83; stdout: Software Update Tool; stderr empty; it listed: macOS Sequoia 15.2-24C101; Safari18.2",
    )
    assert_equal(len(rig.install.calls()), 0)
    assert_false(Bool(lstat(rig.marker)))


# Proves a listing with a label that holds `Command Line Tools` in another spelling names only those labels. Catches a reason that
# lists every label when some are the tools'.
def test_a_failed_listing_names_the_mac_both_streams_and_the_tools_labels() raises:
    var rig = Rig("tools_labels")
    rig.present()
    var out = LaunchctlOutput(
        Optional[Int](0),
        List[UInt8](String("\n\n* Label: macOS 15.2\n* Label: COMMAND LINE TOOLS beta 1\n* Label: Command Line Tools, other\n").as_bytes()),
        List[UInt8](String("\n  warning: x  \nsecond\n").as_bytes()),
    )
    rig.list.always(words("--list"), out^)
    assert_equal(
        _install_fails(rig.tools(), rig.say),
        NONE_OFFERED
        + "; macOS 15.1 24B83; stdout: * Label: macOS 15.2; stderr: warning: x; Command Line Tools labels: COMMAND LINE TOOLS beta 1; Command Line Tools, other",
    )


# Proves a listing with no label at all names the first line of each stream that is not blank, where it says that nothing is offered.
def test_no_label_at_all_names_the_first_line_of_standard_error() raises:
    var rig = Rig("no_label")
    rig.present()
    rig.list.always(words("--list"), output(Optional[Int](0), "No new software available.\n", "\n\nsoftwareupdate: oops\n"))
    assert_equal(
        _install_fails(rig.tools(), rig.say),
        NONE_OFFERED + "; macOS 15.1 24B83; stdout: No new software available.; stderr: softwareupdate: oops",
    )


# Proves a list that exits non-zero or is ended by a signal, an install that exits non-zero, a list or an install that cannot run
# are errors naming the step, and the marker is removed in each.
def test_a_failing_list_or_install_is_an_error_and_the_marker_is_removed() raises:
    var a = Rig("fail_list")
    a.present()
    a.list.always(words("--list"), output(Optional[Int](2), "out line\nx", "err line\ny"))
    assert_equal(
        _install_fails(a.tools(), a.say), "softwareupdate --list failed with exit code 2; macOS 15.1 24B83; stdout: out line; stderr: err line"
    )
    assert_false(Bool(lstat(a.marker)))
    var b = Rig("signal_list")
    b.present()
    b.list.always(words("--list"), output(Optional[Int](), "", ""))
    assert_equal(
        _install_fails(b.tools(), b.say), "softwareupdate --list was ended by a signal; macOS 15.1 24B83; stdout empty; stderr empty"
    )
    var c = Rig("fail_install")
    c.present()
    c.offers("* Label: " + _label("15.3") + "\n")
    c.install.always(words("--install " + _label("15.3")), LaunchctlOutput.exit(2, "bad\nmore"))
    assert_equal(_install_fails(c.tools(), c.say), "softwareupdate --install failed with exit code 2: bad")
    assert_false(Bool(lstat(c.marker)))
    var d = Rig("no_run_list")
    d.present()
    d.list.then_error(words("--list"), LaunchctlError.timed_out("--list"))
    assert_equal(_install_fails(d.tools(), d.say), "softwareupdate --list did not finish within its deadline")
    var e = Rig("no_run_install")
    e.present()
    e.offers("* Label: " + _label("15.3") + "\n")
    e.install.then_error(words("--install " + _label("15.3")), LaunchctlError.spawn("x", "gone"))
    assert_equal(_install_fails(e.tools(), e.say), "softwareupdate --install could not be run: gone")
    assert_false(Bool(lstat(e.marker)))


# Proves a package still not installed after `softwareupdate --install` exited 0 is an error, and a look after the install that
# cannot run is an error naming the step.
def test_tools_still_missing_after_the_install_are_an_error() raises:
    var rig = Rig("still_missing")
    rig.no_receipt()
    rig.offers("* Label: " + _label("15.3") + "\n")
    rig.installs(_label("15.3"))
    rig.select.always(words("-p"), LaunchctlOutput.exit(1, ""))
    assert_equal(_install_fails(rig.tools(), rig.say), "the Command Line Tools are not installed after softwareupdate")
    var b = Rig("look_after_fails")
    b.pkgutil.then_error(words(PKG_INFO), LaunchctlError.spawn("x", "gone"))
    b.offers("* Label: " + _label("15.3") + "\n")
    b.installs(_label("15.3"))
    assert_equal(_install_fails(b.tools(), b.say), "pkgutil --pkg-info could not be run: gone")
    assert_false(Bool(lstat(b.marker)))


# Proves a marker that is a link is refused: nothing is listed or installed, and the link and what it points at stay as they were.
def test_a_marker_that_is_a_link_is_refused() raises:
    var rig = Rig("marker_link")
    var target = rig.marker + ".target"
    write_atomic(rig.dir, "marker" + ".target", String("keep").as_bytes())
    symlink(target, rig.marker)
    rig.present()
    rig.offers("* Label: " + _label("15.3") + "\n")
    var why = _install_fails(rig.tools(), rig.say)
    assert_true(why.startswith("the install marker " + rig.marker + " could not be made: "))
    assert_equal(len(rig.list.calls()), 0)
    assert_true(Bool(lstat(rig.marker)))
    assert_equal(String(unsafe_from_utf8=Span(read_file(target))), "keep")


# Proves a marker path that holds a directory is refused: nothing is listed or installed.
def test_a_marker_that_is_a_directory_is_refused() raises:
    var rig = Rig("marker_dir")
    mkdir(rig.marker)
    rig.present()
    rig.offers("* Label: " + _label("15.3") + "\n")
    assert_true(_install_fails(rig.tools(), rig.say).startswith("the install marker " + rig.marker + " could not be made: "))
    assert_equal(len(rig.list.calls()), 0)


# Proves a marker left by an earlier run is reused and removed, and an install after which the marker is already gone (the program took
# it away) is no error and says nothing.
def test_a_left_over_marker_is_reused_and_one_already_gone_is_no_error() raises:
    var rig = Rig("marker_left")
    write_atomic(rig.dir, "marker", String("left").as_bytes())
    rig.present()
    rig.offers("* Label: " + _label("15.3") + "\n")
    rig.installs(_label("15.3"))
    assert_equal(rig.tools().install(rig.say), VERSION)
    assert_false(Bool(lstat(rig.marker)))
    var gone = Rig("marker_gone")
    var remover = Witness(gone.marker, Witness.REMOVES)
    var other = Witness(gone.marker, Witness.LOOKS)
    var tools = CommandLineTools[Witness, Disk](
        other.copy(), other.copy(), other.copy(), other.copy(), remover.copy(), other.copy(), gone.disk.copy(), gone.marker
    )
    assert_true(_install_fails(tools, gone.say).startswith(NONE_OFFERED))
    assert_equal(len(gone.say.lines()), 0)
    assert_false(Bool(lstat(gone.marker)))


# Proves a marker that cannot be removed (a directory put in its place while the install ran) is said, and does not replace the
# install's own result. Catches a removal failure that is silent or fatal.
def test_a_marker_that_cannot_be_removed_is_said_not_fatal() raises:
    var rig = Rig("marker_stuck")
    var replacer = Witness(rig.marker, Witness.REPLACES)
    var other = Witness(rig.marker, Witness.LOOKS)
    var tools = CommandLineTools[Witness, Disk](
        other.copy(), other.copy(), other.copy(), other.copy(), replacer.copy(), other.copy(), rig.disk.copy(), rig.marker
    )
    assert_true(_install_fails(tools, rig.say).startswith(NONE_OFFERED))
    var lines = rig.say.lines()
    assert_equal(len(lines), 1)
    assert_true(
        lines[0].startswith("error: host prerequisites: the install marker of the Command Line Tools could not be removed: ")
    )


# --- the helpers --------------------------------------------------------------------------------------------------------------


# Proves the reason of a huge listing stays within the bound the coordinator reads and ends at a character boundary: each stream's
# first line is cut to its own bound, and labels follow while the bound allows.
def test_the_reason_of_a_huge_listing_stays_within_its_bound() raises:
    var rig = Rig("huge")
    rig.present()
    var listing = String()
    for i in range(40):
        listing += "* Label: Command Line Tools label number " + String(i) + " with a long tail of text to fill the line\n"
    rig.list.always(words("--list"), output(Optional[Int](0), listing, _rep("x", 47) + "ééé"))
    var why = _install_fails(rig.tools(), rig.say)
    assert_true(why.find("stderr: " + _rep("x", 47) + "; Command Line Tools labels: ").or_else(-1) > 0)
    assert_true(why.byte_length() <= MAX_PREREQUISITE_REASON)
    assert_true(why.startswith(NONE_OFFERED + "; macOS 15.1 24B83; stdout: * Label: Command Line Tools label number 0 with"))
    assert_true(why.endswith("; Command Line Tools labels: Command Line Tools label number 0"))
    assert_equal(why.byte_length(), MAX_PREREQUISITE_REASON)


# Proves a `sw_vers` that does not run, exits non-zero or names no version or build is said as such in the reason, and the reason is
# still given.
def test_a_macos_version_that_cannot_be_read_is_said_so() raises:
    var a = Rig("sw_vers_a")
    a.present()
    a.offers("* Label: other\n")
    a.sw_vers = FakeLaunchctl()
    a.sw_vers.always(List[String](), LaunchctlOutput.exit(1, ""))
    assert_true(_install_fails(a.tools(), a.say).startswith(NONE_OFFERED + "; macOS unknown; "))
    var b = Rig("sw_vers_b")
    b.present()
    b.offers("* Label: other\n")
    b.sw_vers = FakeLaunchctl()
    b.sw_vers.then_error(List[String](), LaunchctlError.spawn("x", "gone"))
    assert_true(_install_fails(b.tools(), b.say).startswith(NONE_OFFERED + "; macOS unknown; "))
    var c = Rig("sw_vers_c")
    c.present()
    c.offers("* Label: other\n")
    c.sw_vers = FakeLaunchctl()
    c.sw_vers.always(List[String](), LaunchctlOutput.success("ProductName: macOS\nProductVersion:\nBuildVersion: 24B83 and a very long tail\nno colon\n"))
    assert_true(_install_fails(c.tools(), c.say).startswith(NONE_OFFERED + "; macOS ? 24B83 and a very; "))


# Proves a cut ends at a character boundary at or below its bound and leaves a shorter text whole; `version_of` reads the `version:`
# line and is empty with none.
def test_a_cut_ends_at_a_character_boundary_and_a_version_is_read() raises:
    assert_equal(cut("abcdef", 3), "abc")
    assert_equal(cut("ab", 3), "ab")
    assert_equal(cut("aé", 2), "a")
    assert_equal(cut("aé", 3), "aé")
    assert_equal(version_of("package-id: x\n  version:  1.2.3  \n"), "1.2.3")
    assert_equal(version_of("package-id: x\n"), "")


# Proves the host's file port says a regular file is one, and a directory or a missing path is not, and the host steps are built over
# the system programs without running any of them.
def test_the_host_file_port_tells_a_file_from_anything_else() raises:
    var dir = scratch(test_tmpdir(), "xcode_clt_host_files")
    write_atomic(dir, "file", String("x").as_bytes())
    var files = HostFiles()
    assert_true(files.is_file(join(dir, "file")))
    assert_false(files.is_file(dir))
    assert_false(files.is_file(join(dir, "missing")))
    var tools = at_host()
    assert_equal(tools.marker, "/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
