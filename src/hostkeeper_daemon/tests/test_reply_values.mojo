# =============================================================================
# test_reply_values.mojo -- the values `reply.mojo` holds: when two answers, record states and forced results are the same, how
# an answer that is running is written, and the forced result of a record whose force has no verdict yet.
# =============================================================================
#
# Not a port of a Rust test: the Rust `Reply`, `RecordState` and `ForcedResult` derive `PartialEq` and `Debug`, which nothing
# tests there; the Mojo code writes both by hand (`__eq__`, `write_to`), so each arm is run here. The behaviour the arms serve
# (`Daemon.order` answers, `Daemon.status`, the heartbeat's forced verdict) is tested by test_force_resume.mojo, test_status.mojo
# and the order tests.
# Not ported: nothing; there is no Rust test to port.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step, Verdict
from hostkeeper_steps.force import ForceFailure, ForcePhase, ForceRecord, ForceVerdict
from hostkeeper_steps.record import HookSel, Progress, Record, State

from hostkeeper_daemon.installed import Lifecycle
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import ForcedResult, RecordState, Reply, ServiceStatus
from hostkeeper_daemon.testing_assert import name


def _hex(pair: String) -> String:
    """`pair` 32 times: 64 hexadecimal digits."""
    var out = String()
    for _ in range(32):
        out += pair
    return out^


def _record(version: String) -> Record:
    """The record of `web` at its `verify` for `version`, finished and succeeded."""
    return Record(
        1,
        "web",
        version,
        _hex("cd"),
        _hex("ab"),
        Optional[String](),
        1,
        "/state/web/params.toml",
        Step.VERIFY,
        1,
        State.finished(Verdict.succeeded(False), Optional[String]()),
        HookSel.NEW,
        Progress(),
    )


def _forced(order_id: Optional[String], verdict: Optional[ForceVerdict]) -> Record:
    """A finished record of `web` that is the journal of a force to 2.0.0 (try 3, order id `order_id`), with `verdict`."""
    var rec = _record("2.0.0")
    rec.force = Optional[ForceRecord](
        ForceRecord(
            "2.0.0", _hex("ab"), Optional[String]("1.0.0"), ForcePhase.VERDICTED, 3, 0, order_id.copy(), verdict.copy()
        )
    )
    return rec^


def _status(var rec: Record) -> ServiceStatus:
    """What the daemon holds about `web` when its record is `rec`, finished."""
    return ServiceStatus(
        name("web"),
        None,
        None,
        False,
        False,
        RecordState.finished(rec^),
        Lifecycle.RUNNING,
        None,
        None,
    )


# Proves an answer that is running is written as `Running` (Rust's `Debug`), and is not the same answer as a refusal, a finished
# order or an interrupted one: answers of two kinds are never equal, whatever their other fields hold.
# Catches an answer of one kind that compares equal to an answer of another.
def test_a_running_answer_is_written_as_running_and_equals_no_other_kind() raises:
    var running = Reply.running()
    assert_equal(String(running), "Running")
    assert_true(running == Reply.running())
    var others = List[Reply]()
    others.append(Reply.refused(Refusal.BUSY, "web is locked"))
    others.append(Reply.interrupted(Refusal.BUSY, "web is locked"))
    others.append(Reply.finished(Verdict.succeeded(False), Optional[String]()))
    for other in others:
        assert_false(running == other, String(other))
        assert_false(other == running, String(other))
        assert_true(running != other, String(other))


# Proves two finished answers are the same only when they carry the same reason: one with a reason is not one without, either way
# round, and two reasons that differ are two answers; the same reason is the same answer.
# Catches a finished answer that compares equal to one with another reason, or with none.
def test_finished_answers_are_the_same_only_with_the_same_reason() raises:
    var verdict = Verdict.succeeded(False)
    var with_reason = Reply.finished(verdict.copy(), Optional[String]("start_failed"))
    var without = Reply.finished(verdict.copy(), Optional[String]())
    assert_false(with_reason == without)
    assert_false(without == with_reason)
    assert_false(with_reason == Reply.finished(verdict.copy(), Optional[String]("link_failed")))
    assert_true(with_reason == Reply.finished(verdict.copy(), Optional[String]("start_failed")))
    assert_true(without == Reply.finished(verdict.copy(), Optional[String]()))
    assert_false(with_reason == Reply.finished(verdict.copy(), Optional[String]("start_failed"), True))


