# =============================================================================
# test_crash_gate_across.mojo -- the two gates of a daemon's crash tests: one that counts the writes across every store, and one
# that stops after a write holding a text.
# =============================================================================
#
# New in the Mojo port; there is no Rust test file of its own. The Rust daemon's test support (crates/hostkeeper-daemon/tests/
# support/mod.rs) has `crash_at`, a seam that counts the writes of step records across every store the daemon makes and stops the
# daemon, dead from then on, at the n-th, and `crash_after_writing`, a seam that stops it after the first write of a record whose
# text holds a needle. The port of those two is `CrashGate.across(at)` and `CrashGate.after_text(record_path, needle)`; each
# test here holds one rule of them, with the stores in two state directories as a daemon has one store per service.
#
# Tests (all new): across_counts_the_writes_of_every_store_it_is_given_to, across_stays_dead_after_it_fired,
# across_after_a_write_leaves_that_write_durable, after_text_stops_after_the_write_that_holds_the_needle. Not ported: nothing.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step

from hostkeeper_steps._sys import join, lstat, read_text
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.record import RECORD_FILE, SCHEMA, CrashPoint, HookSel, Progress, Record, State
from hostkeeper_steps.record_store import CrashGate, RecordError, RecordStore


def _record(version: String) -> Record:
    """A record of the update to `version`, pending."""
    return Record(
        SCHEMA,
        "svc",
        version,
        "abc",
        "0123",
        None,
        4,
        "/state/params.toml",
        Step.CLEANUP,
        1,
        State.pending(),
        HookSel.NEW,
        Progress(),
    )


def _crashed(store: RecordStore, rec: Record) raises -> Bool:
    """Whether saving `rec` is stopped by the gate, as a crash stops it."""
    try:
        store.save(rec)
    except e:
        return e.kind == RecordError.CRASHED
    return False


def _there(dir: String) raises -> Bool:
    """Whether the record file is in `dir`."""
    return Bool(lstat(join(dir, RECORD_FILE)))


# Proves a gate made with `across` counts the writes of every store that holds it, not of each store alone: the second write
# overall, which is the first of the second store, is the one stopped before it touches the disk, and the first write of the first
# store is not. Catches a gate that counts per store (it would stop at the second write of one store, or at the first of each),
# and one that lets the stopped write through to the disk.
def test_across_counts_the_writes_of_every_store_it_is_given_to() raises:
    var first_dir = scratch(test_tmpdir(), "across_count_a")
    var second_dir = scratch(test_tmpdir(), "across_count_b")
    var gate = CrashGate.across(CrashPoint.before_write(2))
    var first = RecordStore(first_dir).with_crash_gate(gate)
    var second = RecordStore(second_dir).with_crash_gate(gate)
    assert_false(_crashed(first, _record("2.0.0")))
    assert_true(_there(first_dir))
    assert_true(_crashed(second, _record("2.0.0")))
    assert_false(_there(second_dir))
    assert_equal(gate.before_writes(), 2)


# Proves a gate that has stopped the daemon stays stopped: every later write of any store it holds is stopped too, before it
# touches the disk, whatever its own number, and the bytes of the record already on disk are the same afterwards. Catches a gate
# that fires once and lets the dead daemon go on writing (the later steps of a crashed update would then run).
def test_across_stays_dead_after_it_fired() raises:
    var first_dir = scratch(test_tmpdir(), "across_dead_a")
    var second_dir = scratch(test_tmpdir(), "across_dead_b")
    var gate = CrashGate.across(CrashPoint.before_write(2))
    var first = RecordStore(first_dir).with_crash_gate(gate)
    var second = RecordStore(second_dir).with_crash_gate(gate)
    first.save(_record("2.0.0"))
    var before = read_text(join(first_dir, RECORD_FILE))
    assert_true(_crashed(second, _record("2.0.0")))
    assert_true(_crashed(first, _record("3.0.0")))
    assert_true(_crashed(first, _record("4.0.0")))
    assert_true(_crashed(second, _record("5.0.0")))
    assert_equal(read_text(join(first_dir, RECORD_FILE)), before)
    assert_false(_there(second_dir))


# Proves `across` at an after-write point stops the daemon after the write counted so far is durable: the write goes through to
# the disk and is then reported as a crash, the later writes of other stores are stopped, and a gate whose point is never reached
# stops nothing. Catches an after-write stop that fires before the bytes are on disk, or at the number of the store's own writes.
def test_across_after_a_write_leaves_that_write_durable() raises:
    var first_dir = scratch(test_tmpdir(), "across_after_a")
    var second_dir = scratch(test_tmpdir(), "across_after_b")
    var gate = CrashGate.across(CrashPoint.after_write(1))
    var first = RecordStore(first_dir).with_crash_gate(gate)
    var second = RecordStore(second_dir).with_crash_gate(gate)
    assert_true(_crashed(first, _record("2.0.0")))
    assert_true(read_text(join(first_dir, RECORD_FILE)).find("2.0.0").or_else(-1) >= 0)
    assert_true(_crashed(second, _record("2.0.0")))
    assert_false(_there(second_dir))

    var far_dir = scratch(test_tmpdir(), "across_after_far")
    var far_gate = CrashGate.across(CrashPoint.before_write(9))
    var far = RecordStore(far_dir).with_crash_gate(far_gate)
    assert_false(_crashed(far, _record("2.0.0")))
    assert_false(_crashed(far, _record("3.0.0")))
    assert_equal(far_gate.before_writes(), 2)
    assert_true(read_text(join(far_dir, RECORD_FILE)).find("3.0.0").or_else(-1) >= 0)


# Proves `after_text` stops the daemon after a write of that record whose text holds the needle, with the write durable, and only
# there: a write of the record without the needle goes through, and a write of another store's record that holds the needle is not
# stopped. Catches a gate that stops before the write, that looks at the wrong file, or that ignores the text.
def test_after_text_stops_after_the_write_that_holds_the_needle() raises:
    var dir = scratch(test_tmpdir(), "after_text_a")
    var other_dir = scratch(test_tmpdir(), "after_text_b")
    var record_path = RecordStore(dir).record_path()
    var gate = CrashGate.after_text(record_path, "3.0.0")
    var store = RecordStore(dir).with_crash_gate(gate)
    var other = RecordStore(other_dir).with_crash_gate(gate)
    assert_false(_crashed(store, _record("2.0.0")))
    assert_false(_crashed(other, _record("3.0.0")))
    assert_true(_there(other_dir))
    assert_true(_crashed(store, _record("3.0.0")))
    assert_true(read_text(record_path).find("3.0.0").or_else(-1) >= 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
