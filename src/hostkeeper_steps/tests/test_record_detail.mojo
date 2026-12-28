# =============================================================================
# test_record_detail.mojo -- the hook's `detail` in the step record, and what the
# record keeps of a `verify` that defers and of the failure a `rollback` follows.
# The port of the pure parts of crates/hostkeeper-steps/tests/record_detail.rs.
# =============================================================================
#
# Ported: a_line_with_a_detail_replaces_the_kept_one_and_a_line_without_leaves_it,
# only_the_line_of_a_step_that_did_not_succeed_keeps_its_detail,
# the_finished_detail_is_the_one_kept_under_the_verdicts_reason,
# the_detail_is_written_only_when_kept_and_an_older_record_loads_without_it,
# the_cause_is_the_reason_with_the_detail_kept_under_it and
# deferrals_and_a_cause_are_written_only_when_kept_and_an_older_record_loads_without_them.
#
# In test_runner_window.mojo (they run the runner through a verify window and read what it keeps in the record):
# a_verify_cut_off_by_its_window_after_deferrals_is_reported_with_the_last_one and
# a_window_that_ends_on_a_deferral_says_so_in_words.
#
# In test_runner_record.mojo (they run the runner and read what it keeps in the record):
# a_verify_that_fails_of_its_own_after_deferrals_is_reported_as_it_says,
# a_failure_keeps_its_reason_and_detail_through_a_rollback_that_says_its_own,
# a_deferral_is_on_disk_before_the_wait_and_counted_once_across_a_restart,
# an_abort_read_before_the_wait_of_a_deferral_ends_the_update_without_it and
# verify_that_defers_past_the_window_rolls_back.
#
# Changes from the Rust: a JSON member is compared as the compact text it writes
# (the members come out in the order of the struct), where Rust compares
# `serde_json::Value`s.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Step, StepReport, Verdict

from hostkeeper_steps._json import parse
from hostkeeper_steps.clock import BootId, Stamp
from hostkeeper_steps.record import (
    Deferrals,
    HookDetail,
    HookSel,
    Progress,
    Record,
    SCHEMA,
    State,
)
from hostkeeper_steps.record_json import (
    hook_detail_to_value,
    record_from_json,
    deferrals_to_value,
    record_to_json,
    record_to_value,
)


def _stamp(boot: String, secs: UInt64) -> Stamp:
    """A stamp of the boot `boot`; an empty one is a boot that cannot be read."""
    var id = Optional[BootId]()
    try:
        id = Optional[BootId](BootId.new("a test", boot))
    except:
        pass
    return Stamp(id^, secs)


def _record(var state: State, var progress: Progress) -> Record:
    var rec = Record(
        SCHEMA,
        "js-agent",
        "2.0.0",
        "abc",
        "0123",
        None,
        1,
        "/state/params.toml",
        Step.PREPARE,
        1,
        state^,
        HookSel.NEW,
        progress^,
    )
    rec.order_try = Optional[UInt64](UInt64(1))
    return rec^


def _halted(reason: Optional[String]) -> State:
    return State.finished(Verdict.halt(), reason.copy())


def _kept(reason: Optional[String], text: String) -> Optional[HookDetail]:
    return Optional[HookDetail](HookDetail(reason.copy(), text.copy()))


def _same(a: Optional[HookDetail], b: Optional[HookDetail]) -> Bool:
    """Whether two kept details are both none or both the same."""
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not Bool(a) and not Bool(b)


def _said(got: Optional[String], want: String) -> Bool:
    """Whether `got` is the text `want`."""
    return Bool(got) and got.value() == want


def _some(text: String) -> Optional[String]:
    return Optional[String](text)


def _none() -> Optional[String]:
    return Optional[String]()


def _progress_with_detail(reason: Optional[String], text: String) -> Progress:
    var progress = Progress()
    progress.detail = _kept(reason, text)
    return progress^


# Proves each line with a detail replaces the kept one under its own reason (none when it gave none), and a line with none
# leaves it. Catches a line without a detail wiping the one kept, and a detail kept under the wrong reason.
def test_a_line_with_a_detail_replaces_the_kept_one_and_a_line_without_leaves_it() raises:
    var progress = Progress()
    progress.keep_detail(StepReport.read('{"reason":"bad_unit","detail":"first"}'))
    assert_true(_same(progress.detail, _kept(_some("bad_unit"), "first")))
    progress.keep_detail(StepReport.read('{"reason":"drain_bound"}'))
    progress.keep_detail(StepReport.read(""))
    assert_true(_same(progress.detail, _kept(_some("bad_unit"), "first")))
    progress.keep_detail(StepReport.read('{"detail":"second"}'))
    assert_true(_same(progress.detail, _kept(_none(), "second")))


