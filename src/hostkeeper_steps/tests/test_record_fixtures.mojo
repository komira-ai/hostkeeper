# =============================================================================
# test_record_fixtures.mojo -- the step-record fixtures: every directory of
# crates/hostkeeper-steps/tests/fixtures loads, and every record fixture is
# written back byte for byte.
# =============================================================================
#
# New in the Mojo port (the step's required "step-record fixtures" test): in Rust each
# fixture is read by the test of the module that owns it (record, kbf_tag, force_record,
# abort, selfupdate_settle, selfupdate_activate, handover, leases_live); here one file
# holds all seven directories to the one rule they share (AGENTS B8: a record written by
# an earlier release is read by this one, and written back the way it was).
#
# A fixture the Rust crate wrote with `to_vec_pretty` ends without a line feed (the
# kbf-v0.0.64 files); the others, written by hand or by a tool, end with one. A record
# fixture is "written back byte for byte" when the bytes `save` writes are the bytes of
# the file, but for that last line feed.
#
# The port of `a_record_with_awaiting_restart_loads_in_the_old_reader_shape` of crates/hostkeeper-steps/tests/selfupdate_settle.rs
# is `test_a_record_with_awaiting_restart_loads_in_the_old_reader_shape`: the old reader's struct (`OldRecord`, a serde type
# that does not declare the member) is the record with the member removed, which is written, read and written again.
#
# Files read, staged from //crates/hostkeeper-steps:tests/fixtures/<dir> under golden/<dir>:
# golden/aborted (finished.json), golden/activate-pending (record.json),
# golden/awaiting-restart (record.json, bad-versions-later.json), golden/before-order-try
# (finished.json), golden/force (strings.json), golden/hand-over (record.json) and
# golden/kbf-v0.0.64 (done.json, finished.json, kbf-ci-pinned.json, newer-schema.json,
# pending.json, reason-absent.json, running.json, unknown-field.json).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step, Verdict

from hostkeeper_steps._json import parse
from hostkeeper_steps._sys import join, list_names, read_text
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.force import ForcePhase, ForceVerdict
from hostkeeper_steps.record import (
    RECORD_FILE,
    AwaitingRestart,
    HookSel,
    Loaded,
    PendingActivate,
    Record,
    State,
)
from hostkeeper_steps.record_json import (
    force_phase_from_value,
    force_verdict_from_value,
    record_from_json,
    record_to_json,
)
from hostkeeper_steps.record_store import RecordStore


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _loaded(path: String, tag: String) raises -> Record:
    """The record the fixture `path` holds, read through a store: the fixture is put in a state directory as the record."""
    var dir = scratch(test_tmpdir(), "fixture_" + tag)
    _put(join(dir, RECORD_FILE), read_text(path))
    var loaded = RecordStore(dir).load()
    assert_equal(loaded.kind, Loaded.CURRENT, path)
    return loaded.record.take()


def _written(rec: Record, tag: String) raises -> String:
    """The bytes `save` writes for `rec`, as text."""
    var dir = scratch(test_tmpdir(), "fixture_written_" + tag)
    RecordStore(dir).save(rec)
    return read_text(join(dir, RECORD_FILE))


def _records() -> List[String]:
    """Every fixture that is a record written with the layout `save` writes."""
    return [
        "golden/aborted/finished.json",
        "golden/activate-pending/record.json",
        "golden/awaiting-restart/record.json",
        "golden/before-order-try/finished.json",
        "golden/hand-over/record.json",
        "golden/kbf-v0.0.64/pending.json",
        "golden/kbf-v0.0.64/running.json",
        "golden/kbf-v0.0.64/done.json",
        "golden/kbf-v0.0.64/finished.json",
    ]


def _save_matches(written: String, text: String) -> Bool:
    """Whether `written` is `text` but for a line feed at its end."""
    return written == text or written + "\n" == text


# Proves every record fixture loads as a current record and is written back byte for byte: loading it and saving it gives its
# bytes (but for the line feed some of them end with). Catches a layout, a member order or an additive member that is read and
# not written as it was, which would change a record of an earlier release on its first rewrite.
def test_every_record_fixture_is_written_back_byte_for_byte() raises:
    var paths = _records()
    for i in range(len(paths)):
        var text = read_text(paths[i])
        var rec = _loaded(paths[i], String(i))
        var written = _written(rec, String(i))
        assert_true(_save_matches(written, text), paths[i])
        assert_true(record_from_json(record_to_json(rec)) == rec, paths[i])


