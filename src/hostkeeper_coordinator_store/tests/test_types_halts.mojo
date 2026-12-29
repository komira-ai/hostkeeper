# =============================================================================
# test_types_halts.mojo -- the serde form and the matching of halts.rs: HaltOrigin, Halt, HaltAck and FailureAck.
# =============================================================================
#
# Ports the assertions of crates/hostkeeper-coordinator/src/ops_tests.rs (`the_file_reads_and_writes_every_field_of_the_schema`:
# a halt, a halt acknowledgement and a seen report with the `last_update` reports of FULL_HALTS read and write back as the
# file shows them; `an_unknown_key_anywhere_refuses_to_start`: a key a halt does not know is refused) and of
# `HaltAck::matches` (ops.rs: the same host and the very same report). The Rust tests that drive the halts through the
# coordinator (halt_absent_tests, halt_heal_*, halt_membership_tests, halt_race_tests, group_halt_*, ops_downgrade_tests,
# ops_commit_tests) test logic that is not ported and are not ported.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import UpdateResult

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.halts import FailureAck, Halt, HaltAck, HaltOrigin


def _report(target: String, phase: String) raises -> UpdateResult:
    """The `last_update` of a halt of `target` that failed in `phase`, reason `tainted`."""
    var text = String('{"target":"') + target + '","outcome":"failed","phase":"' + phase + '","reason":"tainted"}'
    return UpdateResult.from_json(parse_document(text))


def _halt_text(text: String) raises -> String:
    """What reading the halt `text` and writing it back says, or the refusal."""
    try:
        return write_text(Halt.from_json(parse_document(text)).to_json())
    except e:
        return String("refused: ") + String(e)


def _ack_text(text: String) raises -> String:
    try:
        return write_text(HaltAck.from_json(parse_document(text)).to_json())
    except e:
        return String("refused: ") + String(e)


def _failure_text(text: String) raises -> String:
    try:
        return write_text(FailureAck.from_json(parse_document(text)).to_json())
    except e:
        return String("refused: ") + String(e)


# Proves an origin is read by its snake case name (as a string or as a unit variant in an object), written the same
# way, only `hook` is the hook, and a name that is none of the three is refused with serde's words. Catches an origin
# that reads as another, or a name written in another case.
def test_an_origin_is_read_and_written_by_its_snake_case_name() raises:
    assert_equal(HaltOrigin.from_json(parse_document('"hook"')), HaltOrigin.HOOK)
    assert_equal(HaltOrigin.from_json(parse_document('"updater"')), HaltOrigin.UPDATER)
    assert_equal(HaltOrigin.from_json(parse_document('{"operator":null}')), HaltOrigin.OPERATOR)
    assert_equal(write_text(HaltOrigin.UPDATER.to_json()), '"updater"')
    assert_equal(HaltOrigin.OPERATOR.as_str(), "operator")
    assert_equal(HaltOrigin.HOOK.as_str(), "hook")
    assert_true(HaltOrigin.HOOK.is_hook())
    assert_false(HaltOrigin.UPDATER.is_hook())
    assert_false(HaltOrigin.OPERATOR.is_hook())
    assert_true(HaltOrigin.HOOK != HaltOrigin.OPERATOR)
    assert_equal(String(HaltOrigin.HOOK), "Hook")
    assert_equal(String(HaltOrigin.UPDATER), "Updater")
    assert_equal(String(HaltOrigin.OPERATOR), "Operator")
    var refused = False
    try:
        _ = HaltOrigin.from_json(parse_document('"Hook"'))
    except e:
        refused = True
        assert_equal(String(e), "unknown variant `Hook`, expected one of `hook`, `updater`, `operator`")
    assert_true(refused)


# Proves a halt of the ops file (the shape the release before reads: node_id, check, target) reads and writes back
# as it was, with no report and no origin key (the hook is the origin of a halt that says nothing). Catches an origin
# written for a hook halt, which the release before refuses (B8).
def test_a_halt_of_the_ops_file_reads_back_as_written_without_an_origin() raises:
    var text = '{"node_id":"n3","check":"tainted","target":"2.0"}'
    var halt = Halt.from_json(parse_document(text))
    assert_equal(halt.node_id, "n3")
    assert_equal(halt.check, "tainted")
    assert_equal(halt.target, Version.parse("2.0"))
    assert_false(Bool(halt.report))
    assert_equal(halt.origin, HaltOrigin.HOOK)
    assert_equal(write_text(halt.to_json()), text)


