# =============================================================================
# test_prerequisites.mojo -- the host prerequisites of a Mac: the sink over scripted programs that count their calls, an injected
# clock and passes that run where they are started or are kept; the report, the reasons, the waits and the log lines are asserted by
# equality.
# =============================================================================
#
# The port of the Mac's tests of crates/hostkeeper-daemon/src/prerequisites_tests.rs:
# a_mac_without_the_tools_installs_them_once_and_reports_them_present, a_mac_with_the_tools_on_disk_and_no_receipt_only_looks,
# a_mac_with_the_tools_only_looks, a_report_starts_the_pass_that_comes_due, a_failed_install_waits_and_doubles_its_wait_to_the_cap
# and a_success_resets_the_failures. The set's own rules are in test_prerequisites_set, a Linux host's in test_prerequisites_linux.
#
# Deviations from the Rust: the Mac's programs are one `FakeLaunchctl` each, scripted by queued answers, where the Rust's one
# `Machine` answered every program from one state; so the calls of each program are counted separately, and the order of the calls
# of different programs is not asserted. The dispatcher that keeps a pass is `Passes.MANUAL`.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_mac.xcode_clt import CLANG, CommandLineTools, FileCheck
from hostkeeper_launchd.launchctl import LaunchctlOutput
from hostkeeper_launchd.testing import FakeLaunchctl, words
from hostkeeper_link.fakes import FakeClock, RecordingLog
from hostkeeper_link.prerequisites import PrerequisiteState, PrerequisiteStatus, PushedPrerequisites
from hostkeeper_steps._sys import join, lstat
from hostkeeper_steps.fakes import scratch
from hostkeeper_wire.prerequisites import digest

from hostkeeper_daemon.prerequisites import (
    FIRST_WAIT_SECS,
    MacSteps,
    MAX_WAIT_SECS,
    Passes,
    Prerequisites,
    RECHECK_SECS,
)

comptime START: UInt64 = 2_000_000_000
comptime NAME = "xcode-command-line-tools"
comptime LABEL = "Command Line Tools for Xcode-15.3"
comptime VERSION = "15.3.0.0.1.1708646388"
comptime INFO = "package-id: com.apple.pkg.CLTools_Executables\nversion: 15.3.0.0.1.1708646388\nvolume: /\n"
comptime PKG_INFO = "--pkg-info=com.apple.pkg.CLTools_Executables"
comptime INSTALL_FAILURE = "softwareupdate --install failed with exit code 1: Install failed"
comptime DEVELOPER_DIR = "/Library/Developer/CommandLineTools\n"


struct Disk(FileCheck, Copyable, Movable):
    """A disk where the compiler of the tools is a file, or is not."""

    var clang: Bool

    def __init__(out self, clang: Bool):
        self.clang = clang

    def is_file(self, path: String) -> Bool:
        return self.clang and path == CLANG


comptime _Sink = Prerequisites[MacSteps[FakeLaunchctl, Disk, RecordingLog], FakeClock, RecordingLog]


