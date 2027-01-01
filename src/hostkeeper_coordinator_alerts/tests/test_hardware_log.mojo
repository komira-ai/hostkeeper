# =============================================================================
# test_hardware_log.mojo -- the hardware event log over its in-memory store (hardware_log.mojo): its order, its filters, a record
# written once, and the contract every store of the log keeps.
# =============================================================================
#
# Ports three tests of crates/hostkeeper-coordinator/src/hardware_log_tests.rs: `the_log_is_newest_first_and_a_record_is_written_once`,
# `each_filter_narrows_the_page` and `the_memory_store_keeps_the_contract`. The tests of the calls over the log are in
# test_hardware_calls.mojo, those of the records in test_hardware_records.mojo.
#
# New: `a_log_keeps_the_same_key_once_whatever_the_write` (the `Held` of the memory log: a key repeated inside one write, across
# writes, and a copy of the log being the log) and `a_page_of_a_log_keeps_its_limit_and_its_order` (the merge sort of a page over many
# records: 300 records written in no order, walked by pages).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_alerts.hardware_log import Held, MemoryLog
from hostkeeper_coordinator_alerts.hardware_record import Place, Query, Record
from hostkeeper_coordinator_alerts.testing_hardware import OnMemory, conformance, every, key, keys, mixed, record


def _written(records: List[Record]) raises -> MemoryLog:
    var log = MemoryLog()
    log.write(records)
    return log^


def _page(log: MemoryLog, var query: Query) raises -> List[String]:
    query.limit = 10
    return keys(log.page(query))


# Proves: the log lists newest first by the time the source gives, and records of one time by host id then `event_id`, both descending; a
# record written again with the same host and `event_id` (even with another message) is left as first written, and a key twice in one
# write is written once.
# Catches: a log ordered by when it was written, a tie broken another way than the page token assumes, and a record replaced or written
# twice by a repeat.
def test_the_log_is_newest_first_and_a_record_is_written_once() raises:
    var log = _written(mixed())
    var again = record("host-a", "sel:01", 100, "memory", "critical")
    again.message = "a second reading"
    var twice = List[Record]()
    twice.append(again.copy())
    twice.append(again^)
    log.write(twice)
    var held = every(log)
    assert_equal(
        keys(held),
        [
            key("host-b", "smart:nvme0"),
            key("host-a", "sel:02"),
            key("host-a", "journal:7"),
            key("host-c", "baseline:mem"),
            key("host-a", "sel:01"),
        ],
    )
    assert_equal(held[4], mixed()[0])


# Proves: each filter narrows the page to the records that match it, and filters set together match all of them: the host, the machine's
# serial, the time (at or after `since_unix`), the component, and the severities given.
# Catches: a filter ignored, one that compares another field, and `since` taken as after.
def test_each_filter_narrows_the_page() raises:
    var log = _written(mixed())
    var by_host = Query()
    by_host.host_id = Optional[String]("host-a")
    assert_equal(
        _page(log, by_host^), [key("host-a", "sel:02"), key("host-a", "journal:7"), key("host-a", "sel:01")]
    )
    var by_serial = Query()
    by_serial.serial = Optional[String]("SN-host-c")
    assert_equal(_page(log, by_serial^), [key("host-c", "baseline:mem")])
    var by_time = Query()
    by_time.since_unix = 200
    by_time.component = Optional[String]("memory")
    assert_equal(_page(log, by_time^), [key("host-a", "sel:02"), key("host-c", "baseline:mem")])
    var by_severity = Query()
    by_severity.host_id = Optional[String]("host-a")
    by_severity.severities = ["critical"]
    assert_equal(_page(log, by_severity^), [key("host-a", "sel:02"), key("host-a", "sel:01")])
    var nobody = Query()
    nobody.serial = Optional[String]("SN-nobody")
    assert_equal(len(_page(log, nobody^)), 0)


# Proves: the in-memory store keeps the contract every store of the log keeps.
# Catches: a store whose order, filters or repeats differ from the reference the database is held to.
def test_the_memory_store_keeps_the_contract() raises:
    var subject = OnMemory()
    conformance(subject)


# Proves: a key is held once: repeated inside one write, written again later, or written through a copy of the log (a copy is the log);
# `Held.new_of` names only the records whose key is new.
# Catches: a key kept twice, and a copy of the log that holds records of its own.
def test_a_log_keeps_the_same_key_once_whatever_the_write() raises:
    var log = MemoryLog()
    var copy = log.copy()
    var first = record("host-a", "e1", 1, "memory", "info")
    var write = List[Record]()
    write.append(first.copy())
    write.append(first.copy())
    write.append(record("host-a", "e2", 2, "memory", "info"))
    copy.write(write)
    assert_equal(len(every(log)), 2)
    log.write(write)
    assert_equal(len(every(copy)), 2)
    var held = Held()
    held.hold(first)
    held.hold(first)
    assert_equal(len(held.records), 1)
    assert_equal(keys(held.new_of(write)), [key("host-a", "e2")])


# Proves: a page of a log of many records is in the log's order and at its limit, and walking it by pages after each page's last place
# lists every record once.
# Catches: a sort that puts records out of order past a few, and a page that is longer than its limit.
def test_a_page_of_a_log_keeps_its_limit_and_its_order() raises:
    var log = MemoryLog()
    var records = List[Record]()
    for i in range(300):
        # 7 times of 300 records, visited in a scrambled order.
        var n = (i * 37) % 300
        records.append(record("host-a", "e" + String(n), UInt64(n % 7), "memory", "info"))
    log.write(records)
    var after = Optional[Place]()
    var seen = List[String]()
    var last = Optional[Place]()
    while True:
        var query = Query.of_limit(64)
        query.after = after.copy()
        var page = log.page(query)
        assert_true(len(page) <= 64)
        if len(page) == 0:
            break
        for i in range(len(page)):
            var here = page[i].place()
            if last:
                assert_true(here.before(last.value()))
            last = Optional[Place](here.copy())
            seen.append(page[i].event_id.copy())
        after = Optional[Place](page[len(page) - 1].place())
    assert_equal(len(seen), 300)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
