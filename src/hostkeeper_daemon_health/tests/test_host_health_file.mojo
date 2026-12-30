# =============================================================================
# test_host_health_file.mojo -- the keeper and the state file: the queue's fold past its bound, the health within its bound, the
# file moved aside, cut short by a crash, not writable, and read from a release before or after this one.
# =============================================================================
#
# The port of nine tests of crates/hostkeeper-daemon/tests/host_health.rs: past_256_the_info_records_of_one_source_are_folded_into_one,
# folds_add_up_and_warnings_and_criticals_are_never_folded, six_records_at_their_bounds_keep_the_health_within_its_bound,
# a_corrupt_or_foreign_file_is_moved_aside, a_file_that_cannot_be_read_or_moved_is_said_so, a_crash_mid_write_keeps_the_old_file,
# a_file_that_cannot_be_written_is_logged_and_the_records_still_sent, a_file_with_fields_missing_or_unknown_reads and
# an_unknown_marker_reads_as_not_clean_and_keeps_the_records. The other tests of the file are in test_host_health.mojo and
# test_host_health_boot.mojo.
#
# Changes from the Rust: `check_health` is `within_bounds` of `testing_core` (the heartbeat's own checks come with the link, step
# H18); the file's failing write is the `WriteGate` of `health_state_io` (a data value for the Rust closure); a state file is
# compared by the bytes it renders to, since the types have no equality; the directory that stands where the file goes is made with
# `mkdir`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import lstat, mkdir
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_health.health_state import (
    FOLDED_CODE,
    HEALTH_FILE,
    HEALTH_FILE_ASIDE,
    MAX_HELD,
    Marker,
    Queue,
)
from hostkeeper_daemon_health.health_state_io import WriteGate, WriteStep, render, write
from hostkeeper_daemon_health.host_health import BootFacts
from hostkeeper_daemon_health.testing_core import (
    CRITICAL,
    INFO,
    NOW,
    WARNING,
    boot,
    event,
    full_event,
    ids,
    joined,
    on_file,
    put_text,
    repeat,
    start,
    within_bounds,
    yes,
)
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon_health.health_bounds import MAX_EVENTS
from hostkeeper_proto.host_health import HardwareEvent


# Proves past 256 records the `info` records of the source of the oldest `info` record that has two or more are folded into one
# `info` record that counts them, the others kept whole. Catches a queue that grows without bound on corrected errors, or that folds
# the wrong ones.
def test_past_256_the_info_records_of_one_source_are_folded_into_one() raises:
    var queue = Queue()
    for n in range(250):
        assert_true(queue.hold(event("w" + String(n), WARNING, UInt64(n), "sel")))
    for n in range(6):
        assert_true(queue.hold(event("a" + String(n), INFO, UInt64(1000 + n), "rasdaemon")))
    assert_true(queue.hold(event("b0", INFO, 10, "journal")))
    assert_equal(len(queue.records), MAX_HELD - 4)
    var folded = List[Int]()
    var plain = 0
    var kept_b0 = False
    for i in range(len(queue.records)):
        if queue.records[i].code == FOLDED_CODE:
            folded.append(i)
        if queue.records[i].event_id == "b0":
            kept_b0 = True
        if queue.records[i].event_id.startswith("w"):
            plain += 1
    assert_equal(len(folded), 1)
    ref fold = queue.records[folded[0]]
    assert_equal(fold.count, UInt64(6))
    assert_equal(fold.time_unix, UInt64(1000))
    assert_equal(fold.severity, INFO)
    assert_equal(fold.source, "rasdaemon")
    assert_true(fold.event_id.startswith("fold:rasdaemon:1000:"))
    assert_equal(fold.message, "6 info records of rasdaemon folded into one while held")
    assert_true(kept_b0)
    assert_equal(plain, 250)


