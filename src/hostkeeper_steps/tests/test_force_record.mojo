# =============================================================================
# test_force_record.mojo -- the `forced` flag and the `force` journal: additive
# fields of step record schema 1. The port of crates/hostkeeper-steps/tests/
# force_record.rs.
# =============================================================================
#
# Ported: both tests of force_record.rs. The files are read from
# `golden/before-order-try/finished.json` (staged from
# //crates/hostkeeper-steps:tests/fixtures/before-order-try) and
# `golden/force/strings.json` (from //crates/hostkeeper-steps:tests/fixtures/force).
#
# Changes from the Rust: the reader of the earlier fields (`EarlierRecord`, a serde
# struct that does not declare `forced` and `force`) is the same members read one by one
# with the readers of `_json`, and the states and progress of `record_json`; a golden
# list is compared as the compact text of its parsed value. New in the Mojo port:
# the tests of the journal's own JSON (with and without its optional members, and what
# serde refuses), of the order of the phases and of the debug text of the types.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_steps._json import parse, req_object, req_string, req_u32, req_u64
from hostkeeper_steps._sys import join, read_text
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.force import ForceFailure, ForcePhase, ForceRecord, ForceVerdict
from hostkeeper_steps.record import RECORD_FILE, Loaded, Record
from hostkeeper_steps.record_json import (
    force_failure_from_value,
    force_phase_from_value,
    force_phase_to_value,
    force_record_from_value,
    force_record_to_value,
    force_verdict_from_value,
    force_verdict_to_value,
    hook_sel_from_value,
    progress_from_value,
    state_from_value,
    step_from_value,
)
from hostkeeper_steps.record_store import RecordStore


