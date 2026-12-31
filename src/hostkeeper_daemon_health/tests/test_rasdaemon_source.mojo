# =============================================================================
# test_rasdaemon_source.mojo -- rasdaemon's database as a source of the host's hardware: its name and its poll, its boot time from
# the host's `proc/stat`, the mark it hands back, its states by its database; and what it keeps in the state file: the mark's JSON
# as `serde_json` writes it, and the counts it adds to.
# =============================================================================
#
# New in the Mojo port. The Rust tests a_poll_holds_records_and_keeps_the_sources_state and the_sources_worker_polls_until_stopped
# of crates/hostkeeper-daemon/tests/rasdaemon.rs run the source through the daemon's health keeper and its worker (not ported, see
# test_rasdaemon.mojo); the half of them that is this module's is here: the first read's boot time read from `proc/stat` (0 when it
# cannot be read, which marks no record of the boot before), the mark handed back only when it changed, and the source's state as a
# write in progress, then gone, comes and goes. The mark of the state file is held to its bytes (the Rust mark is written by serde's
# derive, which no Rust test of this module compares). Not ported: none beyond those two.
#
# Where the Mojo differs from the Rust: a `SourceRead` has no equality, so its fields are compared.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from db import DbValue
from db_sqlite import SqliteDatabase
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import SourceStatus

from hostkeeper_steps._sys import mkdir_p, read_text, unlink

from hostkeeper_daemon_health.rasdaemon import ABSENT, POLL_SECS, SOURCE, RasdaemonSource, count_in, parse_i64
from hostkeeper_daemon_health.rasdaemon_mark import Mark, Pending
from hostkeeper_daemon_health.testing_ras import SCHEMA, Writer, run_script, hot_journal, journal_of, put_bytes
from hostkeeper_daemon_health.testing_ras_events import BOOT, NOW, T1, mc
from hostkeeper_daemon_health.testing_scratch import Scratch


comptime RT = BlockingRuntime[NoopSink]
"""The runtime the driver's calls are made on: synchronous, it parks on nothing."""


struct SqlWriter(Writer):
    """One connection of SQLite (komira's `db_sqlite`) to a database file, which writes it; it closes when the writer is dropped.
    Held by the test file because the package cannot import the driver (BUCK `_TEST_DEPS`)."""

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


def _old_and_new() -> String:
    return (
        mc("2026-11-10 04:00:00 +0000", "1", "Uncorrected", "'DIMM_A1'")
        + mc(T1, "1", "Uncorrected", "'DIMM_A1'")
    )


# Proves the source reads its database under the host's root: its token and poll, the first read's records (the row older than the
# boot of the host's `proc/stat` of the previous boot, the other not), a mark that is its own; a second read that finds the mark it
# was given hands back no mark and no record, so the state file is not written again; and its state follows the database: a write in
# progress is `unreadable` and keeps no mark, the write ended reads again, the database gone is `unsupported`. Catches a source
# whose boot time is not the host's, one that hands the same mark back at every poll, or a state that stays after its cause is gone.
def test_a_source_reads_its_database_under_the_hosts_root() raises:
    var dir = Scratch.new("ras_source")
    var root = _host_root(dir, _old_and_new(), Optional[UInt64](BOOT))
    var source = RasdaemonSource(root)
    assert_equal(source.name(), "rasdaemon")
    assert_equal(source.every_secs(), POLL_SECS)
    var first = source.read(Optional[String](), NOW)
    assert_equal(first.status.value, SourceStatus.SOURCE_STATUS_OK)
    assert_equal(first.reason, "")
    assert_true(Bool(first.mark))
    assert_equal(len(first.events), 2)
    assert_true(first.events[0].of_previous_boot)
    assert_false(first.events[1].of_previous_boot)
    assert_equal(first.events[0].source, SOURCE)

    var same = source.read(first.mark, NOW)
    assert_equal(same.status.value, SourceStatus.SOURCE_STATUS_OK)
    assert_false(Bool(same.mark))
    assert_equal(len(same.events), 0)

    var path = root + "/var/lib/rasdaemon/ras-mc_event.db"
    put_bytes(journal_of(path), hot_journal())
    var busy = source.read(first.mark, NOW)
    assert_equal(busy.status.value, SourceStatus.SOURCE_STATUS_UNREADABLE)
    assert_equal(busy.reason, "the database was being written")
    assert_false(Bool(busy.mark))
    assert_equal(len(busy.events), 0)
    unlink(journal_of(path))
    var again = source.read(first.mark, NOW)
    assert_equal(again.status.value, SourceStatus.SOURCE_STATUS_OK)
    unlink(path)
    var gone = source.read(first.mark, NOW)
    assert_equal(gone.status.value, SourceStatus.SOURCE_STATUS_UNSUPPORTED)
    assert_equal(gone.reason, ABSENT)
    assert_false(Bool(gone.mark))
    _ = dir^


