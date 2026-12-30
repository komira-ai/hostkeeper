# =============================================================================
# test_health_state_queue.mojo -- the queue of held records: its order, its bounds, its fold, and the counter that orders it.
# =============================================================================
#
# Not a port of a Rust test file by name: the Rust holds these in tests/host_health.rs through the keeper (ported in
# test_host_health.mojo and test_host_health_file.mojo) and has no test for the ties of the order, the bound of the `event_id`
# itself, the sources whose `info` records cannot be folded, the choice of what a fold keeps, or the counter at its largest number.
# They are `Queue` of crates/hostkeeper-daemon/src/health_state.rs held on its own.
#
# Tests: records_are_sent_the_most_severe_first_then_the_oldest_then_the_first_held, an_event_id_is_held_at_its_bound_and_refused_past_it,
# every_text_is_cut_to_its_bound_at_a_character, written_drops_the_records_named_and_counts_them,
# info_records_of_sources_that_hold_one_each_are_not_folded, a_fold_keeps_the_oldest_records_fields_and_the_newest_raw and
# the_counter_stops_at_the_largest_number.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HardwareEvent

from hostkeeper_daemon_health.health_bounds import MAX_CODE, MAX_EVENT_ID, MAX_MESSAGE, MAX_RAW, MAX_SOURCE, MAX_SUBJECT
from hostkeeper_daemon_health.health_state import FOLDED_CODE, MAX_HELD, Queue, Refused
from hostkeeper_daemon_health.testing_core import CRITICAL, INFO, WARNING, event, repeat


def _sent(queue: Queue) -> String:
    """The `event_id`s the next heartbeat carries, joined by commas."""
    var out = String()
    var sent = queue.to_send()
    for i in range(len(sent)):
        if i > 0:
            out += ","
        out += sent[i].event_id
    return out^


# Proves the next heartbeat's records are the most severe first, then the oldest by the source's time, then the first held, at most
# six. Catches records sent in the order they were read, or a seventh record sent.
def test_records_are_sent_the_most_severe_first_then_the_oldest_then_the_first_held() raises:
    var queue = Queue()
    assert_equal(_sent(queue), "")
    _ = queue.hold(event("w2", WARNING, 5, "sel"))
    _ = queue.hold(event("w1", WARNING, 5, "sel"))
    _ = queue.hold(event("c", CRITICAL, 9, "sel"))
    _ = queue.hold(event("i", INFO, 1, "sel"))
    assert_equal(_sent(queue), "c,w2,w1,i")
    _ = queue.hold(event("w0", WARNING, 4, "sel"))
    _ = queue.hold(event("c0", CRITICAL, 8, "sel"))
    _ = queue.hold(event("i0", INFO, 0, "sel"))
    assert_equal(_sent(queue), "c0,c,w0,w2,w1,i0")


# Proves an `event_id` of 64 bytes is held and one of 65 or none is refused with the size it has. Catches a bound off by one.
def test_an_event_id_is_held_at_its_bound_and_refused_past_it() raises:
    var queue = Queue()
    assert_true(queue.hold(event(repeat("e", MAX_EVENT_ID), INFO, 1, "sel")))
    var sizes = List[Int]()
    sizes.append(0)
    sizes.append(MAX_EVENT_ID + 1)
    for i in range(len(sizes)):
        var refused = Optional[Refused]()
        try:
            _ = queue.hold(event(repeat("e", sizes[i]), INFO, 1, "sel"))
        except e:
            refused = Optional[Refused](e.copy())
        assert_true(Bool(refused))
        assert_equal(refused.value().size, sizes[i])
        assert_equal(String(refused.value()), "its event_id is " + String(sizes[i]) + " bytes, not 1 to 64")
    assert_equal(len(queue.records), 1)