# Proves the report and the origin of a halt are read and written after `target`, a report whole (the
# `last_update` of FULL_HALTS) and an origin that is not the hook as its name. Catches a report dropped on a round trip
# (an acknowledgement then matches nothing) or an operator's halt read back as a hook's.
def test_a_halt_keeps_its_report_and_a_non_hook_origin() raises:
    var text = (
        '{"node_id":"n3","check":"tainted","target":"2.0","report":{"target":"2.0","outcome":"failed","phase":"halt",'
        '"reason":"tainted"},"origin":"operator"}'
    )
    var halt = Halt.from_json(parse_document(text))
    assert_equal(halt.origin, HaltOrigin.OPERATOR)
    assert_true(Bool(halt.report))
    assert_true(halt.report.value() == _report("2.0", "halt"))
    assert_equal(write_text(halt.to_json()), text)
    var made = Halt(String("n3"), String("tainted"), Version.parse("2.0"), Optional[UpdateResult](_report("2.0", "halt")), HaltOrigin.OPERATOR)
    assert_equal(made, halt)
    var other = halt.copy()
    other.origin = HaltOrigin.UPDATER
    assert_true(made != other)
    other = halt.copy()
    other.report = Optional[UpdateResult]()
    assert_true(made != other)
    other = halt.copy()
    other.check = String("health")
    assert_true(made != other)
    assert_true(String(made).startswith("Halt { node_id: \"n3\""))


# Proves a halt whose report or origin is `null` reads as the default of an `Option` field (the report), and refuses as
# serde does the origin, which is no `Option`. Catches a `null` origin that reads as the hook.
def test_a_null_report_is_none_and_a_null_origin_is_refused() raises:
    assert_equal(
        _halt_text('{"node_id":"n","check":"c","target":"1.0","report":null}'),
        '{"node_id":"n","check":"c","target":"1.0"}',
    )
    assert_equal(
        _halt_text('{"node_id":"n","check":"c","target":"1.0","origin":null}'),
        "refused: invalid type: null, expected a string",
    )


# Proves a halt is read as strictly as the Rust `deny_unknown_fields` struct: an unknown key (ops_tests
# `an_unknown_key_anywhere_refuses_to_start`: `at`), a missing field, a target that is no version, a report that is no
# update result, and a field named twice when the text is read itself, are refused with serde's words; the array form
# is the fields in order. Catches a reader that skips a key it does not know, which could ignore a halt.
def test_a_halt_is_read_strictly() raises:
    assert_equal(
        _halt_text('{"node_id":"n","check":"c","target":"1.0","at":1}'),
        "refused: unknown field `at`, expected one of `node_id`, `check`, `target`, `report`, `origin`",
    )
    assert_equal(_halt_text('{"check":"c","target":"1.0"}'), "refused: missing field `node_id`")
    assert_equal(_halt_text('{"node_id":"n","target":"1.0"}'), "refused: missing field `check`")
    assert_equal(_halt_text('{"node_id":"n","check":"c"}'), "refused: missing field `target`")
    assert_equal(_halt_text('{"node_id":1,"check":"c","target":"1.0"}'), "refused: invalid type: integer `1`, expected a string")
    assert_true(_halt_text('{"node_id":"n","check":"c","target":"x"}').startswith("refused: "))
    assert_true(_halt_text('{"node_id":"n","check":"c","target":"1.0","report":5}').startswith("refused: "))
    assert_equal(
        _halt_text('{"node_id":"n","node_id":"m","check":"c","target":"1.0"}'),
        "refused: duplicate field `node_id`",
    )
    assert_equal(
        write_text(Halt.from_json(parse_document('{"node_id":"n","node_id":"m","check":"c","target":"1.0"}'), False).to_json()),
        '{"node_id":"m","check":"c","target":"1.0"}',
    )
    assert_equal(_halt_text('["n","c","1.0"]'), '{"node_id":"n","check":"c","target":"1.0"}')
    assert_equal(_halt_text("true"), "refused: invalid type: boolean `true`, expected struct Halt")