def _repeat(pair: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += pair
    return out^


def _journal(verdict: Optional[ForceVerdict]) -> ForceRecord:
    return ForceRecord(
        "2.0.0",
        _repeat("ab", 32),
        Optional[String]("1.0.0"),
        ForcePhase.VERDICTED,
        4,
        3,
        Optional[String]("force-1"),
        verdict.copy(),
    )


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _load(dir: String) raises -> Record:
    var loaded = RecordStore(dir).load()
    assert_equal(loaded.kind, Loaded.CURRENT)
    return loaded.record.take()


def _verdicts() -> List[ForceVerdict]:
    var out = List[ForceVerdict]()
    out.append(ForceVerdict.succeeded())
    out.append(ForceVerdict.failed(ForceFailure.LINK_FAILED))
    out.append(ForceVerdict.failed(ForceFailure.DAEMON_RELOAD_FAILED))
    out.append(ForceVerdict.failed(ForceFailure.START_FAILED))
    return out^


def _earlier_reads(text: String) raises -> String:
    """What a daemon of the release before `forced` and `force` reads of `text`: the members it knows, each as it reads them
    (it declares no `forced` and no `force`). Gives the `target_version`."""
    var value = parse(text)
    _ = req_u32(value, "schema")
    _ = req_string(value, "service")
    _ = req_string(value, "artifact_digest")
    _ = req_string(value, "tarball_digest")
    _ = req_u64(value, "generation")
    _ = req_string(value, "params")
    _ = step_from_value(value.get("step"))
    _ = req_u32(value, "attempt")
    _ = state_from_value(req_object(value, "state", "internally tagged enum State"))
    _ = hook_sel_from_value(value.get("hook"))
    _ = progress_from_value(req_object(value, "progress", "struct Progress"))
    return req_string(value, "target_version")


# Proves `forced` and `force` are additive to schema 1: a record written before they existed loads with neither and is written
# back without them; a record with both round-trips; the reader of the earlier members reads it; and every phase and verdict is
# spelt as the golden file has it, and read back from it. Catches `forced` or `force` made required, written when unset, or
# renamed on disk, and a reader of the earlier members that refuses a record with them.
def test_a_force_record_is_additive_to_schema_1() raises:
    var dir = scratch(test_tmpdir(), "force_record")
    _put(join(dir, RECORD_FILE), read_text("golden/before-order-try/finished.json"))
    var earlier = _load(dir)
    assert_false(earlier.forced)
    assert_false(Bool(earlier.force))
    var store = RecordStore(dir)
    store.save(earlier)
    var written = parse(read_text(join(dir, RECORD_FILE)))
    assert_false(written.has("forced") or written.has("force"))

    var rec = earlier.copy()
    rec.forced = True
    rec.force = Optional[ForceRecord](_journal(Optional[ForceVerdict](ForceVerdict.failed(ForceFailure.START_FAILED))))
    store.save(rec)
    assert_true(_load(dir) == rec)
    var text = read_text(join(dir, RECORD_FILE))
    assert_equal(_earlier_reads(text), earlier.target_version)
    var saved = parse(text)
    assert_true(saved.get("forced").as_bool())
    assert_true(saved.has("force"))

    var strings = parse(read_text("golden/force/strings.json"))
    var phases = JsonValue.empty_array()
    for phase in ForcePhase.all():
        phases.push(force_phase_to_value(phase))
        assert_true(force_phase_from_value(parse(force_phase_to_value(phase).serialize())) == phase)
    assert_equal(phases.serialize(), strings.get("phases").serialize())
    var verdicts = _verdicts()
    var written_verdicts = JsonValue.empty_array()
    for i in range(len(verdicts)):
        written_verdicts.push(force_verdict_to_value(verdicts[i]))
    var golden = strings.get("verdicts")
    assert_equal(written_verdicts.serialize(), golden.serialize())
    assert_equal(golden.array_len(), len(verdicts))
    for i in range(len(verdicts)):
        var element = golden.element_at(i)
        assert_true(force_verdict_from_value(element) == verdicts[i], String(verdicts[i]))
        if verdicts[i].kind == ForceVerdict.FAILED:
            assert_equal(element.get("reason").as_string(), verdicts[i].reason.token())


# Proves a force moves `current` unless it began on its target: from another version or from none it does, from its own target
# it does not. Catches a prune after a force that did not move `current`, or none after one that did.
def test_a_force_moves_current_unless_it_began_on_its_target() raises:
    var force = _journal(None)
    assert_true(force.moves_current())
    force.from_version = None
    assert_true(force.moves_current())
    force.from_version = Optional[String]("2.0.0")
    assert_false(force.moves_current())


# Proves the journal is written in the order of its fields, `order_id` only when set and `verdict` null until the force has
# ended, and read back to the same journal. Catches a journal that loses a member, or writes one the earlier records lack.
def test_the_journal_is_written_in_field_order_and_read_back() raises:
    var full = _journal(Optional[ForceVerdict](ForceVerdict.failed(ForceFailure.DAEMON_RELOAD_FAILED)))
    var json = force_record_to_value(full).serialize()
    assert_equal(
        json,
        '{"target_version":"2.0.0","target_digest":"'
        + _repeat("ab", 32)
        + '","from_version":"1.0.0","phase":"verdicted","order_try":4,"halt_generation":3,"order_id":"force-1",'
        + '"verdict":{"verdict":"failed","reason":"daemon_reload_failed"}}',
    )
    assert_true(force_record_from_value(parse(json)) == full)
    var unended = _journal(None)
    unended.order_id = None
    unended.from_version = None
    unended.phase = ForcePhase.STARTED
    var open_json = force_record_to_value(unended).serialize()
    assert_equal(
        open_json,
        '{"target_version":"2.0.0","target_digest":"'
        + _repeat("ab", 32)
        + '","from_version":null,"phase":"started","order_try":4,"halt_generation":3,"verdict":null}',
    )
    assert_true(force_record_from_value(parse(open_json)) == unended)
    assert_false(unended == full)
    var ended = _journal(Optional[ForceVerdict](ForceVerdict.succeeded()))
    assert_false(ended == _journal(None))
    assert_true(ended == ended.copy())
    assert_false(full == ended)


# Proves what a derive refuses the reader refuses: an unknown phase, an unknown failure, a verdict with no tag or an unknown
# one, a member that is required and absent, and one of the wrong type; an unknown member is ignored. Catches a journal read
# too leniently, which would act on a force that did not happen.
def test_the_reader_refuses_what_serde_refuses_and_ignores_what_it_ignores() raises:
    var base = (
        '{"target_version":"2.0.0","target_digest":"d","from_version":null,"phase":"started","order_try":4,'
        + '"halt_generation":3,"verdict":null'
    )
    assert_true(force_record_from_value(parse(base + ',"a_later_member":1}')).phase == ForcePhase.STARTED)
    var bad: List[String] = [
        base.replace('"phase":"started"', '"phase":"stopped"') + "}",
        base.replace('"phase":"started"', '"phase":3') + "}",
        base.replace('"verdict":null', '"verdict":{"verdict":"failed","reason":"power_cut"}') + "}",
        base.replace('"verdict":null', '"verdict":{"verdict":"failed"}') + "}",
        base.replace('"verdict":null', '"verdict":{"reason":"link_failed"}') + "}",
        base.replace('"verdict":null', '"verdict":{"verdict":"maybe"}') + "}",
        base.replace('"verdict":null', '"verdict":"succeeded"') + "}",
        base.replace('"order_try":4,', "") + "}",
        base.replace('"order_try":4', '"order_try":-1') + "}",
        base.replace('"target_digest":"d",', "") + "}",
    ]
    for i in range(len(bad)):
        var refused = False
        try:
            _ = force_record_from_value(parse(bad[i]))
        except e:
            refused = True
        assert_true(refused, bad[i])
    var message = String()
    try:
        _ = force_phase_from_value(parse('"stopped"'))
    except e:
        message = String(e)
    assert_equal(
        message,
        "unknown variant `stopped`, expected one of `started`, `units_stopped`, `unlinked`, `switched`, `linked`,"
        " `reloaded`, `units_started`, `verdicted`",
    )
    try:
        _ = force_failure_from_value(parse('"power_cut"'))
    except e:
        message = String(e)
    assert_equal(
        message,
        "unknown variant `power_cut`, expected one of `link_failed`, `daemon_reload_failed`, `start_failed`",
    )


# Proves the phases are ordered as a force passes them, and every one has its own order, spelling and debug text. Catches a
# phase out of order: the force executor compares them to decide what is left to do.
def test_the_phases_are_ordered_as_a_force_passes_them() raises:
    var all = ForcePhase.all()
    assert_equal(len(all), 8)
    for i in range(len(all)):
        for j in range(len(all)):
            assert_equal(all[i] < all[j], i < j)
            assert_equal(all[i] <= all[j], i <= j)
            assert_equal(all[i] > all[j], i > j)
            assert_equal(all[i] >= all[j], i >= j)
            assert_equal(all[i] == all[j], i == j)
            assert_equal(all[i] != all[j], i != j)
    var debug: List[String] = [
        "Started",
        "UnitsStopped",
        "Unlinked",
        "Switched",
        "Linked",
        "Reloaded",
        "UnitsStarted",
        "Verdicted",
    ]
    for i in range(len(all)):
        assert_equal(String(all[i]), debug[i])
    assert_equal(String(ForceFailure.LINK_FAILED), "LinkFailed")
    assert_equal(String(ForceFailure.DAEMON_RELOAD_FAILED), "DaemonReloadFailed")
    assert_equal(String(ForceFailure.START_FAILED), "StartFailed")
    assert_equal(ForceFailure.LINK_FAILED.token(), "link_failed")
    assert_equal(ForceFailure.DAEMON_RELOAD_FAILED.token(), "daemon_reload_failed")
    assert_equal(ForceFailure.START_FAILED.token(), "start_failed")
    assert_true(ForceFailure.LINK_FAILED != ForceFailure.START_FAILED)
    assert_equal(String(ForceVerdict.succeeded()), "Succeeded")
    assert_equal(String(ForceVerdict.failed(ForceFailure.START_FAILED)), "Failed { reason: StartFailed }")
    assert_true(ForceVerdict.succeeded() != ForceVerdict.failed(ForceFailure.LINK_FAILED))
    assert_true(ForceVerdict.failed(ForceFailure.LINK_FAILED) != ForceVerdict.failed(ForceFailure.START_FAILED))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