# Proves each text of a record is cut to its bound at a character boundary (a two-byte character is not split), and a record held
# once is held again as it was. Catches a text past its bound held, or a character cut in two.
def test_every_text_is_cut_to_its_bound_at_a_character() raises:
    var queue = Queue()
    var long = event("long", WARNING, 1, "sel")
    long.subject = repeat("é", MAX_SUBJECT)
    long.source = repeat("é", MAX_SOURCE)
    long.code = repeat("é", MAX_CODE)
    long.message = repeat("é", MAX_MESSAGE)
    long.raw = repeat("é", MAX_RAW)
    long.about = repeat("é", MAX_EVENT_ID)
    assert_true(queue.hold(long))
    assert_false(queue.hold(long))
    ref held = queue.records[0]
    assert_equal(held.subject, repeat("é", MAX_SUBJECT // 2))
    assert_equal(held.source, repeat("é", MAX_SOURCE // 2))
    assert_equal(held.code, repeat("é", MAX_CODE // 2))
    assert_equal(held.message, repeat("é", MAX_MESSAGE // 2))
    assert_equal(held.raw, repeat("é", MAX_RAW // 2))
    assert_equal(held.about, repeat("é", MAX_EVENT_ID // 2))
    assert_equal(held.count, UInt64(1))


# Proves `written` drops the records named and says how many, the others kept in their order, an id not held naming nothing.
def test_written_drops_the_records_named_and_counts_them() raises:
    var queue = Queue()
    _ = queue.hold(event("a", INFO, 1, "sel"))
    _ = queue.hold(event("b", INFO, 2, "sel"))
    _ = queue.hold(event("c", INFO, 3, "sel"))
    var none: List[String] = ["x"]
    assert_equal(queue.written(none), 0)
    var named: List[String] = ["c", "a", "x"]
    assert_equal(queue.written(named), 2)
    assert_equal(_sent(queue), "b")


# Proves a queue past its bound whose `info` records are each of a source of their own folds nothing, and folds the pair as soon as
# one source holds two. Catches a fold of records of different sources into one.
def test_info_records_of_sources_that_hold_one_each_are_not_folded() raises:
    var queue = Queue()
    for n in range(MAX_HELD + 1):
        assert_true(queue.hold(event("i" + String(n), INFO, UInt64(n), "s" + String(n))))
    assert_equal(len(queue.records), MAX_HELD + 1)
    assert_true(queue.hold(event("again", INFO, 5000, "s0")))
    assert_equal(len(queue.records), MAX_HELD + 1)
    var folded = 0
    for i in range(len(queue.records)):
        if queue.records[i].code == FOLDED_CODE:
            folded += 1
            assert_equal(queue.records[i].count, UInt64(2))
            assert_equal(queue.records[i].source, "s0")
    assert_equal(folded, 1)


# Proves a fold keeps the oldest record's fields (its time, subject and place in the order) and the raw of the newest, and counts
# every record it stands for; records of one time are told apart by the order they were held in. Catches a fold that reports the
# newest time or the oldest raw.
def test_a_fold_keeps_the_oldest_records_fields_and_the_newest_raw() raises:
    var queue = Queue()
    for n in range(MAX_HELD - 3):
        _ = queue.hold(event("w" + String(n), WARNING, UInt64(n), "sel"))
    var mid = event("i0", INFO, 30, "journal")
    mid.raw = "mid"
    var old = event("i1", INFO, 10, "journal")
    old.raw = "old"
    old.subject = "oldest"
    var same = event("i2", INFO, 10, "journal")
    same.raw = "same"
    var last = event("i3", INFO, 25, "journal")
    last.raw = "last"
    _ = queue.hold(mid)
    _ = queue.hold(old)
    _ = queue.hold(same)
    assert_equal(len(queue.records), MAX_HELD)
    assert_true(queue.hold(last))
    assert_equal(len(queue.records), MAX_HELD - 3 + 1)
    ref fold = queue.records[len(queue.records) - 1]
    assert_equal(fold.code, FOLDED_CODE)
    assert_equal(fold.count, UInt64(4))
    assert_equal(fold.time_unix, UInt64(10))
    assert_equal(fold.subject, "oldest")
    assert_equal(fold.raw, "mid")
    assert_equal(fold.seq, UInt64(MAX_HELD - 3 + 1))
    assert_equal(fold.about, "")
    assert_true(fold.event_id.startswith("fold:journal:10:"))


# Proves the counter that orders the records stops at the largest number instead of going round. Catches a counter that wraps to 0
# and puts a new record before every one held.
def test_the_counter_stops_at_the_largest_number() raises:
    var queue = Queue()
    queue.next_seq = UInt64(18446744073709551615)
    assert_true(queue.hold(event("a", INFO, 1, "sel")))
    assert_true(queue.hold(event("b", INFO, 1, "sel")))
    assert_equal(queue.next_seq, UInt64(18446744073709551615))
    assert_equal(queue.records[0].seq, UInt64(18446744073709551615))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