# Proves the aborted-update fixture loads: a record finished `Halt` with the reason `aborted_by_operator` and a try of 3, and
# it adds no member and no schema. Catches an abort record that no longer reads.
def test_the_aborted_fixture_loads() raises:
    var rec = _loaded("golden/aborted/finished.json", "aborted")
    assert_equal(rec.service, "web")
    assert_equal(rec.generation, UInt64(7))
    assert_true(rec.step == Step.PREPARE)
    assert_true(rec.state.is_finished())
    assert_true(rec.state.verdict == Verdict.halt())
    assert_equal(rec.state.reason.value(), "aborted_by_operator")
    assert_equal(rec.order_try.value(), UInt64(3))
    assert_false(rec.forced)
    assert_false(Bool(rec.force))


# Proves the activate-pending fixture loads unfinished: `done` at `cleanup` with the pending `activate` and no wait for a
# restart, the order id kept. Catches an `activate` that an earlier release wrote and this one does not read.
def test_the_activate_pending_fixture_loads() raises:
    var rec = _loaded("golden/activate-pending/record.json", "activate")
    assert_equal(rec.service, "hostkeeper")
    assert_equal(rec.target_version, "1.6.0")
    assert_true(rec.step == Step.CLEANUP)
    assert_equal(rec.state.kind, State.DONE)
    assert_equal(rec.state.code.value(), Int32(0))
    assert_false(Bool(rec.state.last_line))
    assert_true(rec.progress.committed)
    assert_false(Bool(rec.progress.awaiting_restart))
    assert_true(rec.progress.activate.value() == PendingActivate("1.6.0", False, Optional[String]("order-7")))
    assert_equal(rec.order_try.value(), UInt64(2))


# Proves the awaiting-restart fixtures load: the record is `done` at `cleanup` waiting for its restart (no order id, no hand-over
# member), and the list of bad versions of a later release, which is no record, reads as a record of a newer schema that is
# never changed. Catches a wait for the restart that an earlier release wrote and this one does not read, or a later release's
# file read as ours.
def test_the_awaiting_restart_fixtures_load() raises:
    var rec = _loaded("golden/awaiting-restart/record.json", "awaiting")
    assert_equal(rec.service, "hostkeeper")
    assert_equal(rec.target_version, "1.5.0")
    assert_equal(rec.state.kind, State.DONE)
    assert_true(rec.progress.awaiting_restart.value() == AwaitingRestart("1.5.0", False, None, None, None))
    assert_false(Bool(rec.progress.activate))
    assert_equal(rec.order_try.value(), UInt64(4))
    var dir = scratch(test_tmpdir(), "fixture_bad_versions")
    var text = read_text("golden/awaiting-restart/bad-versions-later.json")
    _put(join(dir, RECORD_FILE), text)
    assert_true(RecordStore(dir).load() == Loaded.newer(2))
    assert_equal(read_text(join(dir, RECORD_FILE)), text)


# Proves the record of a hand-over fixture loads with the two additive members `next` and `starts` (0 when written), the order
# id, and the promotion. Catches a reader of today that does not read what a release that hands over will write.
def test_the_hand_over_fixture_loads() raises:
    var rec = _loaded("golden/hand-over/record.json", "hand_over")
    var wait = rec.progress.awaiting_restart.value().copy()
    assert_equal(wait.version, "1.5.0")
    assert_true(wait.verdict_promotion_pending)
    assert_equal(wait.order_id.value(), "order-hostkeeper-1.5.0")
    assert_equal(wait.next.value(), "1.5.0")
    assert_equal(wait.starts.value(), UInt32(0))
    assert_equal(rec.state.kind, State.DONE)
    assert_true(rec.hook == HookSel.NEW)


# Proves the record that was written before `order_try` existed loads with no try and as a finished `Succeeded`. Catches
# `order_try` made a required member.
def test_the_before_order_try_fixture_loads() raises:
    var rec = _loaded("golden/before-order-try/finished.json", "before_try")
    assert_false(Bool(rec.order_try))
    assert_equal(rec.target_version, "2.0.0")
    assert_true(rec.step == Step.CLEANUP)
    assert_true(rec.state == State.finished(Verdict.succeeded(False), Optional[String]()))
    assert_true(rec.progress.committed)


# Proves the force fixture is read as the spelling of every phase and verdict of the force record: its phases are those of
# `ForcePhase.all()` in order, its verdicts those of `ForceVerdict`. Catches a spelling of the journal that no release can read.
def test_the_force_fixture_loads() raises:
    var strings = parse(read_text("golden/force/strings.json"))
    var phases = strings.get("phases")
    var all = ForcePhase.all()
    assert_equal(phases.array_len(), len(all))
    for i in range(len(all)):
        assert_true(force_phase_from_value(phases.element_at(i)) == all[i])
    var verdicts = strings.get("verdicts")
    assert_equal(verdicts.array_len(), 4)
    assert_true(force_verdict_from_value(verdicts.element_at(0)) == ForceVerdict.succeeded())
    for i in range(1, 4):
        assert_true(force_verdict_from_value(verdicts.element_at(i)).kind == ForceVerdict.FAILED)


