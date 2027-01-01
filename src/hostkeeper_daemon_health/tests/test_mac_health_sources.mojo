# =============================================================================
# test_mac_health_sources.mojo -- a Mac's capacity from fake `sysctl` and `system_profiler` and each of their failures, the periods
# of the panic and capacity sources over a scripted sleeper, a Mac's set of sources, and the real directory port over a scratch
# directory.
# =============================================================================
#
# The port of 8 of the 16 tests of crates/hostkeeper-daemon/tests/mac_health.rs (the same names): the_capacity_is_read_from_both_
# programs, each_failure_of_a_program_is_unreadable_and_the_other_still_counts, the_panic_source_judges_the_restart_at_its_second_
# read_then_reads_every_five_minutes, the_restart_is_judged_only_at_the_second_read, the_capacity_is_read_at_start_after_two_minutes_
# then_daily, a_mac_has_its_hardware_sources_and_no_other_host_does and the_host_directory_lists_regular_files_and_reads_to_its_cap.
# The others are in test_mac_health_panics.mojo and test_mac_health_shutdown.mojo.
#
# Not ported: the_macs_own_programs_give_its_capacity, which runs the Mac's own `sysctl` and `system_profiler` and so only runs on
# a Mac (the Rust gives it `cfg(target_os = "macos")`); the real calls of this package run on the farm's Macs through the tests of
# `hostkeeper_daemon_mac`'s programs, not here.
#
# Where the Mojo differs from the Rust: one scripted runner answers both programs by their argv; the sleeper that adds a report at
# its first wait is `_Adding`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_observe.error import RunError
from hostkeeper_observe.ports import CommandOutput
from hostkeeper_steps._sys import IoError, join, mkdir_p, symlink, write_private
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_health.hardware_sources import poll, run
from hostkeeper_daemon_health.link_seam import Sleeper, Tick
from hostkeeper_daemon_health.mac_capacity import capacity_sysctl_argv, profiler_argv
from hostkeeper_daemon_health.mac_health import (
    CAPACITY_AGAIN_SECS,
    CAPACITY_PERIOD_SECS,
    CAPACITY_SOURCE,
    CapacitySource,
    HostReportDir,
    JUDGE_AFTER_SECS,
    MAX_REPORT_BYTES,
    PANIC_PERIOD_SECS,
    PanicSource,
    ReportDir,
    for_host,
)
from hostkeeper_daemon_health.mac_panic import PANIC_SOURCE
from hostkeeper_daemon_health.platform_kind import PlatformKind
from hostkeeper_daemon_health.testing_core import ids, joined
from hostkeeper_daemon_health.testing_hardware_sources import ScriptedSleeper
from hostkeeper_daemon_health.testing_ipmi import TestUnixClock
from hostkeeper_daemon_health.testing_mac import (
    BOOT,
    FakeReports,
    MODIFIED,
    NOW,
    after_unclean_boot,
    argv_text,
    assert_state,
    exited,
    fixture_bytes,
    fixture_text,
    mac_keeper,
    ok_status,
    printed,
    signalled,
    state_of,
    unreadable_status,
)
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon_health.testing_smart import ScriptedRunner


def _one_name(name: String) -> List[String]:
    var out = List[String]()
    out.append(name.copy())
    return out^


def _fixture_runner() raises -> ScriptedRunner:
    """A runner whose `sysctl` and `system_profiler` answer the fixtures."""
    var runner = ScriptedRunner()
    runner.always(capacity_sysctl_argv(), printed(fixture_text("sysctl-capacity.txt")))
    runner.always(profiler_argv(), printed(fixture_text("system-profiler.json")))
    return runner^