# Proves only the line of a step that did not succeed keeps its detail: a step that exited 0 keeps nothing, and one that exited
# otherwise, or did not exit (killed), keeps it; either way the report is the line's. Catches the prose of a step that
# succeeded being kept, and later shown beside a verdict it does not explain.
def test_only_the_line_of_a_step_that_did_not_succeed_keeps_its_detail() raises:
    var said = '{"reason":"bad_unit","detail":"why"}'
    var progress = Progress()
    var report = progress.read_line(Optional[Int](0), Optional[String]('{"detail":"migrated 3 rows"}'))
    assert_true(_said(report.detail, "migrated 3 rows"))
    assert_false(Bool(progress.detail))
    var codes = List[Optional[Int]]()
    codes.append(Optional[Int](1))
    codes.append(Optional[Int](75))
    codes.append(Optional[Int](76))
    codes.append(Optional[Int]())
    for i in range(len(codes)):
        var again = Progress()
        var read = again.read_line(codes[i], Optional[String](said))
        assert_true(_said(read.reason, "bad_unit"), String(i))
        assert_true(_same(again.detail, _kept(_some("bad_unit"), "why")), String(i))
    var silent = Progress()
    assert_false(Bool(silent.read_line(Optional[Int](1), Optional[String]()).detail))
    assert_false(Bool(silent.detail))


# Proves a detail is given with a verdict it explains and no other: it is given when the record is finished, not `Succeeded`,
# with the reason it was kept under (none and none included), and not when the record is unfinished, succeeded, finished with
# another reason (one the updater gave of its own), or kept none. Catches a detail given with a verdict it does not explain.
def test_the_finished_detail_is_the_one_kept_under_the_verdicts_reason() raises:
    var same = _record(_halted(_some("state_invalid")), _progress_with_detail(_some("state_invalid"), "why"))
    assert_true(_said(same.finished_detail(), "why"))
    var neither = _record(_halted(_none()), _progress_with_detail(_none(), "why"))
    assert_true(_said(neither.finished_detail(), "why"))
    var other = _record(_halted(_some("artifact_changed")), _progress_with_detail(_some("state_invalid"), "why"))
    assert_false(Bool(other.finished_detail()))
    var own = _record(_halted(_some("artifact_changed")), _progress_with_detail(_none(), "why"))
    assert_false(Bool(own.finished_detail()))
    var unfinished = _record(State.pending(), _progress_with_detail(_some("state_invalid"), "why"))
    assert_false(Bool(unfinished.finished_detail()))
    var succeeded = _record(State.finished(Verdict.succeeded(False), _none()), _progress_with_detail(_none(), "why"))
    assert_false(Bool(succeeded.finished_detail()))
    var none = _record(_halted(_some("state_invalid")), Progress())
    assert_false(Bool(none.finished_detail()))


# Proves the detail is additive on disk: a record with a kept detail writes it as `progress.detail` (`reason` left out when
# none), a record without one writes no member, and a record written before the field existed loads with none. Catches a
# format change that is not additive.
def test_the_detail_is_written_only_when_kept_and_an_older_record_loads_without_it() raises:
    var with_detail = _record(_halted(_some("state_invalid")), _progress_with_detail(_some("state_invalid"), "why"))
    var json = record_to_value(with_detail)
    assert_equal(json.get("progress").get("detail").serialize(), '{"reason":"state_invalid","text":"why"}')
    assert_true(record_from_json(record_to_json(with_detail)) == with_detail)
    var reasonless = HookDetail(_none(), "why")
    assert_equal(hook_detail_to_value(reasonless).serialize(), '{"text":"why"}')
    var without = _record(_halted(_some("state_invalid")), Progress())
    var bare = record_to_value(without)
    assert_false(bare.get("progress").has("detail"))
    var older = record_to_json(without)
    var loaded = record_from_json(older)
    assert_false(Bool(loaded.progress.detail))
    assert_true(loaded == without)


