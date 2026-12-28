# =============================================================================
# test_link.mojo -- the link of the writing sessions, and the values the writer answers with, with no server.
# =============================================================================
#
# Ports the Rust test `the_link_counts_lost_sessions_and_revivals_of_the_pool` (store/postgres/writer.rs, `link_tests`),
# with the same sequence of calls and the same assertions, and adds the texts and equality of `State`, `Settled`,
# `WriteFail`, `Halt` and `Fault`, which the Rust tests reach through the store.
#
# Differences from the Rust test: the change of a settled commit is a token (`Optional[UInt64]`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.link import Link, Settled, State
from hostkeeper_coordinator_store.writer_types import Fault, FaultSlot, Halt, WriteFail, refusal, WAITED
from hostkeeper_coordinator_store.pg_error import Fail


# Proves: a link of two writers is up until a session is lost; a revival is asked for once and not again while a writer
# has yet to run it; the store is up as soon as no session is lost, though a writer has yet to report; a revival that
# brought nothing back leaves it lost for the next one; and once a writer is gone the store is stopped for good, asking
# for no revival, lost sessions or not.
# Catches: a second revival posted over one under way (two reopens of one session), a store that waits for every writer
# before it is up, and a stopped store that keeps reviving.
def test_the_link_counts_lost_sessions_and_revivals_of_the_pool() raises:
    var link = Link(2)
    assert_equal(link.state(), State.UP)
    assert_false(link.start_revival(), "nothing is lost")
    link.lose(True, False)
    assert_equal(link.state(), State.LOST)
    assert_true(link.start_revival())
    assert_equal(link.state(), State.REVIVING)
    assert_false(link.start_revival(), "one revival at a time")
    link.revived(False, Optional[Settled]())
    link.revived(False, Optional[Settled]())
    assert_equal(link.state(), State.LOST, "nothing came back")
    assert_true(link.start_revival())
    link.revived(True, Optional[Settled]())
    assert_equal(link.state(), State.UP, "up before the other writer reports")
    link.revived(False, Optional[Settled]())

    link.lose(True, True)
    assert_true(link.unsettled())
    link.stop()
    assert_equal(link.state(), State.STOPPED)
    assert_false(link.start_revival(), "a stopped store is not revived")


# Proves: a copy of a link is another handle to the same state: what one handle records the other sees.
# Catches: a link copied by value, so the writers and the store each watch a state of their own.
def test_a_copy_of_a_link_is_the_same_link() raises:
    var link = Link(1)
    var other = link.copy()
    other.lose(True, False)
    assert_equal(link.state(), State.LOST)
    link.stop()
    assert_equal(other.state(), State.STOPPED)


# Proves: the outcomes the revivals found are given in their order and once: a commit settled as landed with its
# change's token, one settled as not landed with none, and the count of commits waiting falls with each; a settle that
# arrives with nothing waiting does not take the count below zero.
# Catches: a landing taken twice, one lost, one whose change is dropped, and a count that wraps.
def test_the_outcomes_of_settled_commits_are_taken_in_order_and_once() raises:
    var link = Link(2)
    link.lose(True, True)
    link.lose(True, True)
    assert_true(link.unsettled())
    assert_true(link.start_revival())
    link.revived(True, Optional[Settled](Settled("a", True, Optional[UInt64](UInt64(7)))))
    assert_true(link.unsettled())
    link.revived(True, Optional[Settled](Settled("b", False, Optional[UInt64]())))
    assert_false(link.unsettled())
    link.revived(False, Optional[Settled](Settled("c", True, Optional[UInt64]())))
    var taken = link.take_settled()
    assert_equal(len(taken), 3)
    assert_equal(taken[0], Settled("a", True, Optional[UInt64](UInt64(7))))
    assert_equal(taken[1], Settled("b", False, Optional[UInt64]()))
    assert_equal(taken[2].id, "c")
    assert_false(link.unsettled(), "the count stays at zero")
    assert_equal(len(link.take_settled()), 0, "a landing is taken once")
    assert_equal(link.state(), State.UP)


# Proves: a state reads as the Rust variant is named (`Up`, `Lost`, `Reviving`, `Stopped`), and two states are equal
# when they are the same variant.
# Catches: a state whose name in a log or an assertion differs from the one the store reports.
def test_a_state_is_written_as_its_variant() raises:
    assert_equal(String(State.UP), "Up")
    assert_equal(String(State.LOST), "Lost")
    assert_equal(String(State.REVIVING), "Reviving")
    assert_equal(String(State.STOPPED), "Stopped")
    assert_true(State.UP != State.LOST)
    assert_true(State.UP == State.UP)