struct Rig(Movable):
    """The sink, the Mac's programs under it and the fakes it was given."""

    var sink: _Sink
    var pkgutil: FakeLaunchctl
    var select: FakeLaunchctl
    var list: FakeLaunchctl
    var install: FakeLaunchctl
    var clock: FakeClock
    var log: RecordingLog
    var marker: String

    def __init__(out self, name: String, mode: Int, clang: Bool = False) raises:
        var dir = scratch(test_tmpdir(), name)
        self.marker = join(dir, "marker")
        self.pkgutil = FakeLaunchctl()
        self.select = FakeLaunchctl()
        self.list = FakeLaunchctl()
        self.install = FakeLaunchctl()
        var xcodebuild = FakeLaunchctl()
        var sw_vers = FakeLaunchctl()
        sw_vers.always(List[String](), LaunchctlOutput.success("ProductVersion:\t15.1\nBuildVersion:\t24B83\n"))
        self.clock = FakeClock(START, 7)
        self.log = RecordingLog()
        var tools = CommandLineTools[FakeLaunchctl, Disk](
            self.pkgutil.copy(),
            self.select.copy(),
            xcodebuild^,
            sw_vers^,
            self.list.copy(),
            self.install.copy(),
            Disk(clang),
            self.marker,
        )
        self.sink = _Sink(MacSteps[FakeLaunchctl, Disk, RecordingLog](tools^, self.log.copy()), self.clock.copy(), self.log.copy(), Passes(mode))

    def installs(self):
        """A Mac that offers the tools and installs them: the look finds nothing until the install has run."""
        self.pkgutil.then(words(PKG_INFO), LaunchctlOutput.exit(1, "No receipt\n"))
        self.pkgutil.always(words(PKG_INFO), LaunchctlOutput.success(INFO))
        self.select.then(words("-p"), LaunchctlOutput.exit(1, "no developer tools\n"))
        self.select.always(words("-p"), LaunchctlOutput.success(DEVELOPER_DIR))
        self.list.always(words("--list"), LaunchctlOutput.success("* Label: " + LABEL + "\n"))
        self.install.always(words("--install " + LABEL), LaunchctlOutput.success("Done.\n"))

    def state(self) -> PrerequisiteState:
        """The state of the one prerequisite `NAME`, from a report."""
        return self.sink.report().states[0].copy()

    def calls(self) -> Int:
        """How many programs were run, over all of them."""
        return len(self.pkgutil.calls()) + len(self.select.calls()) + len(self.list.calls()) + len(self.install.calls())


def _set(*names: String) -> PushedPrerequisites:
    var list = List[String]()
    for name in names:
        list.append(name)
    var d = digest(list)
    return PushedPrerequisites(d, list^)


def _short(set: PushedPrerequisites) -> String:
    return String(StringSlice(set.digest)[byte=0:12])


# Proves a Mac without the tools installs them once, in order, with the marker gone after, and reports the tools present with
# their version, the day and hour of the look; a later report or set runs nothing, and the log says the three things that
# happened. Catches a second install of what is there, a marker left behind and a version not read back from the look.
def test_a_mac_without_the_tools_installs_them_once_and_reports_them_present() raises:
    var rig = Rig("prereq-install", Passes.INLINE)
    rig.installs()
    var held = _set(NAME)
    rig.sink.apply(held)
    assert_equal(len(rig.pkgutil.calls()), 2)
    assert_equal(len(rig.list.calls()), 1)
    assert_equal(len(rig.install.calls()), 1)
    assert_equal(" ".join(rig.install.calls()[0]), "--install " + LABEL)
    assert_false(Bool(lstat(rig.marker)))
    var report = rig.sink.report()
    assert_equal(report.digest, held.digest)
    assert_false(Bool(report.refused))
    assert_equal(len(report.states), 1)
    var expected = PrerequisiteState(String(NAME), PrerequisiteStatus.present())
    expected.version = String(VERSION)
    expected.seen_unix = START
    assert_true(report.states[0] == expected)
    var calls = rig.calls()
    _ = rig.sink.report()
    rig.sink.apply(held)
    assert_equal(rig.calls(), calls)
    var lines = rig.log.lines()
    assert_equal(len(lines), 3)
    assert_equal(lines[0], "host prerequisites " + _short(held) + ": 1 prerequisite held")
    assert_equal(lines[1], "host prerequisites: " + NAME + " is not on the host, installing it")
    assert_equal(lines[2], "host prerequisites: " + NAME + " is present, version " + VERSION)


# Proves a Mac whose tools are on disk without their receipt, with a developer directory, reports them present with no version and
# never runs `softwareupdate`. Catches a look that knows only the receipt, which would install over what is there.
def test_a_mac_with_the_tools_on_disk_and_no_receipt_only_looks() raises:
    var rig = Rig("prereq-on-disk", Passes.INLINE, True)
    rig.pkgutil.always(words(PKG_INFO), LaunchctlOutput.exit(1, "No receipt\n"))
    rig.select.always(words("-p"), LaunchctlOutput.success(DEVELOPER_DIR))
    rig.sink.apply(_set(NAME))
    assert_equal(len(rig.list.calls()), 0)
    assert_equal(len(rig.install.calls()), 0)
    var state = rig.state()
    assert_true(state.status == PrerequisiteStatus.present())
    assert_equal(state.version, "")
    assert_equal(state.failures, UInt32(0))


