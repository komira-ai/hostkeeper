# =============================================================================
# test_types_rollouts.mojo -- the serde form of rollouts.rs: Rollout and Pause.
# =============================================================================
#
# Ports `a_default_position_is_empty_and_written_as_nothing` of crates/hostkeeper-coordinator/src/rollouts_state_tests.rs
# (a default position is empty, is written as `{}` and reads back from `{}`; each field alone makes it non-empty and
# round trips; the full position is written in field order with the done hosts in node-id order), with the same assertions.
# Not ported, because they test logic that is not ported: `a_position_counts_only_for_its_own_version` (`entered_for`
# over a plan), and the rest of rollouts_state_tests.rs, rollouts_calls_tests.rs, rollouts_refusal_tests.rs,
# rollouts_restart_tests.rs and stuck_rollouts_tests.rs (the advance, pause and resume calls).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.ordered import OrderedSet
from hostkeeper_coordinator_store.rollouts import Pause, Rollout


def _refusal(text: String) raises -> String:
    try:
        _ = Rollout.from_json(parse_document(text))
    except e:
        return String(e)
    return String("read")


def _pause_refusal(text: String) raises -> String:
    try:
        _ = Pause.from_json(parse_document(text))
    except e:
        return String(e)
    return String("read")


def _version(text: String) raises -> Version:
    return Version.parse(text)


def _mid_plan() raises -> Rollout:
    return Rollout(Optional[Version](_version("2.0")), 3, OrderedSet(), Optional[Pause]())


# Proves a position that holds nothing writes `{}`, is empty, and reads back from `{}`; a position holding any one field
# is not empty and round trips; the full position is written with the done hosts in node-id order. Catches a default
# position that is written, or a field that stops being left out when it holds nothing.
def test_a_default_position_is_empty_and_written_as_nothing() raises:
    var empty = Rollout()
    assert_true(empty.is_empty())
    assert_equal(write_text(empty.to_json()), "{}")
    assert_equal(Rollout.from_json(parse_document("{}")), empty)

    var each = List[Rollout]()
    var one = Rollout()
    one.version = Optional[Version](_version("2.0"))
    each.append(one^)
    var two = Rollout()
    two.entered = 1
    each.append(two^)
    var three = Rollout()
    _ = three.done.insert("d1")
    each.append(three^)
    var four = Rollout()
    four.paused = Optional[Pause](Pause("op", "why"))
    each.append(four^)
    for i in range(len(each)):
        assert_false(each[i].is_empty())
        assert_equal(Rollout.from_json(parse_document(write_text(each[i].to_json()))), each[i])

    var full = _mid_plan()
    _ = full.done.insert("d2")
    _ = full.done.insert("d1")
    assert_equal(write_text(full.to_json()), '{"version":"2.0","entered":3,"done":["d1","d2"]}')


# Proves a paused position is written with its pause last and reads back, and its text names what it holds. Catches a
# pause dropped from the write, or a key order that moves it.
def test_a_paused_position_round_trips() raises:
    var rollout = _mid_plan()
    rollout.paused = Optional[Pause](Pause("ci-ops", "canary red"))
    var text = write_text(rollout.to_json())
    assert_equal(text, '{"version":"2.0","entered":3,"paused":{"by":"ci-ops","reason":"canary red"}}')
    assert_equal(Rollout.from_json(parse_document(text)), rollout)
    assert_equal(
        String(rollout),
        'Rollout { entered: 3, done: 0, version: 2.0, paused: Pause { by: "ci-ops", reason: "canary red" } }',
    )
    assert_equal(String(Rollout()), "Rollout { entered: 0, done: 0 }")
    assert_true(rollout != _mid_plan())


# Proves a null version or pause is none, a repeated host is one member, and an unknown member is skipped (the position
# has no `deny_unknown_fields`). Catches a null refused where serde reads an Option, or an unknown key refused.
def test_a_position_reads_nulls_as_none_and_skips_unknown_members() raises:
    var read = Rollout.from_json(parse_document('{"version":null,"paused":null,"done":["a","a"],"extra":1}'))
    assert_false(Bool(read.version))
    assert_false(Bool(read.paused))
    assert_equal(len(read.done), 1)


# Proves the refusals have serde's words: a number too large for the u32, a version that is no string, `done` that is no
# list, a pause missing a field, a field named twice. Catches a lenient read.
def test_a_position_that_is_not_one_is_refused() raises:
    assert_equal(_refusal('{"entered":4294967296}'), "invalid value: integer `4294967296`, expected u32")
    assert_equal(_refusal('{"entered":null}'), "invalid type: null, expected u32")
    assert_equal(_refusal('{"version":3}'), "invalid type: integer `3`, expected a string")
    assert_equal(_refusal('{"done":"d1"}'), 'invalid type: string "d1", expected a sequence')
    assert_equal(_refusal('{"paused":{"by":"op"}}'), "missing field `reason`")
    assert_equal(_refusal('{"entered":1,"entered":2}'), "duplicate field `entered`")
    assert_equal(_refusal('[null,2,["a"],{"by":"b","reason":"r"}]'), "read")
    assert_equal(_refusal("5"), "invalid type: integer `5`, expected struct Rollout")
    assert_equal(_pause_refusal('{"by":"b","reason":"r"}'), "read")
    assert_equal(_pause_refusal('{"reason":"r"}'), "missing field `by`")
    assert_equal(String(Pause("a", "b")), 'Pause { by: "a", reason: "b" }')
    assert_true(Pause("a", "b") != Pause("a", "c"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
