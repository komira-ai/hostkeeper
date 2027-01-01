# =============================================================================
# test_log_records.mojo -- the records the coordinator writes to a host's log itself (log_records.mojo): the ids made by digest, the
# texts cut to the bounds of a daemon's record, the stamp of the host, its serial and the time, a record written twice, a host's whole
# log read newest first, and the errors of the log and of the enrollment store.
# =============================================================================
#
# Ports the seven tests of crates/hostkeeper-coordinator/src/log_records_tests.rs. Each coordinator reads a time the test sets; none
# reads a clock. The SHA-256 ids are the ones the Rust test pins (`alert_raised:59b271ae...`, `note:8ed3f6ad...` and the digest of no
# parts, which is the SHA-256 of the empty text).
#
# Differences: the coordinator is the fleet's `Core` on the manual clock (the groups' `GroupsRig`), its enrollment a `FakeEnrolled`
# whose reads `break_reads` breaks (the Rust breaks the enrollment directory's file system), and its log a `Faulty` or a `MemoryLog`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_alerts.hardware_log import LogFailure, MemoryLog
from hostkeeper_coordinator_alerts.hardware_record import Query, Record
from hostkeeper_coordinator_alerts.log_records import (
    CODE_ALERT_RAISED,
    MAX_HOST_RECORDS,
    SOURCE_COORDINATOR,
    cut,
    digest_id,
    host_records,
    write_own_records,
)
from hostkeeper_coordinator_alerts.testing_hardware import NOW, Faulty, host
from hostkeeper_coordinator_alerts.testing_health import repeat

from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig


def _record(event_id: String, time_unix: UInt64) -> Record:
    """A record of the coordinator's with `event_id` at `time_unix`, the rest of it not stamped."""
    var out = Record()
    out.event_id = event_id.copy()
    out.time_unix = time_unix
    out.component = "host"
    out.severity = "info"
    out.state = "event"
    out.source = String(SOURCE_COORDINATOR)
    out.code = String(CODE_ALERT_RAISED)
    out.message = event_id + " happened"
    return out^


def _one(record: Record) -> List[Record]:
    var out = List[Record]()
    out.append(record.copy())
    return out^