# Proves a Mac whose look cannot run any program fails the prerequisite with the look's reason and runs no install. Catches an
# install after a look that could not say whether the tools are there.
def test_a_look_that_cannot_run_is_a_failure() raises:
    var rig = Rig("prereq-look-fails", Passes.INLINE)
    rig.sink.apply(_set(NAME))
    var state = rig.state()
    assert_true(state.status == PrerequisiteStatus.failed())
    assert_true(state.reason.byte_length() > 0)
    assert_equal(len(rig.list.calls()), 0)
    assert_equal(len(rig.install.calls()), 0)
    assert_equal(state.failures, UInt32(1))


# Proves a Mac that has the tools runs only the look and reports them present at their version. Catches an install of what is there.
def test_a_mac_with_the_tools_only_looks() raises:
    var rig = Rig("prereq-present", Passes.INLINE)
    rig.pkgutil.always(words(PKG_INFO), LaunchctlOutput.success(INFO))
    rig.select.always(words("-p"), LaunchctlOutput.success(DEVELOPER_DIR))
    rig.sink.apply(_set(NAME))
    assert_equal(len(rig.list.calls()), 0)
    assert_equal(rig.state().version, VERSION)
    assert_true(rig.state().status == PrerequisiteStatus.present())


# Proves a report is what starts the pass that comes due with the hour: the set's first pass is started by `apply` and kept by
# its dispatcher until the test runs it, and the report an hour after the look starts the next. Catches a recheck that never
# starts, and a pass started while one is kept.
def test_a_report_starts_the_pass_that_comes_due() raises:
    var rig = Rig("prereq-report-starts", Passes.MANUAL)
    rig.pkgutil.always(words(PKG_INFO), LaunchctlOutput.success(INFO))
    rig.select.always(words("-p"), LaunchctlOutput.success(DEVELOPER_DIR))
    rig.sink.apply(_set(NAME))
    assert_equal(rig.sink.pending(), 1)
    _ = rig.sink.report()
    assert_equal(rig.sink.pending(), 1)
    assert_true(rig.sink.run_pending())
    assert_true(rig.state().status == PrerequisiteStatus.present())
    assert_equal(rig.sink.pending(), 0)
    assert_false(rig.sink.run_pending())
    rig.clock.set_unix(START + RECHECK_SECS - 1)
    _ = rig.sink.report()
    assert_equal(rig.sink.pending(), 0)
    rig.clock.set_unix(START + RECHECK_SECS)
    assert_true(rig.state().status == PrerequisiteStatus.present())
    assert_equal(rig.sink.pending(), 1)


# Proves a pass whose job its dispatcher dropped ends, so the next report starts another, and a pass that was kept does not hold
# the sink. Catches a sink that is never due again after a worker was lost.
def test_a_dropped_pass_ends_and_the_next_report_starts_another() raises:
    var rig = Rig("prereq-dropped", Passes.MANUAL)
    rig.pkgutil.always(words(PKG_INFO), LaunchctlOutput.success(INFO))
    rig.select.always(words("-p"), LaunchctlOutput.success(DEVELOPER_DIR))
    rig.sink.apply(_set(NAME))
    assert_true(rig.sink.drop_pending())
    assert_false(rig.sink.drop_pending())
    assert_equal(rig.calls(), 0)
    assert_true(rig.state().status == PrerequisiteStatus.pending())
    assert_equal(rig.sink.pending(), 1)