# Proves both programs read give the capacity of the fixtures, sent as the heartbeat's `baseline`, and say the source is read, with
# no mark and no record. Catches a capacity never sent, or a read that keeps a mark and writes the state file at every read.
def test_the_capacity_is_read_from_both_programs() raises:
    var dir = Scratch.new("mac-capacity")
    var keeper = mac_keeper(dir.path, Optional[String]("boot-2"), BOOT)
    var runner = _fixture_runner()
    var source = CapacitySource(keeper.copy(), runner.copy())
    assert_equal(poll(source, keeper, TestUnixClock(NOW)), 0)
    var health = keeper.health()
    var baseline = health.baseline.value().copy()
    assert_equal(baseline.mem_total_kib, UInt64(33_554_432))
    assert_equal(baseline.cpus_present, UInt32(12))
    assert_equal(baseline.cpus_online, UInt32(12))
    assert_equal(len(baseline.disks), 1)
    assert_equal(baseline.disks[0].name, "disk0")
    assert_state(health, CAPACITY_SOURCE, ok_status(), "")
    assert_false(Bool(keeper.mark(CAPACITY_SOURCE)))
    var calls = runner.calls()
    assert_equal(len(calls), 2)
    assert_equal(argv_text(calls[0].argv), argv_text(capacity_sysctl_argv()))
    assert_equal(argv_text(calls[1].argv), argv_text(profiler_argv()))
    _ = dir^


def _fails(
    name: String,
    sysctl: Optional[CommandOutput],
    profiler: Optional[CommandOutput],
    reason: String,
    has_capacity: Bool,
) raises:
    var dir = Scratch.new("mac-capacity-fail-" + name)
    var keeper = mac_keeper(dir.path, Optional[String]("boot-2"), BOOT)
    var runner = _fixture_runner()
    if sysctl:
        runner.then(capacity_sysctl_argv(), sysctl.value().copy())
    if profiler:
        runner.then(profiler_argv(), profiler.value().copy())
    var source = CapacitySource(keeper.copy(), runner.copy())
    _ = poll(source, keeper, TestUnixClock(NOW))
    var health = keeper.health()
    assert_equal(Bool(health.baseline), has_capacity, reason)
    if reason == "":
        assert_state(health, CAPACITY_SOURCE, ok_status(), "")
    else:
        assert_state(health, CAPACITY_SOURCE, unreadable_status(), reason)
    _ = dir^


# Proves each failure of a program (a non-zero exit, a signal, output it cannot read, a program that does not run) makes the source
# `unreadable` with the first failure's reason, while the other program's output still gives the capacity; both failing give none.
# Catches a failing program read as a Mac with no memory, or one failure hiding the other program's answer.
def test_each_failure_of_a_program_is_unreadable_and_the_other_still_counts() raises:
    _fails("a", Optional[CommandOutput](exited(3, "no")), None, "sysctl exited 3", True)
    _fails(
        "b", None, Optional[CommandOutput](signalled()), "system_profiler was ended by a signal", True
    )
    _fails("c", Optional[CommandOutput](printed("12\n")), None, "sysctl printed no three numbers", True)
    _fails(
        "d",
        None,
        Optional[CommandOutput](printed('{"SPHardwareDataType":')),
        "system_profiler printed no JSON",
        True,
    )
    _fails(
        "e",
        Optional[CommandOutput](exited(1)),
        Optional[CommandOutput](exited(2)),
        "sysctl exited 1",
        False,
    )
    _fails(
        "f",
        Optional[CommandOutput](printed("1\n2\n3\n")),
        Optional[CommandOutput](printed("{}")),
        "",
        True,
    )
    var dir = Scratch.new("mac-capacity-spawn")
    var keeper = mac_keeper(dir.path, Optional[String]("boot-2"), BOOT)
    var silent = CapacitySource(keeper.copy(), ScriptedRunner())
    _ = poll(silent, keeper, TestUnixClock(NOW))
    var read = state_of(keeper.health(), CAPACITY_SOURCE).value().copy()
    assert_equal(read.status.value, unreadable_status())
    assert_true(read.reason.startswith("sysctl did not run: "), read.reason)
    assert_false(Bool(keeper.health().baseline))
    var spawn = ScriptedRunner()
    spawn.then_error(capacity_sysctl_argv(), RunError.failed("/usr/sbin/sysctl", "no such file"))
    var failed = CapacitySource(keeper.copy(), spawn^)
    _ = poll(failed, keeper, TestUnixClock(NOW))
    assert_state(
        keeper.health(), CAPACITY_SOURCE, unreadable_status(), "sysctl did not run: cannot run /usr/sbin/sysctl: no such file"
    )
    _ = dir^