# Proves an acknowledgement matches the very same `last_update` of the same host, and nothing else: not another
# host, not another report of the same target, not a report when it holds none. Catches an acknowledgement that hides
# a different report of a host that halted again.
def test_an_acknowledgement_matches_the_same_host_and_the_whole_report() raises:
    var ack = HaltAck(String("n4"), Version.parse("1.5"), Optional[UpdateResult](_report("1.5", "halt")))
    assert_true(ack.matches("n4", _report("1.5", "halt")))
    assert_false(ack.matches("n5", _report("1.5", "halt")))
    assert_false(ack.matches("n4", _report("1.5", "after_commit")))
    assert_false(ack.matches("n4", _report("1.6", "halt")))
    var bare = HaltAck(String("n4"), Version.parse("1.5"), Optional[UpdateResult]())
    assert_false(bare.matches("n4", _report("1.5", "halt")))


# Proves a halt's acknowledgement (what an operator's clear writes) has the halt's host, target and report. Catches a
# clear that acknowledges another report than the one it cleared.
def test_the_acknowledgement_of_a_halt_keeps_its_host_target_and_report() raises:
    var halt = Halt(
        String("n3"), String("tainted"), Version.parse("2.0"), Optional[UpdateResult](_report("2.0", "halt")), HaltOrigin.OPERATOR
    )
    var ack = HaltAck.of_halt(halt)
    assert_equal(ack.node_id, "n3")
    assert_equal(ack.target, Version.parse("2.0"))
    assert_true(ack.report.value() == _report("2.0", "halt"))
    assert_true(ack.matches("n3", _report("2.0", "halt")))


# Proves an acknowledgement reads and writes `node_id`, `target` and the report only when it has one (the shape of
# ops_tests FULL: n4 at 1.5, and of FULL_HALTS with the report), refuses a key it does not know, and is equal
# field by field. Catches a report written as `null` (the release before refuses it) or a key skipped.
def test_an_acknowledgement_reads_and_writes_its_fields() raises:
    assert_equal(_ack_text('{"node_id":"n4","target":"1.5"}'), '{"node_id":"n4","target":"1.5"}')
    var with_report = (
        '{"node_id":"n4","target":"1.5","report":{"target":"1.5","outcome":"failed","phase":"halt","reason":"tainted"}}'
    )
    assert_equal(_ack_text(with_report), with_report)
    assert_equal(_ack_text('{"node_id":"n4","target":"1.5","report":null}'), '{"node_id":"n4","target":"1.5"}')
    assert_equal(
        _ack_text('{"node_id":"n4","target":"1.5","extra":1}'),
        "refused: unknown field `extra`, expected one of `node_id`, `target`, `report`",
    )
    assert_equal(_ack_text('{"node_id":"n4"}'), "refused: missing field `target`")
    assert_equal(_ack_text('{"target":"1.5"}'), "refused: missing field `node_id`")
    var a = HaltAck.from_json(parse_document(with_report))
    var b = HaltAck.from_json(parse_document(with_report))
    assert_equal(a, b)
    b.node_id = String("n5")
    assert_true(a != b)
    b = a.copy()
    b.target = Version.parse("1.6")
    assert_true(a != b)
    b = a.copy()
    b.report = Optional[UpdateResult]()
    assert_true(a != b)
    assert_true(String(a).startswith("HaltAck { node_id: \"n4\""))


# Proves a failure acknowledgement is a host and the whole report, both required, with unknown keys refused. Catches a
# failure acknowledgement that hides a different report of the same host.
def test_a_failure_acknowledgement_is_a_host_and_its_whole_report() raises:
    var text = '{"node_id":"n7","report":{"target":"2.0","outcome":"failed","phase":"halt","reason":"tainted"}}'
    assert_equal(_failure_text(text), text)
    assert_equal(_failure_text('{"node_id":"n7"}'), "refused: missing field `report`")
    assert_equal(_failure_text('{"report":{"target":"2.0","outcome":"failed"}}'), "refused: missing field `node_id`")
    assert_equal(
        _failure_text('{"node_id":"n7","report":{"target":"2.0","outcome":"failed"},"by":"x"}'),
        "refused: unknown field `by`, expected `node_id` or `report`",
    )
    assert_true(_failure_text('{"node_id":"n7","report":"x"}').startswith("refused: "))
    var a = FailureAck.from_json(parse_document(text))
    var b = FailureAck(String("n7"), _report("2.0", "halt"))
    assert_equal(a, b)
    var c = FailureAck(String("n7"), _report("2.0", "after_commit"))
    assert_true(a != c)
    var d = FailureAck(String("n8"), _report("2.0", "halt"))
    assert_true(a != d)
    assert_true(String(a).startswith("FailureAck { node_id: \"n7\""))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