# Proves a failed install is FAILED with the step's reason, one failure, the next try 30 minutes on, and that no report or set
# before then runs a program; at the time one more try runs, and the wait after each next failure doubles to the 24 hours' cap.
# Catches a retry before its time, a wait that does not double, and a wait past the cap.
def test_a_failed_install_waits_and_doubles_its_wait_to_the_cap() raises:
    var rig = Rig("prereq-backoff", Passes.INLINE)
    rig.pkgutil.always(words(PKG_INFO), LaunchctlOutput.exit(1, "No receipt\n"))
    rig.select.always(words("-p"), LaunchctlOutput.exit(1, "none\n"))
    rig.list.always(words("--list"), LaunchctlOutput.success("* Label: " + LABEL + "\n"))
    rig.install.always(words("--install " + LABEL), LaunchctlOutput.exit(1, "Install failed\n"))
    var held = _set(NAME)
    rig.sink.apply(held)
    assert_equal(rig.calls(), 4)
    var state = rig.state()
    assert_true(state.status == PrerequisiteStatus.failed())
    assert_equal(state.reason, INSTALL_FAILURE)
    assert_equal(state.failures, UInt32(1))
    assert_equal(state.next_try_unix, START + 1800)
    assert_equal(state.seen_unix, START)
    assert_equal(
        rig.log.lines()[2],
        "error: host prerequisites: " + NAME + " failed (1 in a row), next try in 1800 s: " + INSTALL_FAILURE,
    )
    var tries = 1
    var failures: List[UInt32] = [2, 3, 4, 5, 6, 7, 8]
    var waits: List[UInt64] = [3600, 7200, 14400, 28800, 57600, 86400, 86400]
    for k in range(len(failures)):
        var previous = rig.state().next_try_unix
        rig.clock.set_unix(previous - 1)
        _ = rig.sink.report()
        rig.sink.apply(held)
        assert_equal(rig.calls(), 4 * tries)
        rig.clock.set_unix(previous)
        var now = previous
        var next = rig.state()
        tries += 1
        assert_equal(rig.calls(), 4 * tries)
        assert_true(next.status == PrerequisiteStatus.failed())
        assert_equal(next.failures, failures[k])
        assert_equal(next.next_try_unix, now + waits[k])
        assert_equal(next.seen_unix, now)
    assert_equal(MAX_WAIT_SECS, 86400)
    assert_equal(FIRST_WAIT_SECS, 1800)


# Proves a success after failures counts them back to 0 and clears the reason, and the version is the one found. Catches a failure
# count that outlives its success, so the next failure would wait as long as a sixth.
def test_a_success_resets_the_failures() raises:
    var rig = Rig("prereq-reset", Passes.INLINE)
    rig.pkgutil.then(words(PKG_INFO), LaunchctlOutput.exit(1, "No receipt\n"))
    rig.pkgutil.then(words(PKG_INFO), LaunchctlOutput.exit(1, "No receipt\n"))
    rig.pkgutil.always(words(PKG_INFO), LaunchctlOutput.success(INFO))
    rig.select.then(words("-p"), LaunchctlOutput.exit(1, "none\n"))
    rig.select.then(words("-p"), LaunchctlOutput.exit(1, "none\n"))
    rig.select.always(words("-p"), LaunchctlOutput.success(DEVELOPER_DIR))
    rig.list.always(words("--list"), LaunchctlOutput.success("* Label: " + LABEL + "\n"))
    rig.install.then(words("--install " + LABEL), LaunchctlOutput.exit(1, "Install failed\n"))
    rig.install.always(words("--install " + LABEL), LaunchctlOutput.success("Done.\n"))
    rig.sink.apply(_set(NAME))
    assert_equal(rig.state().failures, UInt32(1))
    rig.clock.set_unix(START + 1800)
    var state = rig.state()
    assert_true(state.status == PrerequisiteStatus.present())
    assert_equal(state.failures, UInt32(0))
    assert_equal(state.reason, "")
    assert_equal(state.next_try_unix, UInt64(0))
    assert_equal(state.version, VERSION)
    assert_equal(state.seen_unix, START + 1800)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