# Proves: a settled commit is written with its id and whether it landed, and two are equal only when the id, the answer
# and the token of the change all are.
# Catches: an equality that ignores the token, so a landing for another change reads as the one waited for.
def test_a_settled_commit_is_equal_by_id_answer_and_change() raises:
    var one = Settled("x", True, Optional[UInt64](UInt64(1)))
    assert_equal(String(one), "Settled { id: x, landed: True }")
    assert_true(one == Settled("x", True, Optional[UInt64](UInt64(1))))
    assert_true(one != Settled("y", True, Optional[UInt64](UInt64(1))))
    assert_true(one != Settled("x", False, Optional[UInt64](UInt64(1))))
    assert_true(one != Settled("x", True, Optional[UInt64](UInt64(2))))
    assert_true(one != Settled("x", True, Optional[UInt64]()))
    assert_true(Settled("x", True, Optional[UInt64]()) == Settled("x", True, Optional[UInt64]()))


# Proves: a failure of a write says its text whatever its kind, carries the transaction's id only for an unknown
# outcome, and a failure is equal to another of the same kind, text and id.
# Catches: a refusal read as a loss, and an unknown outcome that does not name its transaction.
def test_a_write_failure_has_a_kind_a_text_and_for_an_unknown_outcome_an_id() raises:
    var refused = WriteFail.refused("no")
    var lost = WriteFail.lost("gone")
    var unknown = WriteFail.unknown("id-1", "cut")
    assert_equal(refused.kind, WriteFail.REFUSED)
    assert_equal(lost.kind, WriteFail.LOST)
    assert_equal(unknown.kind, WriteFail.UNKNOWN)
    assert_equal(String(refused), "no")
    assert_equal(String(lost), "gone")
    assert_equal(String(unknown), "cut")
    assert_equal(unknown.id, "id-1")
    assert_equal(refused.id, "")
    assert_true(refused == WriteFail.refused("no"))
    assert_true(refused != WriteFail.lost("no"))
    assert_true(refused != WriteFail.refused("yes"))
    assert_true(unknown != WriteFail.unknown("id-2", "cut"))


# Proves: a statement the server refused reads as a halt that carries it and writes as the client's words, and a body's
# own refusal reads as a halt with its reason.
# Catches: a halt that loses the failure's text, or a refusal that keeps a placeholder failure's text.
def test_a_halt_is_a_failed_statement_or_a_refusal_of_the_body() raises:
    var pg = Halt.pg(Fail.pg("PgError[ERROR 22012]: division by zero", False))
    assert_equal(pg.kind, Halt.PG)
    assert_equal(String(pg), "ERROR: division by zero (SQLSTATE 22012)")
    var refuse = Halt.refuse("the edit was dropped")
    assert_equal(refuse.kind, Halt.REFUSE)
    assert_equal(String(refuse), "the edit was dropped")
    assert_equal(refuse.why, "the edit was dropped")


# Proves: a fault slot hands the fault set once and then none, a copy shares the slot, and a fault is written as the
# Rust variant is named.
# Catches: a fault that fires on every commit after the one the test meant, and a slot copied by value.
def test_a_fault_is_taken_once_and_shared_by_the_copies_of_its_slot() raises:
    var slot = FaultSlot()
    assert_equal(slot.take(), Fault.NONE)
    var other = slot.copy()
    other.set(Fault.LOSE_AFTER_COMMIT)
    assert_equal(slot.take(), Fault.LOSE_AFTER_COMMIT)
    assert_equal(slot.take(), Fault.NONE)
    slot.set(Fault.CANCEL_AT_COMMIT)
    assert_equal(other.take(), Fault.CANCEL_AT_COMMIT)
    assert_equal(String(Fault.NONE), "None")
    assert_equal(String(Fault.LOSE_AFTER_COMMIT), "LoseAfterCommit")
    assert_equal(String(Fault.CANCEL_AT_COMMIT), "CancelAtCommit")
    assert_true(Fault.NONE != Fault.CANCEL_AT_COMMIT)


# Proves: the refusal of a statement whose bounded wait ran out is led by the fixed words and then the server's, and
# any other refusal is the server's words alone.
# Catches: a lock timeout told as a plain refusal, so nothing says the session stays.
def test_a_wait_that_ran_out_is_refused_with_the_fixed_words_first() raises:
    assert_equal(
        refusal("PgError[ERROR 55P03]: canceling statement due to lock timeout", "why"),
        String(WAITED) + ": why",
    )
    assert_equal(refusal("PgError[ERROR 57014]: canceling statement due to user request", "why"), String(WAITED) + ": why")
    assert_equal(refusal("PgError[ERROR 22012]: division by zero", "why"), "why")
    assert_equal(
        String(WAITED),
        "a statement of this write ran out its bounded wait (for a lock another transaction held, or for its own run): nothing of it is written, and the session stays",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