# Proves a fold is folded again with the records that follow it, its count carried, and warning and critical records are never
# folded or dropped, even past 256 with no `info` record to fold. Catches a fold's count lost when it is folded again, or a warning
# or critical record lost.
def test_folds_add_up_and_warnings_and_criticals_are_never_folded() raises:
    var queue = Queue()
    for n in range(MAX_HELD):
        assert_true(queue.hold(event("i" + String(n), INFO, UInt64(n), "sel")))
    assert_true(queue.hold(event("i-more", INFO, 999, "sel")))
    assert_equal(len(queue.records), 1)
    assert_equal(queue.records[0].count, UInt64(MAX_HELD + 1))
    var hard = Queue()
    for n in range(MAX_HELD + 1):
        var severity = WARNING if n % 2 == 0 else CRITICAL
        assert_true(hard.hold(event("h" + String(n), severity, UInt64(n), "sel")))
    assert_equal(len(hard.records), MAX_HELD + 1)
    for i in range(len(hard.records)):
        assert_equal(hard.records[i].count, UInt64(1))


# Proves the health of a heartbeat holds six records, the oldest, of eight held with every text at its bound and the boot id at its
# bound, and keeps its bound of 4096 bytes encoded; the two newest wait for a later heartbeat. Catches a health over its bound, which
# the coordinator refuses whole, every heartbeat.
def test_six_records_at_their_bounds_keep_the_health_within_its_bound() raises:
    var dir = Scratch.new("health-fit")
    var keeper = start(dir.path, boot(repeat("b", 64)), yes(), Notes())
    var records = List[HardwareEvent]()
    for n in range(1, 9):
        records.append(full_event(UInt64(n)))
    _ = keeper.record("sel", "", records, NOW)
    var health = keeper.health()
    within_bounds(health)
    assert_equal(len(health.events), MAX_EVENTS)
    for i in range(len(health.events)):
        assert_equal(health.events[i].time_unix, UInt64(i + 1))
    _ = dir^


def _line_count(log: Notes) -> Int:
    return len(log.lines())


# Proves a state file that does not parse, or that another machine wrote, is moved aside and read as absent, and a file of no machine
# id is read by any machine. Catches a cloned state directory's records sent as this host's, or a corrupt file failing the start.
def test_a_corrupt_or_foreign_file_is_moved_aside() raises:
    var dir = Scratch.new("health-aside")
    put_text(dir.join(HEALTH_FILE), "{not json")
    var log = Notes()
    var keeper = start(dir.path, boot("boot-1"), yes(), log)
    assert_false(keeper.health().clean_previous_shutdown)
    assert_true(Bool(lstat(dir.join(HEALTH_FILE_ASIDE))))
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_true(
        lines[0].startswith(
            "error: the health state file was moved aside to " + String(HEALTH_FILE_ASIDE) + ": it does not parse: "
        )
    )
    _ = keeper.stopping()
    var other = BootFacts(Optional[String]("boot-2"), 1795000000, "m-2")
    var log2 = Notes()
    var moved = start(dir.path, other^, yes(), log2)
    assert_false(moved.health().clean_previous_shutdown)
    var lines2 = log2.lines()
    assert_equal(len(lines2), 1)
    assert_equal(
        lines2[0],
        "error: the health state file was moved aside to "
        + String(HEALTH_FILE_ASIDE)
        + ": machine m-1 wrote it, not this one",
    )
    _ = moved.stopping()
    var unkeyed = BootFacts(Optional[String]("boot-3"), 1795000000, "")
    var log3 = Notes()
    var adopted = start(dir.path, unkeyed^, yes(), log3)
    assert_true(adopted.health().clean_previous_shutdown)
    assert_equal(_line_count(log3), 0)
    assert_equal(on_file(dir.path).machine_id, "m-2")
    _ = dir^


# Proves a state file that cannot be read is moved aside, and one that cannot be moved aside is said so; the start goes on either
# way. Catches a start that fails, or says nothing, on a state file it cannot use.
def test_a_file_that_cannot_be_read_or_moved_is_said_so() raises:
    var dir = Scratch.new("health-unreadable")
    mkdir(dir.join(HEALTH_FILE))
    var log = Notes()
    var first = start(dir.path, boot("boot-1"), yes(), log)
    assert_true("it cannot be read: " in log.lines()[0])
    var stuck = Scratch.new("health-stuck")
    put_text(stuck.join(HEALTH_FILE), "{not json")
    mkdir(stuck.join(HEALTH_FILE_ASIDE))
    put_text(stuck.join(HEALTH_FILE_ASIDE) + "/x", "x")
    var log2 = Notes()
    var second = start(stuck.path, boot("boot-1"), yes(), log2)
    var lines = log2.lines()
    assert_true(lines[0].startswith("error: the health state file is not read: it does not parse: "))
    assert_true("; it could not be moved aside: " in lines[0])
    _ = first.boot_unix()
    _ = second.boot_unix()
    _ = dir^
    _ = stuck^