# Proves the directory of the kbf tag loads whole: each state fixture, the one without the defaulted `reason`, the one with
# members this release does not know and the compact one kbf's CI pinned are current records; the one of a newer schema is
# `Newer` and never changed; the README is there. Catches a record kbf wrote that this release cannot read.
def test_the_kbf_fixtures_load() raises:
    var names = list_names("golden/kbf-v0.0.64")
    assert_true("README.md" in names)
    var current: List[String] = [
        "pending", "running", "done", "finished", "reason-absent", "unknown-field", "kbf-ci-pinned"
    ]
    for i in range(len(current)):
        var rec = _loaded("golden/kbf-v0.0.64/" + current[i] + ".json", "kbf_" + String(i))
        assert_equal(rec.schema, UInt32(1), current[i])
    var pending = _loaded("golden/kbf-v0.0.64/pending.json", "kbf_pending")
    assert_true(_loaded("golden/kbf-v0.0.64/reason-absent.json", "kbf_reason") == pending)
    assert_true(_loaded("golden/kbf-v0.0.64/unknown-field.json", "kbf_unknown") == pending)
    assert_equal(_written(pending, "kbf_pending"), read_text("golden/kbf-v0.0.64/pending.json"))
    var dir = scratch(test_tmpdir(), "fixture_kbf_newer")
    var text = read_text("golden/kbf-v0.0.64/newer-schema.json")
    _put(join(dir, RECORD_FILE), text)
    assert_true(RecordStore(dir).load() == Loaded.newer(2))
    assert_equal(read_text(join(dir, RECORD_FILE)), text)
    var pinned = read_text("golden/kbf-v0.0.64/kbf-ci-pinned.json")
    assert_equal(record_to_json(record_from_json(pinned)), pinned)


# Proves the fixtures this file reads are every JSON file of the seven fixture directories: a file added to one of them is
# named by a test here (as a record written back, a record loaded, or a file of another kind) before the suite passes. Catches
# a fixture a release added that no test reads, which would leave its layout unchecked.
def test_every_json_fixture_of_every_directory_is_read_by_a_test() raises:
    var known: List[String] = [
        "golden/aborted/finished.json",
        "golden/activate-pending/record.json",
        "golden/awaiting-restart/record.json",
        "golden/awaiting-restart/bad-versions-later.json",
        "golden/before-order-try/finished.json",
        "golden/force/strings.json",
        "golden/hand-over/record.json",
        "golden/kbf-v0.0.64/pending.json",
        "golden/kbf-v0.0.64/running.json",
        "golden/kbf-v0.0.64/done.json",
        "golden/kbf-v0.0.64/finished.json",
        "golden/kbf-v0.0.64/reason-absent.json",
        "golden/kbf-v0.0.64/unknown-field.json",
        "golden/kbf-v0.0.64/kbf-ci-pinned.json",
        "golden/kbf-v0.0.64/newer-schema.json",
    ]
    var dirs: List[String] = [
        "aborted", "activate-pending", "awaiting-restart", "before-order-try", "force", "hand-over", "kbf-v0.0.64"
    ]
    var found = 0
    for d in range(len(dirs)):
        var names = list_names("golden/" + dirs[d])
        for i in range(len(names)):
            if names[i].endswith(".json"):
                found += 1
                assert_true(("golden/" + dirs[d] + "/" + names[i]) in known, names[i])
    assert_equal(found, len(known))


# Proves the record that waits for the restart of the updater loads in the shape it has with the member and in the older shape
# without it: it is `done` with the code 0 (so no older binary reports it `Succeeded`) and its wait is the one the fixture names
# for `1.5.0`; the same record without the member is written without it, loads with no wait, and is written back as it was.
# Catches a member that is written when it is not set, or a record of the older shape that does not load as it did.
def test_a_record_with_awaiting_restart_loads_in_the_old_reader_shape() raises:
    var rec = _loaded("golden/awaiting-restart/record.json", "old_shape")
    assert_equal(rec.state.kind, State.DONE)
    assert_equal(rec.state.code.value(), Int32(0))
    assert_equal(rec.target_version, "1.5.0")
    assert_true(rec.progress.awaiting_restart.value() == AwaitingRestart("1.5.0", False, None, None, None))
    rec.progress.awaiting_restart = None
    var older = _written(rec, "old_shape")
    assert_false("awaiting_restart" in older)
    var dir = scratch(test_tmpdir(), "fixture_old_shape_read")
    _put(join(dir, RECORD_FILE), older)
    var loaded = RecordStore(dir).load()
    assert_equal(loaded.kind, Loaded.CURRENT)
    var again = loaded.record.take()
    assert_false(Bool(again.progress.awaiting_restart))
    assert_equal(_written(again, "old_shape_again"), older)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
