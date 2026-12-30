# =============================================================================
# test_hardware_sources_ras.mojo -- rasdaemon's database through the daemon's keeper and worker: the first read's records held, the
# source's state following the database (a write in progress, read again, then gone), and the worker polling until stopped.
# =============================================================================
#
# The port of a_poll_holds_records_and_keeps_the_sources_state and the_sources_worker_polls_until_stopped of crates/hostkeeper-
# daemon/tests/rasdaemon.rs, whole (the other tests of that file are in test_rasdaemon.mojo, test_rasdaemon_source.mojo and
# test_sqlite_read*.mojo). The database is written with komira's `db_sqlite` and read while a hot journal (a write in progress) lies
# beside it, with no lock taken: the source reads the file as it is.
#
# Where the Mojo differs from the Rust: the writer is the test file's own `SqlWriter` (the package takes the driver for its tests
# alone, BUCK `test_deps`); the heartbeat's bounds are held by `within_bounds` (testing_core), the stand-in of `check_health`.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from db import DbValue
from db_sqlite import SqliteDatabase
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import SourceStatus

from hostkeeper_steps._sys import mkdir_p, read_text, unlink

from hostkeeper_daemon_health.hardware_sources import poll, run
from hostkeeper_daemon_health.rasdaemon import ABSENT, POLL_SECS, SOURCE, RasdaemonSource
from hostkeeper_daemon_health.hardware_source import HISTORY_PREFIX
from hostkeeper_daemon_health.testing_core import Keeper, within_bounds
from hostkeeper_daemon_health.testing_hardware_sources import ScriptedSleeper, staying_keeper
from hostkeeper_daemon_health.testing_ipmi import TestUnixClock
from hostkeeper_daemon_health.testing_ras import SCHEMA, Writer, hot_journal, journal_of, put_bytes, run_script
from hostkeeper_daemon_health.testing_ras_events import BOOT, CRITICAL, INFO, NOW, T1, mc
from hostkeeper_daemon_health.testing_scratch import Scratch


comptime RT = BlockingRuntime[NoopSink]
"""The runtime the driver's calls are made on: synchronous, it parks on nothing."""


struct SqlWriter(Writer):
    """One connection of SQLite (komira's `db_sqlite`) to a database file, which writes it; it closes when the writer is dropped."""

    var db: SqliteDatabase

    def __init__(out self, path: String) raises:
        self.db = SqliteDatabase(path)

    def try_exec(mut self, sql: String) -> String:
        """Runs one statement; the driver's error text when it failed, empty when it ran."""
        try:
            var rt = RT.new(NoopSink(_placeholder=UInt8(0)))
            ref reactor = rt.reactor()
            _ = self.db.execute[RT](reactor, sql, List[DbValue]())
        except e:
            return String(e)
        return String()


def _host_root(dir: Scratch, sql: String, btime: Optional[UInt64]) raises -> String:
    """A host root under `dir` whose rasdaemon database holds `sql`'s rows, and, with `btime`, whose `proc/stat` says its boot began
    then."""
    var root = dir.join("root")
    mkdir_p(root + "/var/lib/rasdaemon")
    var writer = SqlWriter(root + "/var/lib/rasdaemon/ras-mc_event.db")
    run_script(writer, read_text(SCHEMA))
    run_script(writer, sql)
    if btime:
        mkdir_p(root + "/proc")
        put_bytes(root + "/proc/stat", List[UInt8](String("cpu  1 2 3\nbtime " + String(btime.value()) + "\n").as_bytes()))
    return root^


def _keeper(dir: Scratch) raises -> Keeper:
    var state = dir.join("state")
    mkdir_p(state)
    return staying_keeper(state)


def _state_is(keeper: Keeper, status: Int, reason: String) raises:
    var sources = keeper.health().sources.copy()
    assert_equal(len(sources), 1)
    assert_equal(sources[0].source, SOURCE)
    assert_equal(sources[0].status.value, status)
    assert_equal(sources[0].reason, reason)


