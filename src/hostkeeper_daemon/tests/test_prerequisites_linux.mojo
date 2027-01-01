# =============================================================================
# test_prerequisites_linux.mojo -- the host prerequisites of a Linux host: the sink over the distribution's packages (scripted
# `dpkg-query` and `apt-get`), and the sinks a host builds for its own platform.
# =============================================================================
#
# The port of the Linux tests of crates/hostkeeper-daemon/src/prerequisites_linux_tests.rs and of
# a_linux_host_reports_not_applicable_and_runs_nothing and a_macs_sink_with_no_set_runs_nothing of prerequisites_tests.rs: a Linux
# host looks at a package, installs it when it is missing and reports the version of the look after, fails with the reason of
# the step, and reports the Mac's name not applicable.
#
# Not ported: the Rust's tests of the two Linux kinds (systemd and OpenRC) one by one; the platform is a type of the sink here and
# the two kinds share `linux_at_host`.
#
# Deviations from the Rust: the programs are `FakeToolRunner`s that answer in the order of the calls; the scratch directory holds the
# installer lock; the sinks of a host (`mac_at_host`, `linux_at_host`) are given only names that run nothing, so no real program starts.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.tool_runner import FakeToolRunner, ToolOutput
from hostkeeper_link.fakes import FakeClock, RecordingLog
from hostkeeper_link.prerequisites import PrerequisiteStatus, PushedPrerequisites
from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import scratch
from hostkeeper_wire.prerequisites import digest

from hostkeeper_daemon.apt_packages import AptPackages, DPKG_QUERY, FileCheck
from hostkeeper_daemon.prerequisites import LinuxSteps, Passes, Prerequisites, linux_at_host, mac_at_host

comptime START: UInt64 = 2_000_000_000
comptime MAC_NAME = "xcode-command-line-tools"


struct Disk(FileCheck, Copyable, Movable):
    """A disk where `dpkg-query` is a file."""

    def __init__(out self):
        pass

    def is_file(self, path: String) -> Bool:
        return path == DPKG_QUERY


comptime _Sink = Prerequisites[LinuxSteps[FakeToolRunner, FakeToolRunner, Disk], FakeClock, RecordingLog]


struct Rig(Movable):
    var sink: _Sink
    var query: FakeToolRunner
    var install: FakeToolRunner
    var clock: FakeClock
    var log: RecordingLog

    def __init__(out self, name: String) raises:
        var dir = scratch(test_tmpdir(), name)
        self.query = FakeToolRunner()
        self.install = FakeToolRunner()
        self.clock = FakeClock(START, 7)
        self.log = RecordingLog()
        var packages = AptPackages[FakeToolRunner, FakeToolRunner, Disk](
            self.query.copy(), self.install.copy(), Disk(), join(dir, "installer.lock"), 300
        )
        self.sink = _Sink(
            LinuxSteps[FakeToolRunner, FakeToolRunner, Disk](packages^), self.clock.copy(), self.log.copy(), Passes(Passes.INLINE)
        )


def _set(*names: String) -> PushedPrerequisites:
    var list = List[String]()
    for name in names:
        list.append(name)
    var d = digest(list)
    return PushedPrerequisites(d, list^)


# Proves a Linux host that has the package only looks, and reports it present with the version `dpkg-query` printed and the look's
# time. Catches an install of a package that is there.
def test_a_linux_host_with_the_package_only_looks() raises:
    var rig = Rig("prereq-linux-present")
    rig.query.always(ToolOutput.success("install ok installed 1.14.1-1\n"))
    rig.sink.apply(_set("crun"))
    var state = rig.sink.report().states[0].copy()
    assert_true(state.status == PrerequisiteStatus.present())
    assert_equal(state.version, "1.14.1-1")
    assert_equal(state.seen_unix, START)
    assert_equal(len(rig.install.calls()), 0)
    assert_equal(rig.log.lines()[1], "host prerequisites: crun is present, version 1.14.1-1")


