# =============================================================================
# test_rasdaemon.mojo -- rasdaemon's database read into hardware event records, over a fixture database SQLite makes in a scratch
# directory with rasdaemon's own tables (`fixtures/rasdaemon/schema.sql`): each table's rows normalized and compared whole,
# corrected errors and failed disk requests counted an hour at a time, new rows only by the mark, a database made again, the
# bounds of one poll, the source states (no file, no table, an empty table, WAL, a write in progress, not SQLite). No real
# `/var/lib` or `/proc`, no real clock.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/rasdaemon.rs, the tests of the reader `read` (11 of its 13 tests):
# each_row_is_normalized_to_its_record, values_of_other_types_are_read_as_meant, corrected_errors_are_counted_an_hour_at_a_time,
# the_counted_hours_are_bounded, only_new_rows_are_read_and_a_database_made_again_is_read_whole,
# a_mark_that_does_not_parse_or_is_of_a_later_release_reads, a_poll_reads_a_bounded_number_of_rows_but_the_first,
# a_row_before_the_boot_is_of_the_previous_boot, rasdaemons_times_read_in_their_zone,
# an_empty_memory_table_is_a_source_that_is_read and a_database_that_is_not_there_or_cannot_be_read_says_why.
#
# Not ported (they run the daemon's health keeper and the source's worker, the files `host_health` and `hardware_sources`, which
# another part of this step ports and the heartbeat's loop of step H18 runs): a_poll_holds_records_and_keeps_the_sources_state and
# the_sources_worker_polls_until_stopped. What they hold of this module (the source's states by its database, its mark, the boot
# time from the host's `proc/stat`) is in test_rasdaemon_source.mojo; the keeper's half (history, the heartbeat's bounds, the
# worker) is the keeper's tests'.
#
# Where the Mojo differs from the Rust: the database is written with komira's `db_sqlite` (statement by statement, `testing_ras`),
# the records compared are the text of all their fields (`render`), the mark is parsed by `Mark.from_json`, and the table of the
# time cases is two lists (a time that is none is -1).
#
# Files read, staged by the BUCK `test_data` of this file: `fixtures/rasdaemon/schema.sql` from
# //crates/hostkeeper-daemon:tests/fixtures/rasdaemon (the same file the Rust test includes).
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from db import DbValue
from db_sqlite import SqliteDatabase
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HardwareEvent, SourceStatus

from hostkeeper_steps._sys import unlink

from hostkeeper_daemon_health.rasdaemon import (
    ABSENT,
    MAX_PENDING,
    MAX_ROWS,
    NO_TABLES,
    SOURCE,
    parse_time,
    read,
)
from hostkeeper_daemon_health.testing_ras import Writer, run_script, more, ras_database, put_bytes, hot_journal, journal_of, strings, assert_strings
from hostkeeper_daemon_health.testing_ras_events import (
    BOOT,
    CPU,
    CRITICAL,
    DISK,
    HOUR_NOW,
    INFO,
    MEMORY,
    NOW,
    PCIE,
    T1,
    T1_UNIX,
    T2,
    T2_UNIX,
    T3,
    T4,
    T4_UNIX,
    T5,
    T5_UNIX,
    T6,
    WARNING,
    assert_events,
    first_read,
    found,
    ids,
    mark_of,
    mc,
    record,
    shut,
)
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


def _events(*items: HardwareEvent) -> List[HardwareEvent]:
    var out = List[HardwareEvent]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def _row(t: String, n: Int, label: String) -> String:
    """The `raw` of a corrected memory row."""
    return t + " | Corrected | count " + String(n) + " | ecc | " + label + " | "


def _many(n: Int, t: String) -> String:
    """`n` rows of `mc_event` at `t`, from one recursive query."""
    return (
        "INSERT INTO mc_event (timestamp, err_count, err_type, err_msg, label) "
        + "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < "
        + String(n)
        + ") SELECT '"
        + t
        + "', 1, 'Uncorrected', 'x', 'DIMM_A1' FROM n;"
    )