# Proves the states of a step record are the same only for the same kind and the same content: an absent record is not a record
# of a newer schema; an unfinished record is the same as a copy of it and not the same as another record; an unreadable record is
# the same as another that is unreadable for the same reason and not for another; a newer one is the same for the same schema.
# Catches a record state that compares equal to one of another kind, or to a record of another content.
def test_record_states_are_the_same_only_for_the_same_kind_and_content() raises:
    assert_false(RecordState.absent() == RecordState.newer(UInt64(2)))
    assert_true(RecordState.absent() == RecordState.absent())
    assert_false(RecordState.unfinished(_record("2.0.0")) == RecordState.finished(_record("2.0.0")))

    assert_true(RecordState.unfinished(_record("2.0.0")) == RecordState.unfinished(_record("2.0.0")))
    assert_false(RecordState.unfinished(_record("2.0.0")) == RecordState.unfinished(_record("3.0.0")))
    assert_true(RecordState.finished(_record("2.0.0")) == RecordState.finished(_record("2.0.0")))
    assert_false(RecordState.finished(_record("2.0.0")) == RecordState.finished(_record("3.0.0")))

    assert_true(RecordState.unreadable("not json") == RecordState.unreadable("not json"))
    assert_false(RecordState.unreadable("not json") == RecordState.unreadable("not utf-8"))
    assert_true(RecordState.newer(UInt64(2)) == RecordState.newer(UInt64(2)))
    assert_false(RecordState.newer(UInt64(2)) == RecordState.newer(UInt64(3)))


# Proves two forced results are the same only when the order id, the try, the target and the verdict are: a result with an order id
# is not one without, either way round; two order ids that differ are two results; a copy is the same result.
# Catches a forced result that is read as the heartbeat's report of another order.
def test_forced_results_are_the_same_only_for_the_same_order() raises:
    var first = ForcedResult(Optional[String]("force-web-2.0.0"), UInt64(3), "2.0.0", ForceVerdict.succeeded())
    assert_true(first == ForcedResult(Optional[String]("force-web-2.0.0"), UInt64(3), "2.0.0", ForceVerdict.succeeded()))
    assert_false(first == ForcedResult(Optional[String](), UInt64(3), "2.0.0", ForceVerdict.succeeded()))
    assert_false(ForcedResult(Optional[String](), UInt64(3), "2.0.0", ForceVerdict.succeeded()) == first)
    assert_true(
        ForcedResult(Optional[String](), UInt64(3), "2.0.0", ForceVerdict.succeeded())
        == ForcedResult(Optional[String](), UInt64(3), "2.0.0", ForceVerdict.succeeded())
    )
    assert_false(first == ForcedResult(Optional[String]("force-web-3.0.0"), UInt64(3), "2.0.0", ForceVerdict.succeeded()))
    assert_false(first == ForcedResult(Optional[String]("force-web-2.0.0"), UInt64(4), "2.0.0", ForceVerdict.succeeded()))
    assert_false(first == ForcedResult(Optional[String]("force-web-2.0.0"), UInt64(3), "3.0.0", ForceVerdict.succeeded()))
    assert_false(
        first
        == ForcedResult(
            Optional[String]("force-web-2.0.0"), UInt64(3), "2.0.0", ForceVerdict.failed(ForceFailure.START_FAILED)
        )
    )


# Proves the forced result a service reports is the journal's, and only once the force has a verdict: a finished record of a force
# that has not recorded its verdict reports none (the heartbeat tells nothing of a force still under way), one that has reports the
# order's id, try, target and verdict; a finished record that is not a force's reports none.
# Catches a heartbeat that reports a verdict a force has not reached.
def test_a_force_with_no_verdict_reports_no_forced_result() raises:
    var open_force = _status(_forced(Optional[String]("force-web-2.0.0"), Optional[ForceVerdict]()))
    assert_false(Bool(open_force.forced()))

    var done = _status(_forced(Optional[String]("force-web-2.0.0"), Optional[ForceVerdict](ForceVerdict.succeeded())))
    var reported = done.forced()
    assert_true(Bool(reported))
    assert_true(
        reported.value()
        == ForcedResult(Optional[String]("force-web-2.0.0"), UInt64(3), "2.0.0", ForceVerdict.succeeded())
    )

    assert_false(Bool(_status(_record("2.0.0")).forced()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
