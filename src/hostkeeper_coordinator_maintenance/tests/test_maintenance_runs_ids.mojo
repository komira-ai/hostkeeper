# =============================================================================
# test_maintenance_runs_ids.mojo -- pruning the runs, their ids, and the order id and the bake of a host's turn
# (maintenance_runs.mojo).
# =============================================================================
#
# Ports nine of the tests of crates/hostkeeper-coordinator/src/maintenance_runs_tests.rs: prune_under_the_cap,
# prune_drops_the_oldest_ended, prune_never_drops_an_unended_run, prune_keeps_an_ended_run_that_holds_a_halted_host,
# new_id_counts_from_one_and_skips_taken, a_hosts_order_id_names_its_offer_and_stays_an_order_id and
# only_a_done_host_under_its_count_bakes. Not ported: none.
# New: a_queued_act_counts_the_order_tries_from_two (`RunHost::queue`), a_turn_shows_refused_only_while_it_stages_with_a_reason
# (`refused`, `shown_step`), a_put_back_before_a_drain_ends_the_turn_and_is_sent_once_halted (`put_back_undrained`,
# `put_back_before_drain`): the Rust tests of the operator's calls (maintenance_operator_tests.rs) drive these through the
# calls, which are ported in test_maintenance_operator.mojo, so the functions are tested here at their own edges.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import OrderId

from hostkeeper_coordinator_store.maintenance_runs import Act, MAX_RUNS, Run, RunHost, Step

from hostkeeper_coordinator_maintenance.maintenance_runs import (
    MAX_OFFERED_AGAIN,
    NOT_DRAINED,
    REFUSED,
    bakes,
    ended_at,
    new_id,
    next_order_id,
    order_id,
    order_id_of,
    prune,
    put_back_before_drain,
    put_back_undrained,
    queue,
    refused,
    shown_step,
)
from hostkeeper_coordinator_maintenance.testing import NOW, add, host, numbered, run


comptime _NONE = 0
comptime _ALL = 1
comptime _ALL_BUT_FIRST = 2
comptime _ONLY_FIFTH = 3


def _numbered_runs(count: Int, which: Int) -> List[Run]:
    """`count` runs, each with a waiting host, those `which` names ended (cancelled)."""
    var out = List[Run]()
    for n in range(count):
        var ended = (
            which == _ALL or (which == _ALL_BUT_FIRST and n != 0) or (which == _ONLY_FIFTH and n == 5)
        )
        out.append(numbered(n, ended))
    return out^


def _ids(runs: List[Run]) -> List[String]:
    var out = List[String]()
    for i in range(len(runs)):
        out.append(runs[i].id.copy())
    return out^


# Proves: at or under the cap no run is dropped, ended or not. Catches: a prune that drops a run when it has not passed the cap.
def test_prune_under_the_cap() raises:
    var runs = _numbered_runs(MAX_RUNS, _ALL)
    var before = _ids(runs)
    prune(runs, NOW)
    var after = _ids(runs)
    assert_equal(len(after), len(before))
    for i in range(len(before)):
        assert_equal(after[i], before[i])
    var few = _numbered_runs(1, _ALL)
    prune(few, NOW)
    assert_equal(len(few), 1)


# Proves: over the cap the oldest ended runs are dropped until the cap is met, in order, and a run that has not ended is kept
# however old. Catches: the newest runs dropped instead of the oldest, or a run that has not ended dropped.
def test_prune_drops_the_oldest_ended() raises:
    var runs = _numbered_runs(MAX_RUNS + 2, _ALL_BUT_FIRST)
    prune(runs, NOW)
    assert_equal(len(runs), MAX_RUNS)
    assert_equal(runs[0].id, "run-0")
    assert_equal(runs[1].id, "run-3")
    assert_equal(runs[len(runs) - 1].id, "run-" + String(MAX_RUNS + 1))


# Proves: when no run over the cap has ended, none is dropped. Catches: a run that is still to start dropped to meet the cap.
def test_prune_never_drops_an_unended_run() raises:
    var runs = _numbered_runs(MAX_RUNS + 3, _NONE)
    prune(runs, NOW)
    assert_equal(len(runs), MAX_RUNS + 3)
    var mixed = _numbered_runs(MAX_RUNS + 3, _ONLY_FIFTH)
    prune(mixed, NOW)
    assert_equal(len(mixed), MAX_RUNS + 2)
    var ids = _ids(mixed)
    for i in range(len(ids)):
        assert_true(ids[i] != "run-5")


# Proves: over the cap a cancelled run that holds a halted host is kept, though it has ended and is the oldest, and the next
# oldest ended run is dropped in its place; the halted host is still in its turn after the prune. Catches: a halted host
# dropped with its run, leaving it halted for no operator to put back.
def test_prune_keeps_an_ended_run_that_holds_a_halted_host() raises:
    var runs = _numbered_runs(MAX_RUNS + 1, _ALL)
    runs[0].hosts = List[RunHost]()
    runs[0].hosts.append(host("host-h", "web", Step.HALTED, 5))
    assert_true(ended_at(runs[0], NOW))
    prune(runs, NOW)
    assert_equal(len(runs), MAX_RUNS)
    assert_equal(runs[0].id, "run-0")
    assert_true(runs[0].hosts[0].step == Step.HALTED)
    assert_equal(runs[1].id, "run-2")
    var ids = _ids(runs)
    for i in range(len(ids)):
        assert_true(ids[i] != "run-1")