# Proves the cause is the reason with the detail kept under it, none when the detail was kept under another reason or is
# empty, and a `rollback` that succeeded makes it the kept detail again, under the failure's reason. Catches the cause kept
# under the wrong reason, or an empty one kept.
def test_the_cause_is_the_reason_with_the_detail_kept_under_it() raises:
    var progress = Progress()
    progress.reason = _some("wrong_build")
    progress.detail = _kept(_some("wrong_build"), "the gauge says 0.3.211")
    progress.stderr_tail.append("boom")
    progress.keep_cause()
    assert_true(_same(progress.cause, _kept(_some("wrong_build"), "the gauge says 0.3.211")))
    assert_equal(len(progress.cause_stderr_tail), 1)
    progress.detail = _kept(_some("draining"), "the old instance drains")
    progress.stderr_tail = List[String]()
    assert_true(_said(progress.restore_cause(), "wrong_build"))
    assert_true(_same(progress.detail, _kept(_some("wrong_build"), "the gauge says 0.3.211")))
    assert_false(Bool(progress.cause))
    assert_equal(len(progress.stderr_tail), 1)
    assert_equal(progress.stderr_tail[0], "boom")
    assert_equal(len(progress.cause_stderr_tail), 0)
    assert_true(_said(progress.restore_cause(), "wrong_build"))

    progress.detail = _kept(_some("draining"), "the old instance drains")
    progress.keep_cause()
    assert_false(Bool(progress.cause))
    progress.detail = _kept(_some("wrong_build"), "")
    progress.keep_cause()
    assert_false(Bool(progress.cause))
    progress.detail = None
    progress.keep_cause()
    assert_false(Bool(progress.cause))


# Proves deferrals and a cause are additive on disk: they are written as `progress.deferrals` and `progress.cause` (a reason
# or a detail left out when none), a record without them writes no member, and a record written before they existed loads with
# none; two deferrals count two and keep the first's time. Catches a format change that is not additive, and a count or a time
# that is not the window's.
def test_deferrals_and_a_cause_are_written_only_when_kept_and_an_older_record_loads_without_them() raises:
    var stamp = _stamp("b", 7)
    var first = Deferrals.after(None, StepReport.read(""), stamp, 3)
    var second = Deferrals.after(
        Optional[Deferrals](first.copy()),
        StepReport.read('{"class":"environment","reason":"provider_busy","detail":"why"}'),
        _stamp("", 9),
        4,
    )
    var progress = Progress()
    progress.deferrals = Optional[Deferrals](second.copy())
    progress.cause = _kept(_some("provider_busy"), "why")
    var with_both = _record(_halted(_some("provider_busy")), progress^)
    var json = record_to_value(with_both)
    assert_equal(
        json.get("progress").get("deferrals").serialize(),
        '{"count":2,"since":{"boot_id":"b","mono_secs":7},"class":"environment","reason":"provider_busy","detail":"why","attempt":4}',
    )
    assert_equal(json.get("progress").get("cause").serialize(), '{"reason":"provider_busy","text":"why"}')
    var quiet = Deferrals.after(None, StepReport.read(""), stamp, 1)
    assert_equal(
        deferrals_to_value(quiet).serialize(),
        '{"count":1,"since":{"boot_id":"b","mono_secs":7},"class":"release","attempt":1}',
    )
    assert_true(record_from_json(record_to_json(with_both)) == with_both)
    var without = _record(_halted(_none()), Progress())
    var bare = record_to_value(without)
    assert_false(bare.get("progress").has("deferrals"))
    assert_false(bare.get("progress").has("cause"))
    var loaded = record_from_json(record_to_json(without))
    assert_false(Bool(loaded.progress.deferrals))
    assert_false(Bool(loaded.progress.cause))


# Proves the deferrals read the class, reason and detail of the last line and the first's time: the second deferral says
# `environment` where the first said nothing, and the count counts both. Catches a count restarted or a time taken from the
# last deferral.
def test_the_deferrals_keep_the_first_time_and_the_last_line() raises:
    var first = Deferrals.after(None, StepReport.read(""), _stamp("b", 7), 3)
    assert_equal(first.count, UInt32(1))
    assert_true(first.class_ == Class.RELEASE)
    assert_false(Bool(first.reason))
    var second = Deferrals.after(
        Optional[Deferrals](first.copy()), StepReport.read('{"class":"environment","reason":"busy"}'), _stamp("b", 99), 4
    )
    assert_equal(second.count, UInt32(2))
    assert_true(second.since == _stamp("b", 7))
    assert_true(second.class_ == Class.ENVIRONMENT)
    assert_true(_said(second.reason, "busy"))
    assert_false(Bool(second.detail))
    assert_equal(second.attempt, UInt32(4))
    assert_false(first == second)
    assert_true(first == first.copy())


# Proves a count that has reached its largest value stays there. Catches a count that wraps to zero.
def test_a_deferral_count_at_its_largest_value_stays() raises:
    var worn = Deferrals(UInt32(4294967295), _stamp("b", 7), Class.RELEASE, None, None, 1)
    var after = Deferrals.after(Optional[Deferrals](worn^), StepReport.read(""), _stamp("b", 8), 2)
    assert_equal(after.count, UInt32(4294967295))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