def _parts(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def _ids(records: List[Record]) -> List[String]:
    var out = List[String]()
    for i in range(len(records)):
        out.append(records[i].event_id.copy())
    return out^


# Proves: an id is its prefix, a colon and 32 lower-case hex digits (the first 16 bytes of the SHA-256 of the parts joined by NUL,
# pinned here by known digests), at most 64 bytes for a prefix of 31; the same parts make the same id, and parts that differ, in order
# or in where one ends, make another.
# Catches: an id that is not deterministic (two coordinators would write one record twice), one longer than the log's key allows, and
# `ab` and `a`, `b` made one.
def test_an_id_is_a_prefix_and_a_digest_the_same_parts_always_make() raises:
    assert_equal(digest_id("alert_raised", _parts("a", "b")), "alert_raised:59b271ae1bbcb1d31d41929817f4b16f")
    assert_equal(digest_id("note", _parts("alpha")), "note:8ed3f6ad685b959ead7022518e1af76c")
    assert_equal(digest_id("note", List[String]()), "note:e3b0c44298fc1c149afbf4c8996fb924")
    assert_equal(digest_id(repeat("p", 31), _parts("x")).byte_length(), 64)
    assert_equal(digest_id("n", _parts("a", "b")), digest_id("n", _parts("a", "b")))
    assert_true(digest_id("n", _parts("a", "b")) != digest_id("n", _parts("b", "a")))
    assert_true(digest_id("n", _parts("a", "b")) != digest_id("n", _parts("ab")))
    assert_true(digest_id("n", _parts("a", "b")) != digest_id("m", _parts("a", "b")))


# Proves: a text is cut to at most the bytes asked for, at the last character boundary at or before them: whole when it fits, and never
# inside a two-byte character.
# Catches: a cut that splits a character (a text that is not UTF-8) and one that cuts a text that already fits.
def test_a_cut_text_ends_at_a_character_boundary() raises:
    assert_equal(cut("abc", 10), "abc")
    assert_equal(cut("abc", 3), "abc")
    assert_equal(cut("abc", 2), "ab")
    assert_equal(cut("aéb", 2), "a")
    assert_equal(cut("aéb", 3), "aé")
    assert_equal(cut("é", 0), "")


# Proves: a record the coordinator writes is stamped with the host it is written for (whatever host it named), the machine's serial
# (empty for a host no inventory record matches) and the time now, and its message is cut to 120 bytes, its raw to 256 and its subject
# to 32, each at a character boundary; the fields the caller set are kept.
# Catches: a record that keeps another host's id, the time of the caller's own clock, or a text over the bound a daemon's record keeps,
# and a cut inside a character.
def test_an_own_record_is_stamped_and_its_texts_are_cut() raises:
    var rig = GroupsRig()
    rig.unix.set(NOW + 7)
    var log = MemoryLog()
    var enrolled = FakeEnrolled()
    var sent = _record("own:1", NOW)
    sent.host_id = "another"
    sent.machine_serial = "SN-forged"
    sent.observed_unix = 5
    sent.message = "a" + repeat("é", 100)
    sent.raw = repeat("r", 300)
    sent.subject = repeat("é", 20)
    sent.about = "sel:1"
    write_own_records(rig.c.core, enrolled, log, host("d1"), _one(sent))
    var held = host_records(log, host("d1"))
    assert_equal(len(held), 1)
    var one = held[0].copy()
    assert_equal(one.host_id, "d1")
    assert_equal(one.machine_serial, "")
    assert_equal(one.observed_unix, NOW + 7)
    assert_equal(one.time_unix, NOW)
    assert_equal(one.event_id, "own:1")
    assert_equal(one.about, "sel:1")
    assert_equal(one.message.byte_length(), 119)
    assert_equal(one.message, "a" + repeat("é", 59))
    assert_equal(one.raw, repeat("r", 256))
    assert_equal(one.subject, repeat("é", 16))
    var other = Query.of_limit(10)
    other.host_id = Optional[String]("another")
    assert_equal(len(log.page(other)), 0)


# Proves: a record the log holds already (the same host and `event_id`) is left as it was written, with its first message and first
# observed time, and writing nothing at all writes nothing and does not touch the log.
# Catches: a repeat that replaces the first record or moves its observed time, and an empty write that fails on a log that is down.
def test_a_record_written_again_is_left_as_it_is_and_none_writes_nothing() raises:
    var rig = GroupsRig()
    rig.unix.set(NOW)
    var log = Faulty()
    var enrolled = FakeEnrolled()
    write_own_records(rig.c.core, enrolled, log, host("d1"), _one(_record("own:1", NOW)))
    rig.unix.set(NOW + 60)
    var again = _record("own:1", NOW + 60)
    again.message = "a second wording"
    write_own_records(rig.c.core, enrolled, log, host("d1"), _one(again))
    var held = host_records(log, host("d1"))
    assert_equal(len(held), 1)
    assert_equal(held[0].message, "own:1 happened")
    assert_equal(held[0].observed_unix, NOW)
    assert_equal(held[0].time_unix, NOW)
    log.fail_writes(True)
    write_own_records(rig.c.core, enrolled, log, host("d1"), List[Record]())


# Proves: a host's records are its whole log, newest first by the time the record says, and those of another host are not among them;
# a host with none has none.
# Catches: a read that lists every host's records, one that cuts the log short, and one in the wrong order.
def test_a_hosts_records_are_its_log_newest_first() raises:
    var rig = GroupsRig()
    var log = MemoryLog()
    var enrolled = FakeEnrolled()
    var mine = List[Record]()
    mine.append(_record("own:1", 100))
    mine.append(_record("own:3", 300))
    mine.append(_record("own:2", 200))
    write_own_records(rig.c.core, enrolled, log, host("d1"), mine^)
    write_own_records(rig.c.core, enrolled, log, host("d2"), _one(_record("own:9", 900)))
    assert_equal(_ids(host_records(log, host("d1"))), ["own:3", "own:2", "own:1"])
    assert_equal(_ids(host_records(log, host("d2"))), ["own:9"])
    assert_equal(len(host_records(log, host("d3"))), 0)
    assert_equal(MAX_HOST_RECORDS, 65_536)


def _write_failure(rig: GroupsRig, enrolled: FakeEnrolled, log: Faulty, records: List[Record]) -> String:
    """Why a write of `records` failed; empty when it did not."""
    try:
        write_own_records(rig.c.core, enrolled, log, host("d1"), records)
    except why:
        return String(why)
    return String()


def _read_failure(log: Faulty) -> String:
    """Why a read of the host's records failed; empty when it did not."""
    try:
        _ = host_records(log, host("d1"))
    except why:
        return String(why)
    return String()


# Proves: a log that cannot be written or read answers the log's own error, and nothing is written for the write that failed; once it
# works again the same write is made.
# Catches: a failed write reported as written, a read that hides the log's error, and an error that leaves the records half written.
def test_the_logs_errors_are_the_errors_of_the_calls() raises:
    var rig = GroupsRig()
    var log = Faulty()
    var enrolled = FakeEnrolled()
    log.fail_writes(True)
    assert_equal(_write_failure(rig, enrolled, log, _one(_record("own:1", NOW))), "the log refused the write")
    log.fail_writes(False)
    assert_equal(len(host_records(log, host("d1"))), 0)
    log.fail_reads(True)
    assert_equal(_read_failure(log), "the log refused the read")
    log.fail_reads(False)
    write_own_records(rig.c.core, enrolled, log, host("d1"), _one(_record("own:1", NOW)))
    assert_equal(len(host_records(log, host("d1"))), 1)


# Proves: when the enrollment store cannot be read for the host's inventory record, the write fails with the store's error and nothing is
# written.
# Catches: a record written with a serial that was never read, and a store error swallowed.
def test_an_enrollment_store_that_cannot_be_read_writes_nothing() raises:
    var rig = GroupsRig()
    var log = MemoryLog()
    var enrolled = FakeEnrolled()
    enrolled.break_reads()
    var why = String()
    try:
        write_own_records(rig.c.core, enrolled, log, host("d1"), _one(_record("own:1", NOW)))
    except failed:
        why = String(failed)
    assert_equal(why, "the hardware event log could not be written: the enrollment store is lost")
    assert_equal(len(host_records(log, host("d1"))), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
