# =============================================================================
# test_hardware_sources.mojo -- the daemon's hardware sources: a worker reads, waits its period and stops when told; each source
# gets a worker of its own; the sources of each kind of host; the names the coordinator expects.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/hardware_sources.rs, in part (6 of its 10 tests): a_worker_reads_waits_its_period_and_
# stops_when_told, each_source_gets_a_worker_of_its_own, a_linux_host_reads_smart_hwmon_rasdaemon_the_kernel_and_the_sel_and_a_mac_
# nothing_yet, the_host_sources_are_started_on_the_dispatch_and_read_nothing_before, poll_hands_the_read_to_the_keeper_at_the_clocks_
# second and the_daemon_starts_its_host_sources_only_when_it_keeps_a_health_state; and of crates/hostkeeper-daemon/src/
# hardware_sources_expected_tests.rs, the_expected_sources_are_the_names_the_daemon_reports (its Linux half). The other four tests of
# the Rust file are the keeper's (`HealthKeeper.read()`), in test_host_health_states.mojo:
# a_read_with_no_mark_and_no_record_leaves_no_first_read and a_read_with_records_and_no_mark_keeps_the_mark_it_had are
# test_a_read_with_neither_mark_nor_records_leaves_the_file_as_it_was; a_source_state_is_cut_to_its_bounds_and_at_most_twelve_are_sent
# is test_a_state_and_its_reason_are_cut_to_their_bounds and test_a_heartbeat_lists_twelve_states_in_the_order_of_their_tokens; and
# the_health_carries_fewer_records_when_the_states_would_break_its_bound keeps its name.
#
# Not ported: the Mac halves of the Rust's tests, which are test_mac_health_sources.mojo's (a Mac's four sources); here a Mac's
# worker threads are counted beside the Linux ones.
#
# Where the Mojo differs from the Rust: a worker started on `CountingDispatch` is counted by its thread name and never run (the Rust
# `ManualDispatch::pending`), and one on `InlineDispatch` is run in place, so no test starts a thread that races it; the sleeper is a
# value copied for each worker; added here, the tests of what the Mojo adds: the thread names, `ThreadDispatch`, the flag of the
# daemon's wait, and the test dispatches' own lines.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HardwareEvent, SourceStatus

from hostkeeper_steps.deadman import StopFlag
from hostkeeper_steps.fakes import FakeClock, Notes

from hostkeeper_daemon_health.hardware_source import SourceRead
from hostkeeper_daemon_health.hardware_sources import (
    ThreadDispatch,
    at_host,
    for_host,
    poll,
    run,
    start_source,
    start_host,
    thread_name,
)
from hostkeeper_daemon_health.kernel_log import SOURCE as JOURNAL
from hostkeeper_daemon_health.kernel_sources import KernelBoot
from hostkeeper_daemon_health.link_seam import ClockSleeper
from hostkeeper_daemon_health.platform_kind import PlatformKind
from hostkeeper_daemon_health.rasdaemon import SOURCE as RASDAEMON
from hostkeeper_daemon_health.sel_source import SOURCE as SEL
from hostkeeper_daemon_health.smart import SOURCE as SMART
from hostkeeper_daemon_health.testing_core import NOW, NotesLog, WARNING, Keeper, event
from hostkeeper_daemon_health.testing_hardware_sources import (
    EVERY,
    Asked,
    CountingDispatch,
    FailingBody,
    InlineDispatch,
    QuietBody,
    Scripted,
    ScriptedSleeper,
    staying_keeper,
)
from hostkeeper_daemon_health.testing_ipmi import TestUnixClock
from hostkeeper_daemon_health.testing_scratch import Scratch


def _one(id: String) -> List[HardwareEvent]:
    var out = List[HardwareEvent]()
    out.append(event(id, WARNING, NOW, "fake"))
    return out^