def _hex2(n: Int) -> String:
    var digits = String("0123456789abcdef")
    var bytes = digits.as_bytes()
    return String(chr(Int(bytes[n // 16]))) + String(chr(Int(bytes[n % 16])))


# Proves each row of the tables that is a record of its own is normalized to exactly its record, compared whole: memory errors
# uncorrected, fatal, deferred, of type `Info` and of a type not known before (by DIMM label, or by memory controller with none),
# machine checks with the uncorrected bit and with no status (by socket), fatal, non-fatal and unknown PCIe errors (by device), and
# a memory failure; the table the daemon does not read is passed over. Catches a severity, code, subject or message of the wrong
# table or type, a `raw` that is not the row, an `event_id` that is not the table, rowid and time.
def test_each_row_is_normalized_to_its_record() raises:
    var dir = Scratch.new("ras_rows")
    var path = ras_database[SqlWriter](
        dir,
        "INSERT INTO mc_event (timestamp, err_count, err_type, err_msg, label, mc, driver_detail) VALUES "
        + "('" + T1 + "', 2, 'Uncorrected', 'read error', 'DIMM_A1', 0, 'ch 0'), "
        + "('" + T1 + "', 1, 'Fatal', 'read error', 'DIMM_A1', 0, NULL), "
        + "('" + T1 + "', 1, 'Deferred', 'poison', 'DIMM_B2', 0, NULL), "
        + "('" + T1 + "', 1, 'Info', 'scrub done', 'DIMM_B2', 0, NULL), "
        + "('" + T1 + "', 0, 'Weird', NULL, NULL, 1, NULL); "
        + "INSERT INTO mce_record (timestamp, status, cpu, socketid, bank, bank_name, error_msg, mcistatus_msg, mc_location) VALUES "
        + "('" + T1 + "', -4755801206494854144, 12, 1, 4, 'Intel MCA', 'memory read error', 'Uncorrected_error', NULL), "
        + "('" + T1 + "', NULL, NULL, 0, 2, NULL, NULL, NULL, NULL); "
        + "INSERT INTO aer_event (timestamp, dev_name, err_type, err_msg) VALUES "
        + "('" + T1 + "', '0000:3b:00.0', 'Uncorrected (Fatal)', 'Completion Timeout'), "
        + "('" + T1 + "', '0000:3b:00.0', 'Uncorrected (Non-Fatal)', 'Poisoned TLP'), "
        + "('" + T1 + "', '0000:5e:00.0', 'Odd', 'x'); "
        + "INSERT INTO mf_event (timestamp, pfn, page_type, action_result) VALUES "
        + "('" + T1 + "', '0x1a2b3c', 'dirty LRU page', 'Recovered'); "
        + "INSERT INTO devlink_event (timestamp, msg) VALUES ('" + T1 + "', 'not read')",
    )
    var read_found = first_read(path)
    var mc_event = String("mc_event")
    var mce = String("mce_record")
    var aer = String("aer_event")
    assert_events(
        read_found.events,
        _events(
            record(
                mc_event, 1, T1_UNIX, MEMORY, CRITICAL, "memory_uncorrectable", "DIMM_A1",
                "Uncorrectable memory error on DIMM_A1: 2 reported",
                T1 + " | Uncorrected | count 2 | read error | DIMM_A1 | ch 0",
            ),
            record(
                mc_event, 2, T1_UNIX, MEMORY, CRITICAL, "memory_uncorrectable", "DIMM_A1",
                "Uncorrectable memory error on DIMM_A1: 1 reported",
                T1 + " | Fatal | count 1 | read error | DIMM_A1 | ",
            ),
            record(
                mc_event, 3, T1_UNIX, MEMORY, WARNING, "memory_deferred", "DIMM_B2",
                "Deferred memory error on DIMM_B2: 1 reported",
                T1 + " | Deferred | count 1 | poison | DIMM_B2 | ",
            ),
            record(
                mc_event, 4, T1_UNIX, MEMORY, INFO, "memory_info", "DIMM_B2", "Memory event on DIMM_B2: scrub done",
                T1 + " | Info | count 1 | scrub done | DIMM_B2 | ",
            ),
            record(
                mc_event, 5, T1_UNIX, MEMORY, WARNING, "memory_error", "mc1",
                "Memory error (Weird) on mc1: 1 reported", T1 + " | Weird | count 1 |  |  | ",
            ),
            record(
                mce, 1, T1_UNIX, CPU, CRITICAL, "cpu_machine_check", "CPU 1",
                "Uncorrected machine check on CPU 1, bank 4",
                T1 + " | cpu 12 | bank 4 Intel MCA | status 0xbe00000000800400 | memory read error | Uncorrected_error | ",
            ),
            record(
                mce, 2, T1_UNIX, CPU, WARNING, "cpu_machine_check", "CPU 0",
                "Machine check on CPU 0, bank 2, with no status", T1 + " | cpu 0 | bank 2  | status none |  |  | ",
            ),
            record(
                aer, 1, T1_UNIX, PCIE, CRITICAL, "pcie_fatal", "0000:3b:00.0", "Fatal PCIe error on 0000:3b:00.0",
                T1 + " | 0000:3b:00.0 | Uncorrected (Fatal) | Completion Timeout",
            ),
            record(
                aer, 2, T1_UNIX, PCIE, CRITICAL, "pcie_uncorrected", "0000:3b:00.0",
                "Uncorrected PCIe error on 0000:3b:00.0", T1 + " | 0000:3b:00.0 | Uncorrected (Non-Fatal) | Poisoned TLP",
            ),
            record(
                aer, 3, T1_UNIX, PCIE, WARNING, "pcie_error", "0000:5e:00.0", "PCIe error (Odd) on 0000:5e:00.0",
                T1 + " | 0000:5e:00.0 | Odd | x",
            ),
            record(
                String("mf_event"), 1, T1_UNIX, MEMORY, CRITICAL, "memory_failure", "memory",
                "Memory failure at page 0x1a2b3c (dirty LRU page): Recovered",
                T1 + " | pfn 0x1a2b3c | dirty LRU page | Recovered",
            ),
        ),
    )
    var mark = mark_of(read_found)
    assert_equal(len(mark.ids), 5)
    var tables = strings("aer_event", "disk_errors", "mc_event", "mce_record", "mf_event")
    var last = List[Int]()
    last.append(3)
    last.append(0)
    last.append(5)
    last.append(2)
    last.append(1)
    for i in range(5):
        assert_equal(mark.ids[i].table, tables[i])
        assert_equal(mark.ids[i].id, Int64(last[i]))
    assert_equal(len(mark.pending), 0)
    _ = dir^


# Proves a value SQLite kept in another type than its column's is read as rasdaemon meant it: a count that is no number (1), a label
# kept as a blob, a message written as a real (text by the column's affinity), a status written as text (an integer by the column's,
# its uncorrected bit set), a CPU kept as a real and a bank as a blob (neither a number: 0), a sector kept as a real; and a time that
# is not one is 0, in the record's id too. Catches a row whose values are not of their declared type dropped, or read as zero where
# it holds the value.
def test_values_of_other_types_are_read_as_meant() raises:
    var dir = Scratch.new("ras_types")
    var path = ras_database[SqlWriter](
        dir,
        "INSERT INTO mc_event (timestamp, err_count, err_type, err_msg, label) VALUES "
        + "('" + T1 + "', '3x', 'Uncorrected', 2.5, X'44494d4d5f4331'); "
        + "INSERT INTO mce_record (timestamp, status, cpu, socketid, bank) VALUES "
        + "('garbage', '2305843009213693952', 1.5, NULL, X'01'); "
        + "INSERT INTO disk_errors (timestamp, dev, sector, nr_sector, error, rwbs, cmd) VALUES "
        + "('" + T1 + "', 'sdb', 1.5, 8, 'e', 'R', 'c')",
    )
    var read_found = first_read(path)
    assert_events(
        read_found.events,
        _events(
            record(
                String("mc_event"), 1, T1_UNIX, MEMORY, CRITICAL, "memory_uncorrectable", "DIMM_C1",
                "Uncorrectable memory error on DIMM_C1: 1 reported", T1 + " | Uncorrected | count 1 | 2.5 | DIMM_C1 | ",
            ),
            record(
                String("mce_record"), 1, 0, CPU, CRITICAL, "cpu_machine_check", "CPU 0",
                "Uncorrected machine check on CPU 0, bank 0", "garbage | cpu 0 | bank 0  | status 0x2000000000000000 |  |  | ",
            ),
            record(
                String("disk_errors"), 1, T1_UNIX, DISK, WARNING, "io_error", "sdb", "1 I/O errors on sdb in the hour",
                T1 + " | sdb | sector 1.5 | 8 sectors | e | R | c",
            ),
        ),
    )
    _ = dir^


# Proves corrected errors and failed disk requests are counted an hour at a time, one record per subject and hour: a DIMM's corrected
# errors by their `err_count` (a null one 1), a CPU's corrected machine checks, a device's corrected PCIe errors (`info`), a disk's
# failed requests (`warning`, a disk with no name `disk`); each record has the hour's first row's id and time and its last row's
# `raw`; the hour not over yet is counted in the mark, then made one record, with the rows that came in it since, once it is over.
# Catches a record per corrected row (24 a day becomes thousands), a count that drops rows, an hour's record sent before the hour is
# over, or twice.
def test_corrected_errors_are_counted_an_hour_at_a_time() raises:
    var dir = Scratch.new("ras_counted")
    var d1 = String("'DIMM_D1'")
    var corrected = String("Corrected")
    var path = ras_database[SqlWriter](
        dir,
        mc(T1, "5", corrected, d1)
        + mc(T2, "'3'", corrected, d1)
        + mc(T3, "NULL", corrected, d1)
        + mc(T4, "1", corrected, d1)
        + mc(T5, "1", corrected, d1)
        + mc(T2, "2", corrected, "'DIMM_D2'")
        + " INSERT INTO mce_record (timestamp, status, socketid, bank) VALUES "
        + "('" + T1 + "', -7205759403792727755, 0, 7), ('" + T2 + "', -7205759403792727755, 0, 7); "
        + "INSERT INTO aer_event (timestamp, dev_name, err_type, err_msg) VALUES "
        + "('" + T4 + "', '0000:3b:00.0', 'Corrected', 'Bad TLP'); "
        + "INSERT INTO disk_errors (timestamp, dev, sector, nr_sector, error, rwbs, cmd) VALUES "
        + "('" + T1 + "', 'sda', 2048, 8, 'I/O error', 'R', ''), "
        + "('" + T2 + "', 'sda', 4096, 8, 'I/O error', 'W', ''), "
        + "('" + T2 + "', NULL, 0, 0, 'timeout', 'R', NULL)",
    )
    var first = first_read(path)
    var mark = mark_of(first)

    var mc_event = String("mc_event")
    var disks = String("disk_errors")
    assert_events(
        first.events,
        _events(
            record(
                mc_event, 1, T1_UNIX, MEMORY, INFO, "memory_corrected", "DIMM_D1",
                "9 corrected errors on DIMM_D1 in the hour", _row(T3, 1, "DIMM_D1"),
            ),
            record(
                mc_event, 4, T4_UNIX, MEMORY, INFO, "memory_corrected", "DIMM_D1",
                "1 corrected errors on DIMM_D1 in the hour", _row(T4, 1, "DIMM_D1"),
            ),
            record(
                mc_event, 6, T2_UNIX, MEMORY, INFO, "memory_corrected", "DIMM_D2",
                "2 corrected errors on DIMM_D2 in the hour", _row(T2, 2, "DIMM_D2"),
            ),
            record(
                String("mce_record"), 1, T1_UNIX, CPU, INFO, "cpu_corrected", "CPU 0",
                "2 corrected machine checks on CPU 0 in the hour",
                T2 + " | cpu 0 | bank 7  | status 0x9c00000000010135 |  |  | ",
            ),
            record(
                String("aer_event"), 1, T4_UNIX, PCIE, INFO, "pcie_corrected", "0000:3b:00.0",
                "1 corrected PCIe errors on 0000:3b:00.0 in the hour", T4 + " | 0000:3b:00.0 | Corrected | Bad TLP",
            ),
            record(
                disks, 1, T1_UNIX, DISK, WARNING, "io_error", "sda", "2 I/O errors on sda in the hour",
                T2 + " | sda | sector 4096 | 8 sectors | I/O error | W | ",
            ),
            record(
                disks, 3, T2_UNIX, DISK, WARNING, "io_error", "disk", "1 I/O errors on disk in the hour",
                T2 + " | disk | sector 0 | 0 sectors | timeout | R | ",
            ),
        ),
    )
    assert_equal(len(mark.pending), 1)
    assert_equal(mark.pending[0].table, "mc_event")
    assert_equal(mark.pending[0].subject, "DIMM_D1")
    assert_equal(mark.pending[0].hour, HOUR_NOW)
    assert_equal(mark.pending[0].first_id, Int64(5))
    assert_equal(mark.pending[0].first_unix, T5_UNIX)
    assert_equal(mark.pending[0].count, UInt64(1))
    assert_equal(mark.pending[0].raw, _row(T5, 1, "DIMM_D1"))
    var again = found(read(path, Optional[String](first.mark), BOOT, NOW + 59))
    assert_equal(len(again.events), 0, "the hour is not over")

    more[SqlWriter](path, mc(T6, "2", corrected, d1))
    var later = found(read(path, Optional[String](first.mark), BOOT, NOW + 3600))
    assert_events(
        later.events,
        _events(
            record(
                mc_event, 5, T5_UNIX, MEMORY, INFO, "memory_corrected", "DIMM_D1",
                "3 corrected errors on DIMM_D1 in the hour", _row(T6, 2, "DIMM_D1"),
            )
        ),
    )
    var later_mark = mark_of(later)
    assert_equal(len(later_mark.pending), 0)
    assert_equal(later_mark.id_of("mc_event").value(), Int64(7))
    _ = dir^


# Proves the hours counted in the mark are bounded: `MAX_PENDING` subjects of the hour not over stay counted, and one more makes them
# all records at once. Catches a mark that grows with every device that ever had a corrected error.
def test_the_counted_hours_are_bounded() raises:
    var dir = Scratch.new("ras_pending")
    var rows = String()
    for i in range(MAX_PENDING):
        if i > 0:
            rows += ", "
        rows += "('" + T5 + "', '0000:00:" + _hex2(i) + ".0', 'Corrected', 'x')"
    var path = ras_database[SqlWriter](dir, "INSERT INTO aer_event (timestamp, dev_name, err_type, err_msg) VALUES " + rows)
    var first = first_read(path)
    assert_equal(len(first.events), 0)
    assert_equal(len(mark_of(first).pending), MAX_PENDING)
    more[SqlWriter](
        path,
        "INSERT INTO aer_event (timestamp, dev_name, err_type, err_msg) VALUES ('"
        + T5
        + "', '0000:01:00.0', 'Corrected', 'x')",
    )
    var second = found(read(path, Optional[String](first.mark), BOOT, NOW))
    assert_equal(len(second.events), MAX_PENDING + 1)
    for i in range(len(second.events)):
        assert_equal(second.events[i].code, "pcie_corrected")
    assert_equal(len(mark_of(second).pending), 0)
    _ = dir^


# Proves a read takes only the rows after the mark: a second read of the same database gives nothing and leaves the mark as it was;
# rows added are read once. A database made again, whose table's last id is below the mark, is read from its first row, its record
# ids new by their time, and the log says so. Catches rows read again at every poll, or the rows of a database made again never read
# because their ids are below the mark.
def test_only_new_rows_are_read_and_a_database_made_again_is_read_whole() raises:
    var dir = Scratch.new("ras_mark")
    var uncorrected = "'DIMM_A1'"
    var path = ras_database[SqlWriter](
        dir,
        mc(T1, "1", "Uncorrected", uncorrected) + mc(T1, "1", "Uncorrected", uncorrected) + mc(T1, "1", "Uncorrected", uncorrected),
    )
    var first = first_read(path)
    assert_equal(len(first.events), 3)
    var same = read(path, Optional[String](first.mark), BOOT, NOW)
    assert_equal(len(same.notes), 0)
    var none = found(same)
    assert_equal(len(none.events), 0)
    assert_equal(none.mark, first.mark)
    more[SqlWriter](path, mc(T2, "1", "Uncorrected", uncorrected) + mc(T2, "1", "Uncorrected", uncorrected))
    var next = found(read(path, Optional[String](first.mark), BOOT, NOW))
    assert_strings(
        ids(next.events),
        strings("rasdaemon:mc_event:4@" + String(T2_UNIX), "rasdaemon:mc_event:5@" + String(T2_UNIX)),
    )

    unlink(path)
    var again_path = ras_database[SqlWriter](dir, mc(T4, "1", "Uncorrected", uncorrected))
    var again = read(again_path, Optional[String](next.mark), BOOT, NOW)
    assert_strings(
        again.notes,
        strings(
            "rasdaemon: mc_event has no row after 5, its last is 1: the database was made again; read from its first row"
        ),
    )
    var made_again = found(again)
    assert_strings(ids(made_again.events), strings("rasdaemon:mc_event:1@" + String(T4_UNIX)))
    assert_equal(mark_of(made_again).id_of("mc_event").value(), Int64(1))
    _ = dir^


# Proves a mark that does not parse is said in the log and the database read from its first rows; a mark of a later release, with a
# field and a table this one does not know, reads, and its count of the unknown table is dropped once its hour is over. Catches a
# broken mark that stops the source for good, or a later release's mark refused.
def test_a_mark_that_does_not_parse_or_is_of_a_later_release_reads() raises:
    var dir = Scratch.new("ras_bad_mark")
    var path = ras_database[SqlWriter](dir, mc(T1, "1", "Uncorrected", "'DIMM_A1'"))
    var broken = read(path, Optional[String]("not json"), BOOT, NOW)
    assert_equal(len(broken.notes), 1)
    assert_true(
        broken.notes[0].startswith("rasdaemon: its mark does not parse (") and broken.notes[0].endswith("); read from the first rows"),
        broken.notes[0],
    )
    assert_equal(len(found(broken).events), 1)
    var later = String(
        '{"ids":{"mc_event":1},"pending":[{"table":"cxl_event","subject":"x",\n'
        + '"hour":1,"first_id":1,"first_unix":3600,"count":2,"raw":"r","kind":"new"}],"since":3}'
    )
    var read_later = found(read(path, Optional[String](later), BOOT, NOW))
    assert_equal(len(read_later.events), 0)
    assert_equal(len(mark_of(read_later).pending), 0)
    _ = dir^


# Proves one poll reads at most `MAX_ROWS` rows of a table, the rest in the polls after, none twice and none lost, but the source's
# first read on a host, which reads every row so that its history is judged at once. Catches a poll whose read is unbounded after a
# burst, or a first read cut short whose older rows then count as news.
def test_a_poll_reads_a_bounded_number_of_rows_but_the_first() raises:
    var dir = Scratch.new("ras_bound")

    var path = ras_database[SqlWriter](dir, _many(5000, T1))
    var first = first_read(path)
    assert_equal(len(first.events), 5000)
    more[SqlWriter](path, _many(5000, T2))
    var second = found(read(path, Optional[String](first.mark), BOOT, NOW))
    assert_equal(len(second.events), MAX_ROWS)
    assert_equal(second.events[0].event_id, "rasdaemon:mc_event:5001@" + String(T2_UNIX))
    var third = found(read(path, Optional[String](second.mark), BOOT, NOW))
    assert_equal(len(third.events), 5000 - MAX_ROWS)
    assert_equal(mark_of(third).id_of("mc_event").value(), Int64(10000))
    var fourth = found(read(path, Optional[String](third.mark), BOOT, NOW))
    assert_equal(len(fourth.events), 0)
    _ = dir^


# Proves a record says it happened before the boot when its time is before the boot's start, and not when it is after, or when the
# boot's start or the row's time is not known. Catches every record of a database kept across reboots taken for one of this boot, or
# the reverse.
def test_a_row_before_the_boot_is_of_the_previous_boot() raises:
    var dir = Scratch.new("ras_boot")
    var label = "'DIMM_A1'"
    var path = ras_database[SqlWriter](
        dir,
        mc(T1, "1", "Uncorrected", label) + mc(T4, "1", "Uncorrected", label) + mc("no time", "1", "Uncorrected", label),
    )
    var before = found(read(path, Optional[String](), T2_UNIX, NOW))
    assert_equal(len(before.events), 3)
    assert_true(before.events[0].of_previous_boot)
    assert_false(before.events[1].of_previous_boot)
    assert_false(before.events[2].of_previous_boot)
    var unknown = found(read(path, Optional[String](), 0, NOW))
    for i in range(3):
        assert_false(unknown.events[i].of_previous_boot)
    _ = dir^


# Proves rasdaemon's times read in any zone, with no zone as UTC, a leap second, a date in January; and that what is not one, or is
# before 1970, is none. Catches a zone's sign or minutes dropped, the months of a year counted from January, a malformed time read as
# some other second.
def test_rasdaemons_times_read_in_their_zone() raises:
    var texts = List[String]()
    var expected = List[Int64]()
    texts.append(T1)
    expected.append(Int64(T1_UNIX))
    texts.append("2026-11-26 08:30:12 +0530")
    expected.append(Int64(T5_UNIX))
    texts.append("2026-11-25 19:00:12 -0800")
    expected.append(Int64(T5_UNIX))
    texts.append("2026-11-26 03:00:12")
    expected.append(Int64(T5_UNIX))
    texts.append("2027-01-15 12:00:00 +0000")
    expected.append(1800014400)
    texts.append("2028-02-29 23:59:60 +0000")
    expected.append(1835481600)
    texts.append("2026-13-01 00:00:00 +0000")
    expected.append(-1)
    texts.append("2026-11-26 24:00:00 +0000")
    expected.append(-1)
    texts.append("2026-11-26 03:00:12 Z")
    expected.append(-1)
    texts.append("2026-11-26 03:00:12 +05")
    expected.append(-1)
    texts.append("2026-11-26 03:00:12 +0a00")
    expected.append(-1)
    texts.append("2026-11-26")
    expected.append(-1)
    texts.append("")
    expected.append(-1)
    texts.append("2026-11-26-01 03:00:00 +0000")
    expected.append(-1)
    texts.append("2026-11-xx 03:00:00 +0000")
    expected.append(-1)
    texts.append("2026-11-26 03:00 +0000")
    expected.append(-1)
    texts.append("2026-11-xx 03:00:00")
    expected.append(-1)
    texts.append("2027-00-26 03:00:00")
    expected.append(-1)
    texts.append("2026-11-26 03:60:00")
    expected.append(-1)
    texts.append("2026-11-26 03:00:61")
    expected.append(-1)
    texts.append("2026-11-26 03:00:00 +00000")
    expected.append(-1)
    for i in range(len(texts)):
        var parsed = parse_time(texts[i])
        if expected[i] < 0:
            assert_false(Bool(parsed), texts[i])
        else:
            assert_true(Bool(parsed), texts[i])
            assert_equal(parsed.value(), UInt64(expected[i]), texts[i])
    # The epoch itself, and an hour before it by its zone (the date built, not written).
    var epoch = String(1969 + 1) + "-01-01 00:00:00"
    assert_equal(parse_time(epoch + " +0000").value(), UInt64(0))
    assert_false(Bool(parse_time(epoch + " +0100")))


# Proves an empty memory table is a source that is read, not one that is not monitored: a database with every table and no row is
# `ok`, with no record. Catches a host whose firmware records memory errors only in the BMC's event log reported as not monitored.
def test_an_empty_memory_table_is_a_source_that_is_read() raises:
    var dir = Scratch.new("ras_empty")
    var path = ras_database[SqlWriter](dir, "")
    var read_found = first_read(path)
    assert_equal(len(read_found.events), 0)
    var mark = mark_of(read_found)
    assert_equal(len(mark.ids), 5)
    for i in range(5):
        assert_equal(mark.ids[i].id, Int64(0))
    _ = dir^


# Proves the source's states: no database file and a database with none of the tables are `unsupported`; a database with only some
# of them is read; a database in WAL mode, one being written at every attempt and a file that is not SQLite are `unreadable` with
# the reason; none of these makes a record or a mark. Catches a host with no rasdaemon reported as healthy, a database that cannot be
# read reported as one with no error, or a missing table taken for a broken database.
def test_a_database_that_is_not_there_or_cannot_be_read_says_why() raises:
    var dir = Scratch.new("ras_states")
    var unsupported = SourceStatus.SOURCE_STATUS_UNSUPPORTED
    var unreadable = SourceStatus.SOURCE_STATUS_UNREADABLE
    var missing = dir.join("none.db")
    assert_equal(
        shut(read(missing, Optional[String](), BOOT, NOW)), String(unsupported) + " | " + String(ABSENT) + " | False"
    )

    var some = Scratch.new("ras_some")
    var path = ras_database[SqlWriter](
        some,
        "DROP TABLE aer_event; DROP TABLE mce_record; DROP TABLE mf_event; DROP TABLE disk_errors; "
        + mc(T1, "1", "Uncorrected", "'DIMM_A1'"),
    )
    var read_found = first_read(path)
    assert_equal(len(read_found.events), 1)
    var mark = mark_of(read_found)
    assert_equal(len(mark.ids), 1)
    assert_equal(mark.ids[0].table, "mc_event")
    more[SqlWriter](path, "DROP TABLE mc_event;")
    assert_equal(
        shut(read(path, Optional[String](), BOOT, NOW)), String(unsupported) + " | " + String(NO_TABLES) + " | False"
    )

    var wal = Scratch.new("ras_wal")
    var wal_path = ras_database[SqlWriter](wal, "PRAGMA journal_mode = WAL;")
    assert_equal(
        shut(read(wal_path, Optional[String](), BOOT, NOW)),
        String(unreadable) + " | the database is in WAL mode | False",
    )

    var busy = Scratch.new("ras_busy")
    var busy_path = ras_database[SqlWriter](busy, "")
    put_bytes(journal_of(busy_path), hot_journal())
    assert_equal(
        shut(read(busy_path, Optional[String](), BOOT, NOW)),
        String(unreadable) + " | the database was being written | False",
    )

    var other = dir.join("other.db")
    var junk = List[UInt8]()
    for _ in range(200):
        junk.append(UInt8(ord("x")))
    put_bytes(other, junk)
    assert_equal(
        shut(read(other, Optional[String](), BOOT, NOW)), String(unreadable) + " | not a SQLite database | False"
    )
    assert_equal(String(SOURCE), "rasdaemon")
    _ = dir^
    _ = some^
    _ = wal^
    _ = busy^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
