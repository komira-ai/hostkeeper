# =============================================================================
# test_testing_signal_slot.mojo -- the result cell of a thread a test runs (`Slot`) and the party of that thread (`Spawned`): what a
# cell holds before, after a value and after an error, and the text a finished thread says of itself.
# =============================================================================
#
# The port of `Spawned` and its slot of crates/hostkeeper-daemon/src/testing/signal.rs. The Rust has no test of its harness; a
# harness failure (the text a double gives when a test misuses it) is tested here by a test that misuses it and asserts the text.
#
# Deviations from the Rust: a body that raises is the panic, so a `Spawned` that failed says `{name} raised {error}` where Rust
# says `{name} panicked`.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.testing_signal import Slot, Spawned


# The text `take` raises for `slot`; the test fails when it does not raise.
def _taken(slot: Slot[Int]) raises -> String:
    try:
        _ = slot.take()
    except e:
        return String(e)
    raise Error("take did not raise")


# Proves a cell nobody has set holds nothing: it is not set, has no value or error, and taking from it raises `the job has not ended`
# (the text of a test that reads a result before its thread ended). Catches a take of an unfinished job that answers a default value.
def test_taking_from_a_cell_that_was_never_set_says_the_job_has_not_ended() raises:
    var slot = Slot[Int]()
    assert_false(slot.is_set())
    assert_false(Bool(slot.peek()))
    assert_false(Bool(slot.error()))
    assert_equal(_taken(slot), "the job has not ended")


# Proves a value is kept and the first outcome stands: after `set(5)` the cell is set, `peek` and `take` give 5, a later `set(6)` and
# a later `fail` change nothing. Catches a cell that a second outcome overwrites.
def test_the_first_outcome_of_a_cell_stands() raises:
    var slot = Slot[Int]()
    slot.set(5)
    slot.set(6)
    slot.fail("too late")
    assert_true(slot.is_set())
    var seen = slot.peek()
    assert_equal(seen.value(), 5)
    assert_equal(slot.take(), 5)
    assert_false(Bool(slot.error()))


# Proves an error is kept as text and taking raises it: after `fail("boom")` the cell is set, `error` is the text, `peek` is none,
# and `take` raises `boom`; a later `set` changes nothing. Catches a failed job whose error is lost.
def test_an_error_is_kept_and_taken_as_the_text() raises:
    var slot = Slot[Int]()
    slot.fail("boom")
    slot.set(7)
    assert_true(slot.is_set())
    assert_false(Bool(slot.peek()))
    var error = slot.error()
    assert_equal(error.value(), "boom")
    assert_equal(_taken(slot), "boom")


# Proves a spawned party is over only when its job ended and says how: nothing while the cell is unset, `job returned 5` after a
# value, and `job raised boom` after an error; `result` and `join` give the value or raise the error. Catches a party that is over
# before its thread ended, or one that hides its error.
def test_a_spawned_party_says_how_its_job_ended() raises:
    var returned = Slot[Int]()
    var party = Spawned[Int](returned, "job")
    assert_false(Bool(party.is_over()))
    returned.set(5)
    var over = party.is_over()
    assert_equal(over.value(), "job returned 5")
    assert_equal(party.result(), 5)
    assert_equal(party.join(), 5)

    var raised = Slot[Int]()
    var failing = Spawned[Int](raised, "job")
    raised.fail("boom")
    var over_failed = failing.is_over()
    assert_equal(over_failed.value(), "job raised boom")
    var text = String()
    try:
        _ = failing.join()
    except e:
        text = String(e)
    assert_equal(text, "boom")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