def _joined(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    return out^


def _nums(items: List[UInt64]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += String(items[i])
    return out^


def _marks(asked: Asked) -> String:
    var out = String()
    for i in range(asked.count()):
        if i > 0:
            out += ","
        var mark = asked.mark(i)
        if mark:
            out += mark.value()
        else:
            out += "none"
        out += "@" + String(asked.now(i))
    return out^


# Proves a worker reads at once, waits its period on its sleeper after each read, hands each read the mark the one before kept, and
# stops when the sleeper says stop: three reads, three waits of the source's period, the first read's record held. Catches a worker
# that stops before the sleeper says so, waits another time than the source's, or hands a read the mark of none or of an earlier read.
def test_a_worker_reads_waits_its_period_and_stops_when_told() raises:
    var dir = Scratch.new("sources_run")
    var keeper = staying_keeper(dir.path)
    var asked = Asked()
    var reads = List[SourceRead]()
    reads.append(SourceRead.ok("m1", _one("a")))
    var source = Scripted("fake", reads^, asked)
    var sleeper = ScriptedSleeper(2)
    run(source, keeper, TestUnixClock(NOW), sleeper)
    assert_equal(_nums(sleeper.waits()), String(EVERY) + "," + String(EVERY) + "," + String(EVERY))
    assert_equal(_marks(asked), "none@" + String(NOW) + ",m1@" + String(NOW) + ",steady@" + String(NOW))
    assert_equal(len(keeper.health().events), 1)
    _ = dir^


# Proves each source gets a worker of its own, named after its token, started and not run until the dispatch runs it; run in place,
# each reads once, and the keeper lists both states in the order of the tokens, the failing source's reason with it. Catches a source
# started on the thread of another, a worker run before it is started, or a failing source that stops the others.
def test_each_source_gets_a_worker_of_its_own() raises:
    var dir = Scratch.new("sources_start")
    var keeper = staying_keeper(dir.path)
    var first_asked = Asked()
    var second_asked = Asked()
    var failing = List[SourceRead]()
    failing.append(SourceRead.unreadable("timed out"))
    var counting = CountingDispatch()
    start_source(Scripted("one", List[SourceRead](), first_asked), keeper, TestUnixClock(NOW), ScriptedSleeper(0), counting)
    start_source(Scripted("two", failing^, second_asked), keeper, TestUnixClock(NOW), ScriptedSleeper(0), counting)
    assert_equal(_joined(counting.names()), "hk-one,hk-two")
    assert_equal(first_asked.count() + second_asked.count(), 0, "none run yet")

    var failing_again = List[SourceRead]()
    failing_again.append(SourceRead.unreadable("timed out"))
    var inline = InlineDispatch()
    start_source(Scripted("one", List[SourceRead](), first_asked), keeper, TestUnixClock(NOW), ScriptedSleeper(0), inline)
    start_source(Scripted("two", failing_again^, second_asked), keeper, TestUnixClock(NOW), ScriptedSleeper(0), inline)
    assert_equal(_joined(inline.lines.lines()), "ran hk-one,ran hk-two")
    assert_equal(first_asked.count(), 1)
    assert_equal(second_asked.count(), 1)
    var sources_of = keeper.health().sources.copy()
    assert_equal(len(sources_of), 2)
    assert_equal(sources_of[0].source, "one")
    assert_equal(sources_of[0].status.value, SourceStatus.SOURCE_STATUS_OK)
    assert_equal(sources_of[0].reason, "")
    assert_equal(sources_of[1].source, "two")
    assert_equal(sources_of[1].status.value, SourceStatus.SOURCE_STATUS_UNREADABLE)
    assert_equal(sources_of[1].reason, "timed out")
    _ = dir^


# Proves a Linux host (systemd or OpenRC) reads SMART, hwmon, rasdaemon, the kernel's log and files and the BMC's event log, in that
# order and each by its token, and a Mac none of them (its own four are `mac_health`'s); nothing is read to say so. Catches a source left out of a host, one added to a Mac,
# or OpenRC taken for another platform.
def test_a_linux_host_reads_smart_hwmon_rasdaemon_the_kernel_and_the_sel_and_a_mac_its_own_four() raises:
    var boot = KernelBoot("", 0)
    var linux = "smart,hwmon,rasdaemon,journal,sysfs,sel"
    var systemd = for_host(PlatformKind.LINUX, "/nonexistent", "/nonexistent/smartctl", boot)
    assert_equal(_joined(systemd.value().names()), linux)
    var openrc = for_host(PlatformKind.OPENRC, "/nonexistent", "/nonexistent/smartctl", boot)
    assert_equal(_joined(openrc.value().names()), linux)
    assert_false(Bool(for_host(PlatformKind.MACOS, "/nonexistent", "/nonexistent/smartctl", boot)))


# Proves the host's sources are each started on the dispatch, under the name of their token, and nothing is read before: the keeper
# lists no state; a Mac starts its four. Catches a source read on the thread that starts the others, or a worker not started.
def test_the_host_sources_are_started_on_the_dispatch_and_read_nothing_before() raises:
    var dir = Scratch.new("sources_at_host")
    var keeper = staying_keeper(dir.path)
    var dispatch = CountingDispatch()
    at_host(PlatformKind.LINUX, keeper, TestUnixClock(NOW), ScriptedSleeper(0), dispatch)
    assert_equal(_joined(dispatch.names()), "hk-smart,hk-hwmon,hk-rasdaemon,hk-journal,hk-sysfs,hk-sel")
    var mac = CountingDispatch()
    at_host(PlatformKind.MACOS, keeper, TestUnixClock(NOW), ScriptedSleeper(0), mac)
    assert_equal(_joined(mac.names()), "hk-panic,hk-system_profi,hk-diskutil,hk-thermal")
    assert_equal(len(keeper.health().sources), 0, "nothing read yet")
    _ = dir^


# Proves one poll hands the keeper the read of the second the clock gives, with the mark the keeper kept (none before the first read),
# and the keeper keeps the new mark; the poll answers how many records it holds now. Catches a read at another second than the
# clock's, or a mark not kept.
def test_poll_hands_the_read_to_the_keeper_at_the_clocks_second() raises:
    var dir = Scratch.new("sources_poll")
    var keeper = staying_keeper(dir.path)
    var asked = Asked()
    var reads = List[SourceRead]()
    reads.append(SourceRead.ok("m", _one("p")))
    var source = Scripted("fake", reads^, asked)
    assert_equal(poll(source, keeper, TestUnixClock(NOW + 5)), 1)
    assert_equal(_marks(asked), "none@" + String(NOW + 5))
    assert_equal(keeper.mark("fake").value(), "m")
    _ = dir^


# Proves the daemon starts the host's sources only when it keeps a health state: with none it starts nothing, with one a worker for
# each source, none run yet. Catches sources started on a host whose state file is not kept.
def test_the_daemon_starts_its_host_sources_only_when_it_keeps_a_health_state() raises:
    var dir = Scratch.new("sources_start_host")
    var keeper = staying_keeper(dir.path)
    var waits = FakeClock()
    var stop = StopFlag()
    var none = CountingDispatch()
    start_host(PlatformKind.LINUX, Optional[Keeper](), TestUnixClock(NOW), waits, stop, none)
    assert_equal(len(none.names()), 0)
    var linux = CountingDispatch()
    start_host(PlatformKind.LINUX, Optional[Keeper](keeper.copy()), TestUnixClock(NOW), waits, stop, linux)
    assert_equal(len(linux.names()), 6, "one worker per source, none run yet")
    assert_equal(len(keeper.health().sources), 0)
    _ = dir^


# Proves a worker waiting on the daemon's clock waits the source's period on it and ends once the stop flag is set at the end of the
# wait: one read, one wait of the period on the clock. Catches a worker that goes on after its flag is set, or waits on another clock.
def test_a_worker_waiting_on_the_daemons_clock_stops_once_its_flag_is_set() raises:
    var dir = Scratch.new("sources_flag")
    var keeper = staying_keeper(dir.path)
    var asked = Asked()
    var source = Scripted("fake", List[SourceRead](), asked)
    var waits = FakeClock()
    var stop = StopFlag()
    stop.request()
    run(source, keeper, TestUnixClock(NOW), ClockSleeper(waits, stop))
    assert_equal(asked.count(), 1)
    assert_equal(_nums(waits.slept()), String(EVERY))
    _ = dir^


# Proves a worker's thread name is `hk-` and the first 12 bytes of the source's token, cut at a character boundary, so that it is
# at most the 15 bytes of a thread name. Catches a long token whose worker could not start for its name.
def test_a_thread_is_named_after_its_source_in_at_most_15_bytes() raises:
    assert_equal(thread_name("sel"), "hk-sel")
    assert_equal(thread_name("rasdaemon"), "hk-rasdaemon")
    assert_equal(thread_name("abcdefghijklm"), "hk-abcdefghijkl")
    assert_equal(thread_name("abcdefghijkéz").byte_length(), 14, "cut before the character that would pass the bound")


# Proves the production dispatch starts a body on a thread, and a thread that cannot start (a name past 15 bytes) is a line in its
# log, not a failure of the daemon. Catches a daemon that stops at the first worker that cannot start, or one that says nothing.
def test_a_thread_that_cannot_start_is_a_line_in_the_log() raises:
    var notes = Notes()
    var dispatch = ThreadDispatch(NotesLog(notes))
    dispatch.start("hk-quiet", QuietBody())
    assert_equal(len(notes.lines()), 0, "started")
    dispatch.start("hk-a-name-past-the-bound", QuietBody())
    var lines = notes.lines()
    assert_equal(len(lines), 1)
    assert_true(lines[0].startswith("the hardware worker hk-a-name-past-the-bound could not start: "), lines[0])


# Proves the dispatch of the tests that runs a body in place says that it ran, and says why a body that raised did not end. Catches a
# test dispatch that hides a body's failure.
def test_an_inline_dispatch_says_what_became_of_each_body() raises:
    var dispatch = InlineDispatch()
    dispatch.start("hk-quiet", QuietBody())
    dispatch.start("hk-broken", FailingBody())
    assert_equal(_joined(dispatch.lines.lines()), "ran hk-quiet,failed hk-broken: it broke")


# Proves the names the coordinator expects of a Linux host's sources (the BMC's event log, rasdaemon, SMART and the kernel's log:
# the proto's `EXPECTED_LINUX_SOURCES`, which `host_not_monitored` is derived from) are the tokens the daemon's sources report their
# states by. Catches a source renamed in the daemon and not in the coordinator's list (whose host would never be told not monitored
# again), or the other way round (every host of the platform told so for good).
def test_the_expected_sources_are_the_names_the_daemon_reports() raises:
    var expected = List[String]()
    expected.append(String(SEL))
    expected.append(String(RASDAEMON))
    expected.append(String(SMART))
    expected.append(String(JOURNAL))
    assert_equal(_joined(expected), "sel,rasdaemon,smart,journal")
    var sources = for_host(PlatformKind.LINUX, "/nonexistent", "/nonexistent/smartctl", KernelBoot("", 0))
    var named = sources.value().names()
    for i in range(len(expected)):
        var found = False
        for j in range(len(named)):
            if named[j] == expected[i]:
                found = True
        assert_true(found, expected[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