# Proves the boot time is read once, at the first read: a host whose `proc/stat` cannot be read marks no record of the boot before
# (its old row is of this boot), and a `proc/stat` that appears afterwards is not read. Catches a record taken for the previous boot's
# when the boot is not known, or a boot time read at every poll.
def test_a_host_whose_proc_stat_cannot_be_read_marks_no_record_of_the_boot_before() raises:
    var dir = Scratch.new("ras_no_stat")
    var root = _host_root(dir, _old_and_new(), Optional[UInt64]())
    var source = RasdaemonSource(root)
    var first = source.read(Optional[String](), NOW)
    assert_equal(len(first.events), 2)
    assert_false(first.events[0].of_previous_boot)
    mkdir_p(root + "/proc")
    put_bytes(root + "/proc/stat", List[UInt8](String("btime " + String(BOOT) + "\n").as_bytes()))
    var second = source.read(Optional[String](), NOW)
    assert_false(second.events[0].of_previous_boot)
    var fresh = RasdaemonSource(root)
    assert_true(fresh.read(Optional[String](), NOW).events[0].of_previous_boot)
    _ = dir^


# Proves the mark is written as `serde_json` writes the derive: the ids in the order of their tables' names, each count's members in
# the order of its fields, a text escaped as JSON escapes it (a quote, a backslash, a newline, a tab, a control character as `\u00xx`,
# any other character as it is); read back, it is the mark; a member that is absent is its default, one of a later release is
# ignored. Catches a mark whose bytes differ from the Rust's (the state file's mark would then not be read by the other build).
def test_the_mark_is_the_json_serde_writes_and_reads_back() raises:
    var mark = Mark()
    mark.set_id("mc_event", 3)
    mark.set_id("aer_event", 1)
    mark.set_id("mc_event", 4)
    assert_equal(mark.id_of("mc_event").value(), Int64(4))
    assert_false(Bool(mark.id_of("none")))
    var raw = "a" + chr(92) + "b" + chr(10) + "c" + chr(9) + "d" + chr(1) + "é"
    mark.pending.append(Pending("mc_event", 'DIMM "A"', 5, 2, 18000, 7, raw))
    mark.pending.append(Pending("aer_event", "0000:3b:00.0", 6, -3, 21600, 1, ""))
    var text = mark.to_json()
    assert_equal(
        text,
        '{"ids":{"aer_event":1,"mc_event":4},"pending":[{"table":"mc_event","subject":"DIMM \\"A\\"","hour":5,"first_id":2,'
        + '"first_unix":18000,"count":7,"raw":"a\\\\b\\nc\\td\\u0001é"},{"table":"aer_event","subject":"0000:3b:00.0","hour":6,'
        + '"first_id":-3,"first_unix":21600,"count":1,"raw":""}]}',
    )
    var back = Mark.from_json(text)
    assert_equal(back.to_json(), text)
    assert_equal(back.pending[0].raw, raw)
    assert_equal(back.pending[1].first_id, Int64(-3))
    assert_equal(Mark().to_json(), '{"ids":{},"pending":[]}')
    var empty = Mark.from_json("{}")
    assert_equal(len(empty.ids), 0)
    assert_equal(len(empty.pending), 0)
    var partial = Mark.from_json('{"pending":[{"table":"mc_event","count":2}],"extra":[1]}')
    assert_equal(len(partial.pending), 1)
    assert_equal(partial.pending[0].table, "mc_event")
    assert_equal(partial.pending[0].subject, "")
    assert_equal(partial.pending[0].count, UInt64(2))
    assert_equal(partial.pending[0].hour, UInt64(0))
    var full = Mark.from_json(
        '{"ids":{"b":2,"a":1},"pending":[{"table":"t","subject":"s","hour":1,"first_id":2,"first_unix":3,"count":4,"raw":"r"}]}'
    )
    assert_equal(full.to_json(), '{"ids":{"a":1,"b":2},"pending":[{"table":"t","subject":"s","hour":1,"first_id":2,"first_unix":3,"count":4,"raw":"r"}]}')


def _shape(text: String) raises -> String:
    """What reading the mark `text` is refused with."""
    try:
        _ = Mark.from_json(text)
    except e:
        return String(e)
    raise Error("the mark was read: " + text)