# Proves a Linux host without the package installs it once through apt and reports the version of the look after the install, and
# the log says it was not there. Catches an install that reports a version it did not read back.
def test_a_linux_host_without_the_package_installs_it() raises:
    var rig = Rig("prereq-linux-install")
    rig.query.then(ToolOutput.exit(1, "no packages found\n"))
    rig.query.then(ToolOutput.success("install ok installed 3.14.0-1\n"))
    rig.install.always(ToolOutput.success(""))
    rig.sink.apply(_set("fuse3"))
    var state = rig.sink.report().states[0].copy()
    assert_true(state.status == PrerequisiteStatus.present())
    assert_equal(state.version, "3.14.0-1")
    assert_equal(len(rig.install.calls()), 1)
    assert_equal(rig.log.lines()[1], "host prerequisites: fuse3 is not on the host, installing it")


# Proves an install that fails is FAILED with apt's reason and a wait of 30 minutes, and the next try is made when the wait is
# over. Catches a failed install reported present and a retry before its time.
def test_a_linux_install_that_fails_waits_and_is_tried_again() raises:
    var rig = Rig("prereq-linux-fails")
    rig.query.always(ToolOutput.exit(1, "no packages found\n"))
    rig.install.then(ToolOutput.exit(100, "E: Unable to locate package crun\n"))
    rig.install.then(ToolOutput.success(""))
    rig.sink.apply(_set("crun"))
    var state = rig.sink.report().states[0].copy()
    assert_true(state.status == PrerequisiteStatus.failed())
    assert_equal(state.reason, "apt-get install failed with exit code 100: E: Unable to locate package crun")
    assert_equal(state.next_try_unix, START + 1800)
    _ = rig.sink.report()
    assert_equal(len(rig.install.calls()), 1)
    rig.clock.set_unix(START + 1800)
    rig.query.then(ToolOutput.exit(1, "no packages found\n"))
    rig.query.then(ToolOutput.success("install ok installed 1.0\n"))
    assert_true(rig.sink.report().states[0].status == PrerequisiteStatus.present())
    assert_equal(len(rig.install.calls()), 2)


# Proves a look that fails (`dpkg-query` exits with 2) fails the prerequisite with the look's reason and installs nothing. Catches an
# install after a look that could not say whether the package is there.
def test_a_linux_look_that_fails_is_a_failure_and_installs_nothing() raises:
    var rig = Rig("prereq-linux-look-fails")
    rig.query.always(ToolOutput.exit(2, "dpkg-query: error: bad\n"))
    rig.sink.apply(_set("crun"))
    var state = rig.sink.report().states[0].copy()
    assert_true(state.status == PrerequisiteStatus.failed())
    assert_equal(state.reason, "dpkg-query -W failed with exit code 2: dpkg-query: error: bad")
    assert_equal(len(rig.install.calls()), 0)


# Proves a Linux host given the Mac's name reports it not applicable and runs no program for it. Catches a Linux host that tries to
# install a Mac's tools.
def test_a_linux_host_reports_the_macs_name_not_applicable() raises:
    var rig = Rig("prereq-linux-mac-name")
    rig.sink.apply(_set(MAC_NAME))
    assert_true(rig.sink.report().states[0].status == PrerequisiteStatus.not_applicable())
    assert_equal(len(rig.query.calls()), 0)
    assert_equal(len(rig.install.calls()), 0)


# Proves the sinks a host builds for its platform report nothing before a set, and hold a set of names that run nothing (another
# platform's, one this release does not know) without starting a pass. Catches a sink built over the wrong platform.
def test_the_sinks_of_a_host_hold_a_set_and_run_nothing_for_it() raises:
    var dir = scratch(test_tmpdir(), "prereq-at-host")
    var linux = linux_at_host(join(dir, "installer.lock"), 0)
    assert_equal(len(linux.report().states), 0)
    var held = _set(MAC_NAME, "newer-thing")
    linux.apply(held)
    var report = linux.report()
    assert_equal(report.digest, held.digest)
    assert_true(report.states[0].status == PrerequisiteStatus.not_applicable())
    assert_true(report.states[1].status == PrerequisiteStatus.unknown())
    var mac = mac_at_host()
    assert_equal(len(mac.report().states), 0)
    var unknown = _set("newer-thing")
    mac.apply(unknown)
    var mac_report = mac.report()
    assert_equal(mac_report.digest, unknown.digest)
    assert_true(mac_report.states[0].status == PrerequisiteStatus.unknown())
    var linux_names = _set("crun")
    mac.apply(linux_names)
    assert_true(mac.report().states[0].status == PrerequisiteStatus.not_applicable())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