struct _Waits(Movable):
    var waits: List[UInt64]
    var beats: Int

    def __init__(out self, beats: Int):
        self.waits = List[UInt64]()
        self.beats = beats


struct _Adding(Sleeper, Copyable, Movable):
    """A sleeper that puts the fixture `serror.panic` in the directory at its first wait, lets the loop beat `beats` times and then
    stops it, recording each wait."""

    var _cell: ArcPointer[_Waits]
    var reports: FakeReports

    def __init__(out self, reports: FakeReports, beats: Int):
        self._cell = ArcPointer[_Waits](_Waits(beats))
        self.reports = reports.copy()

    def waits(self) -> List[UInt64]:
        return self._cell[].waits.copy()

    def sleep(self, secs: UInt64) -> Tick:
        var first = len(self._cell[].waits) == 0
        self._cell[].waits.append(secs)
        if first:
            try:
                self.reports.add("serror.panic", Span(fixture_bytes("serror.panic")), MODIFIED)
            except:
                pass
        if self._cell[].beats == 0:
            return Tick.STOP
        self._cell[].beats -= 1
        return Tick.BEAT


def _numbers(items: List[UInt64]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += String(items[i])
    return out^


# Proves the panic source's period: read at the start; again after `JUDGE_AFTER_SECS`, when the restart is judged, merged with a
# panic report macOS wrote only after the start; then every `PANIC_PERIOD_SECS` until stopped, each report read once. Catches a
# restart judged before macOS wrote its panic report, or a report read at every read.
def test_the_panic_source_judges_the_restart_at_its_second_read_then_reads_every_five_minutes() raises:
    var dir = Scratch.new("mac-schedule")
    var reports = FakeReports()
    var keeper = after_unclean_boot(dir.path)
    var sleeper = _Adding(reports, 3)
    var panics = PanicSource(keeper.copy(), reports.copy())
    run(panics, keeper, TestUnixClock(NOW), sleeper.copy())
    assert_equal(
        _numbers(sleeper.waits()),
        String(JUDGE_AFTER_SECS)
        + ","
        + String(PANIC_PERIOD_SECS)
        + ","
        + String(PANIC_PERIOD_SECS)
        + ","
        + String(PANIC_PERIOD_SECS),
    )
    var health = keeper.health()
    assert_equal(joined(ids(health)), "panic:2b6f9c1e-7d1a-4c3e-9f20-6a1d0e5b8c44,shutdown:boot-2")
    assert_equal(health.events[1].message, "Unexpected restart after a kernel panic (SError)")
    assert_equal(joined(reports.reads()), "serror.panic", "read once in five reads")
    _ = dir^


# Proves a stop during the first wait ends the panic source after its first read, with no restart judged; a panic read at the first
# read is merged at the second. Catches a restart judged at the first read, or the first read's panic forgotten by the second.
def test_the_restart_is_judged_only_at_the_second_read() raises:
    var dir = Scratch.new("mac-schedule-stop")
    var reports = FakeReports.with_files(_one_name("serror.panic"))
    var keeper = after_unclean_boot(dir.path)
    var sleeper = ScriptedSleeper(0)
    var panics = PanicSource(keeper.copy(), reports.copy())
    run(panics, keeper, TestUnixClock(NOW), sleeper.copy())
    assert_equal(_numbers(sleeper.waits()), String(JUDGE_AFTER_SECS))
    assert_equal(joined(ids(keeper.health())), "panic:2b6f9c1e-7d1a-4c3e-9f20-6a1d0e5b8c44")
    _ = poll(panics, keeper, TestUnixClock(NOW))
    assert_equal(keeper.health().events[1].message, "Unexpected restart after a kernel panic (SError)")
    _ = dir^


# Proves the capacity's period: read at the start, again after `CAPACITY_AGAIN_SECS`, then every `CAPACITY_PERIOD_SECS` until
# stopped. Catches a capacity read every minute, or never again after its first read.
def test_the_capacity_is_read_at_start_after_two_minutes_then_daily() raises:
    var dir = Scratch.new("mac-schedule-capacity")
    var keeper = mac_keeper(dir.path, Optional[String]("boot-2"), BOOT)
    var runner = _fixture_runner()
    var sleeper = ScriptedSleeper(2)
    var source = CapacitySource(keeper.copy(), runner.copy())
    run(source, keeper, TestUnixClock(NOW), sleeper.copy())
    assert_equal(
        _numbers(sleeper.waits()),
        String(CAPACITY_AGAIN_SECS) + "," + String(CAPACITY_PERIOD_SECS) + "," + String(CAPACITY_PERIOD_SECS),
    )
    assert_equal(len(runner.calls()), 6, "both programs at each of three reads")
    _ = dir^


# Proves a Mac's sources are its panic reports, its capacity, its disk's SMART verdict and its thermal pressure, and no other host
# has any of them. Making them reads nothing. Catches a Linux host given a Mac's sources, or a Mac missing one.
def test_a_mac_has_its_hardware_sources_and_no_other_host_does() raises:
    var dir = Scratch.new("mac-for-host")
    var keeper = mac_keeper(dir.path, Optional[String]("boot-2"), BOOT)
    var mac = for_host(PlatformKind.MACOS, keeper)
    assert_equal(joined(mac.value().names()), "panic,system_profiler,diskutil,thermal")
    assert_false(Bool(for_host(PlatformKind.LINUX, keeper)))
    assert_false(Bool(for_host(PlatformKind.OPENRC, keeper)))
    assert_equal(len(keeper.health().sources), 0, "nothing read")
    _ = dir^


# Proves the host's directory port lists regular files only (no directory such as `Retired`, no link), with their times, and reads
# at most the bytes asked; a directory or file that is not there is `NotFound`. Catches a retired report or a link read as a panic,
# or a read past its cap.
def test_the_host_directory_lists_regular_files_and_reads_to_its_cap() raises:
    var dir = Scratch.new("mac-report-dir")
    write_private(dir.join("a.panic"), "0123456789".as_bytes())
    mkdir_p(dir.join("Retired"))
    write_private(dir.join("Retired/b.panic"), "x".as_bytes())
    symlink(dir.join("a.panic"), dir.join("link.panic"))
    var host = HostReportDir(dir.path)
    var files = host.list()
    assert_equal(len(files), 1)
    assert_equal(files[0].name, "a.panic")
    assert_true(files[0].modified_unix > 0)
    assert_equal(String(unsafe_from_utf8=Span(host.read("a.panic", 4))), "0123")
    assert_equal(String(unsafe_from_utf8=Span(host.read("a.panic", 64))), "0123456789")
    var missing_kind = -1
    try:
        _ = host.read("none.panic", 4)
    except e:
        missing_kind = e.kind
    assert_equal(missing_kind, IoError.NOT_FOUND, "a file that is not there")
    var gone = HostReportDir(join(dir.path, "gone"))
    var gone_kind = -1
    try:
        _ = gone.list()
    except e:
        gone_kind = e.kind
    assert_equal(gone_kind, IoError.NOT_FOUND, "a directory that is not there")
    assert_equal(MAX_REPORT_BYTES, 256 * 1024)
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