# Proves: the first id of a time is `run-<unix>-1`, a number a run holds is skipped to the smallest free one, and the id is a
# valid order id, the longest one too. Catches: an id that repeats one a run holds, or one too long to be an order id.
def test_new_id_counts_from_one_and_skips_taken() raises:
    assert_equal(new_id(List[Run](), NOW), "run-1900000000-1")
    var taken = List[Run]()
    taken.append(run("run-1900000000-1"))
    taken.append(run("run-1900000000-2"))
    taken.append(run("run-1900000000-4"))
    taken.append(run("run-1900000001-3"))
    var id = new_id(taken, NOW)
    assert_equal(id, "run-1900000000-3")
    assert_true(Bool(OrderId.parse(id)))
    var longest = new_id(List[Run](), 9_999_999_999_999)
    assert_true(Bool(OrderId.parse(longest)), longest)


# Proves: a host's order id is `maintain-<run id>` for its first offer and `maintain-<run id>-<n>` for the n-th; the next one
# is the following offer's only for a deferred host; and at `MAX_OFFERED_AGAIN`, with the longest run id `new_id` makes, it is
# still a valid order id (at most 64 bytes). Catches: a host offered again under the id of its earlier offer, and an id over the
# wire's bound that its daemon would refuse.
def test_a_hosts_order_id_names_its_offer_and_stays_an_order_id() raises:
    var turn = host("h1", "web", Step.STAGING, 0)
    assert_equal(order_id(turn, "run-1-1"), "maintain-run-1-1")
    assert_equal(next_order_id(turn, "run-1-1"), "maintain-run-1-1")
    turn.step = Step.DEFERRED
    assert_equal(next_order_id(turn, "run-1-1"), "maintain-run-1-1-2")
    turn.offered_again = 1
    assert_equal(order_id(turn, "run-1-1"), "maintain-run-1-1-2")
    assert_equal(next_order_id(turn, "run-1-1"), "maintain-run-1-1-3")
    turn.step = Step.WAITING
    assert_equal(next_order_id(turn, "run-1-1"), "maintain-run-1-1-2")

    var longest = "run-" + String(UInt64.max) + "-" + String(UInt64.max)
    assert_equal(longest.byte_length(), 45)
    var id = order_id_of(longest, MAX_OFFERED_AGAIN)
    assert_equal(id.byte_length(), 64)
    assert_true(Bool(OrderId.parse(id)), id)


# Proves: a done host bakes while its count is under its group's `bake_beats` and not once it is there, and a host at any other
# step never bakes. Catches: a bake that holds a place for a host that is not done, or past its count.
def test_only_a_done_host_under_its_count_bakes() raises:
    var turn = host("h1", "web", Step.DONE, 0)
    turn.baked_beats = 1
    assert_true(bakes(turn, 2))
    assert_false(bakes(turn, 1))
    assert_false(bakes(turn, 0))
    var steps = Step.all()
    for i in range(len(steps)):
        if steps[i] == Step.DONE:
            continue
        turn.step = steps[i]
        assert_false(bakes(turn, 2), steps[i].as_str())


# Proves: queueing an act numbers its try past the last one the coordinator made, the first try being 1, so the first act is
# try 2, and a newer act replaces the one queued. Catches: an act sent to its daemon under the try of the order it answers.
def test_a_queued_act_counts_the_order_tries_from_two() raises:
    var turn = host("h1", "web", Step.HALTED, 0)
    queue(turn, Act.RETRY)
    assert_equal(turn.order_try, 2)
    assert_true(turn.queued.value() == Act.RETRY)
    queue(turn, Act.PUT_BACK)
    assert_equal(turn.order_try, 3)
    assert_true(turn.queued.value() == Act.PUT_BACK)
    turn.order_try = 7
    queue(turn, Act.RETRY)
    assert_equal(turn.order_try, 8)
    turn.order_try = UInt64.max
    queue(turn, Act.RETRY)
    assert_equal(turn.order_try, UInt64.max)


# Proves: a turn is refused while it stages with a reason, and is shown `refused` then and at no other step; with no reason, or
# at another step with one, it shows its step's name. Catches: a refused order shown staging, and a halted turn shown refused.
def test_a_turn_shows_refused_only_while_it_stages_with_a_reason() raises:
    var turn = host("h1", "web", Step.STAGING, 0)
    assert_false(refused(turn))
    assert_equal(shown_step(turn), "staging")
    turn.reason = "busy: another turn"
    assert_true(refused(turn))
    assert_equal(shown_step(turn), String(REFUSED))
    turn.step = Step.HALTED
    assert_false(refused(turn))
    assert_equal(shown_step(turn), "halted")


# Proves: a put back before the host drained ends its turn at once as done, since now, with the reason `put back before it
# drained` and the act queued; the put back is sent once its daemon halts, which is when the turn is done and a put back is
# queued, and at no other turn. Catches: a turn put back before it drained that waits for a halt that never comes, or one that
# is sent a put back while it applies.
def test_a_put_back_before_a_drain_ends_the_turn_and_is_sent_once_halted() raises:
    var turn = host("h1", "web", Step.STAGING, 5)
    assert_false(put_back_before_drain(turn))
    put_back_undrained(turn, 70)
    assert_true(turn.step == Step.DONE)
    assert_equal(turn.since_unix, 70)
    assert_equal(turn.reason, String(NOT_DRAINED))
    assert_equal(String(NOT_DRAINED), "put back before it drained")
    assert_true(turn.queued.value() == Act.PUT_BACK)
    assert_equal(turn.order_try, 2)
    assert_true(put_back_before_drain(turn))
    turn.queued = Optional[Act](Act.RETRY)
    assert_false(put_back_before_drain(turn))
    turn.queued = Optional[Act](Act.PUT_BACK)
    turn.step = Step.HALTED
    assert_false(put_back_before_drain(turn))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