# Proves a mark of the wrong shape is refused with serde's words for it: not an object, ids that are no map or whose count is no
# integer of 64 bits, pending that is no list or whose entry is no object or has a member of the wrong type or out of range, and a
# text that is not JSON. Catches a broken mark read as an empty one without a word of it in the log.
def test_a_mark_of_the_wrong_shape_is_refused_in_serdes_words() raises:
    assert_equal(_shape("[]"), "invalid type: sequence, expected struct Mark")
    assert_equal(_shape('{"ids":[]}'), "invalid type: sequence, expected a map")
    assert_equal(_shape('{"ids":{"a":1.5}}'), "invalid type: floating point `1.5`, expected i64")
    assert_equal(_shape('{"ids":{"a":"x"}}'), 'invalid type: string "x", expected i64')
    assert_equal(
        _shape('{"ids":{"a":9223372036854775808}}'), "invalid value: integer `9223372036854775808`, expected i64"
    )
    assert_equal(_shape('{"pending":{}}'), "invalid type: map, expected a sequence")
    assert_equal(_shape('{"pending":[1]}'), "invalid type: integer `1`, expected struct Pending")
    assert_equal(_shape('{"pending":[{"table":1}]}'), "invalid type: integer `1`, expected a string")
    assert_equal(_shape('{"pending":[{"subject":null}]}'), "invalid type: null, expected a string")
    assert_equal(_shape('{"pending":[{"raw":true}]}'), "invalid type: boolean `true`, expected a string")
    assert_equal(_shape('{"pending":[{"hour":-1}]}'), "invalid value: integer `-1`, expected u64")
    assert_equal(_shape('{"pending":[{"first_unix":1.5}]}'), "invalid type: floating point `1.5`, expected u64")
    assert_equal(_shape('{"pending":[{"count":"x"}]}'), 'invalid type: string "x", expected u64')
    assert_equal(_shape('{"pending":[{"first_id":"x"}]}'), 'invalid type: string "x", expected i64')
    assert_true(_shape("not json").byte_length() > 0)


# Proves `parse_i64` is Rust's `str::parse::<i64>`: an optional sign and digits, nothing else, within 64 bits. Catches a number read
# with white space or a letter in it, or past the range wrapped.
def test_parse_i64_is_rusts_parse() raises:
    assert_equal(parse_i64("0").value(), Int64(0))
    assert_equal(parse_i64("12").value(), Int64(12))
    assert_equal(parse_i64("+12").value(), Int64(12))
    assert_equal(parse_i64("-12").value(), Int64(-12))
    assert_equal(parse_i64("007").value(), Int64(7))
    assert_equal(parse_i64("9223372036854775807").value(), Int64.max)
    assert_equal(parse_i64("-9223372036854775808").value(), Int64.min)
    var refused = List[String]()
    refused.append("")
    refused.append("+")
    refused.append("-")
    refused.append("1x")
    refused.append("x1")
    refused.append(" 1")
    refused.append("1 ")
    refused.append("1.5")
    refused.append("9223372036854775808")
    refused.append("-9223372036854775809")
    refused.append("18446744073709551616")
    refused.append("99999999999999999999")
    for i in range(len(refused)):
        assert_false(Bool(parse_i64(refused[i])), refused[i])


# Proves a count is added to the count of its table, subject and hour, its row becoming the count's `raw`, and is a count of its own
# for another subject, hour or table; a count past 64 bits stays at the most. Catches an hour's errors counted twice, or a count that
# wraps to a small one.
def test_a_count_is_added_to_the_count_of_its_subject_and_hour() raises:
    var pending = List[Pending]()
    count_in(pending, Pending("mc_event", "DIMM_A1", 5, 1, 100, 2, "first"))
    count_in(pending, Pending("mc_event", "DIMM_A1", 5, 2, 200, 3, "second"))
    count_in(pending, Pending("mc_event", "DIMM_A1", 6, 3, 300, 1, "other hour"))
    count_in(pending, Pending("mc_event", "DIMM_B1", 5, 4, 400, 1, "other subject"))
    count_in(pending, Pending("aer_event", "DIMM_A1", 5, 5, 500, 1, "other table"))
    assert_equal(len(pending), 4)
    assert_equal(pending[0].count, UInt64(5))
    assert_equal(pending[0].raw, "second")
    assert_equal(pending[0].first_id, Int64(1))
    assert_equal(pending[0].first_unix, UInt64(100))
    count_in(pending, Pending("mc_event", "DIMM_A1", 5, 6, 600, UInt64.max, "huge"))
    assert_equal(pending[0].count, UInt64.max)
    assert_equal(pending[0].raw, "huge")
    assert_equal(len(pending), 4)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