# Proves a crash in the middle of a write keeps the file as it was before it, and the records it held. Catches a write that is not
# whole, which a crash would leave half written.
def test_a_crash_mid_write_keeps_the_old_file() raises:
    var dir = Scratch.new("health-crash")
    var keeper = start(dir.path, boot("boot-1"), yes(), Notes())
    var kept = List[HardwareEvent]()
    kept.append(event("kept", CRITICAL, NOW, "sel"))
    _ = keeper.record("sel", "", kept, NOW)
    var before = on_file(dir.path)
    var changed = before.copy()
    changed.held = Queue()
    var stopped = False
    try:
        write(dir.path, changed, WriteGate.at(WriteStep.BEFORE_RENAME))
    except e:
        stopped = True
        assert_equal(String(e), "stopped at BeforeRename")
    assert_true(stopped)
    assert_true(render(on_file(dir.path)) == render(before))
    var late = False
    try:
        write(dir.path, changed, WriteGate.at(WriteStep.AFTER_RENAME))
    except e:
        late = True
        assert_equal(String(e), "stopped at AfterRename")
    assert_true(late)
    assert_equal(len(on_file(dir.path).held.records), 0)
    _ = dir^


# Proves a state file that cannot be written is logged, and what the daemon holds is still sent. Catches records lost, or a heartbeat
# failed, when the state directory cannot be written.
def test_a_file_that_cannot_be_written_is_logged_and_the_records_still_sent() raises:
    var dir = Scratch.new("health-unwritable")
    var gone = dir.join("gone")
    var log = Notes()
    var keeper = start(gone, boot("boot-1"), yes(), log)
    var held = List[HardwareEvent]()
    held.append(event("held", CRITICAL, NOW, "sel"))
    _ = keeper.record("sel", "", held, NOW)
    assert_equal(joined(ids(keeper.health())), "held")
    var lines = log.lines()
    assert_equal(len(lines), 2)
    for i in range(len(lines)):
        assert_true(lines[i].startswith("error: the health state file is not written: "))
    _ = dir^


# Proves a file of an earlier or later release reads: a field it lacks takes its default, and one this release does not know is
# passed over. Catches a downgrade or an upgrade that loses the held records and the marker.
def test_a_file_with_fields_missing_or_unknown_reads() raises:
    var dir = Scratch.new("health-fields")
    put_text(dir.join(HEALTH_FILE), '{"boot_id":"boot-1","marker":"clean","later":{"x":1}}')
    var log = Notes()
    var keeper = start(dir.path, boot("boot-2"), yes(), log)
    assert_true(keeper.health().clean_previous_shutdown)
    assert_equal(len(log.lines()), 0)
    _ = dir^


# Proves a marker this release does not know (a later release's) reads as not clean, and the records the file holds are kept rather
# than the file moved aside. Catches a file of a later release moved aside whole, its held records lost, for one new marker value.
def test_an_unknown_marker_reads_as_not_clean_and_keeps_the_records() raises:
    var dir = Scratch.new("health-unknown-marker")
    put_text(
        dir.join(HEALTH_FILE),
        '{"boot_id":"boot-1","marker":"halted","held":{"records":[{"event_id":"kept","severity":3}],"next_seq":1}}',
    )
    var log = Notes()
    var keeper = start(dir.path, boot("boot-2"), yes(), log)
    var health = keeper.health()
    assert_false(health.clean_previous_shutdown)
    assert_equal(joined(ids(health)), "kept")
    assert_equal(len(log.lines()), 0)
    assert_false(Bool(lstat(dir.join(HEALTH_FILE_ASIDE))))
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