# Proves a poll of the source through the daemon's keeper: the first read's records are held (the old one as `info` history, and as of
# the boot before, the host's `proc/stat` saying when this one began); the heartbeat lists the source as read and stays within its
# bounds; a poll that finds nothing new holds nothing and leaves the mark; the source's state follows the database: a write in
# progress (a hot journal beside it, read with no lock) is `unreadable` and keeps the mark, read again it is `ok`, and with the
# database gone `unsupported`. Catches the source's state missing from the heartbeat, an old row raised as news on a host's first
# read, or a mark lost when the database cannot be read.
def test_a_poll_holds_records_and_keeps_the_sources_state() raises:
    var dir = Scratch.new("ras_keeper")
    var root = _host_root(
        dir,
        mc("2026-11-10 04:00:00 +0000", "1", "Uncorrected", "'DIMM_A1'") + mc(T1, "1", "Uncorrected", "'DIMM_A1'"),
        Optional[UInt64](BOOT),
    )
    var keeper = _keeper(dir)
    var clock = TestUnixClock(NOW)
    var source = RasdaemonSource(root)
    assert_equal(poll(source, keeper, clock), 2)
    var health = keeper.health()
    within_bounds(health)
    _state_is(keeper, SourceStatus.SOURCE_STATUS_OK, "")
    assert_equal(len(health.events), 2)
    var message = "Uncorrectable memory error on DIMM_A1: 1 reported"
    assert_equal(health.events[0].severity.value, CRITICAL)
    assert_equal(health.events[0].message, message)
    assert_false(health.events[0].of_previous_boot)
    assert_equal(health.events[1].severity.value, INFO)
    assert_equal(health.events[1].message, String(HISTORY_PREFIX) + message)
    assert_true(health.events[1].of_previous_boot)
    var mark = keeper.mark(SOURCE)
    assert_true(Bool(mark))
    assert_equal(poll(source, keeper, clock), 0)
    assert_equal(keeper.mark(SOURCE).value(), mark.value())

    var path = root + "/var/lib/rasdaemon/ras-mc_event.db"
    put_bytes(journal_of(path), hot_journal())
    assert_equal(poll(source, keeper, clock), 0)
    _state_is(keeper, SourceStatus.SOURCE_STATUS_UNREADABLE, "the database was being written")
    assert_equal(keeper.mark(SOURCE).value(), mark.value())
    unlink(journal_of(path))
    _ = poll(source, keeper, clock)
    _state_is(keeper, SourceStatus.SOURCE_STATUS_OK, "")
    unlink(path)
    _ = poll(source, keeper, clock)
    _state_is(keeper, SourceStatus.SOURCE_STATUS_UNSUPPORTED, ABSENT)
    assert_equal(keeper.mark(SOURCE).value(), mark.value())
    _ = dir^


# Proves the source's worker reads, then waits `POLL_SECS`, and reads again until its wait says stop, under the token `rasdaemon`;
# and that a host whose `proc/stat` cannot be read marks no record of the boot before. Catches a worker that reads once and stops, or
# a record taken for the previous boot's when the boot is not known.
def test_the_sources_worker_polls_until_stopped() raises:
    var dir = Scratch.new("ras_worker")
    var root = _host_root(dir, mc("2026-11-10 04:00:00 +0000", "1", "Uncorrected", "'DIMM_A1'"), Optional[UInt64]())
    var keeper = _keeper(dir)
    var source = RasdaemonSource(root)
    assert_equal(source.name(), SOURCE)
    assert_equal(source.every_secs(), POLL_SECS)
    var sleeper = ScriptedSleeper(1)
    run(source, keeper, TestUnixClock(NOW), sleeper)
    var waits = sleeper.waits()
    assert_equal(len(waits), 2)
    assert_equal(waits[0], POLL_SECS)
    assert_equal(waits[1], POLL_SECS)
    var events = keeper.health().events.copy()
    assert_equal(len(events), 1)
    assert_false(events[0].of_previous_boot)
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
