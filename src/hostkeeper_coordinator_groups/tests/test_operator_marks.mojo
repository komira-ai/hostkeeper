# =============================================================================
# test_operator_marks.mojo -- `Releases.MarkBad` and `Releases.UnmarkBad`: the mark and its inverse, audited under the operator,
# with the failure reports of the version acknowledged in the same write, and each refusal leaving the operations state as it was.
# =============================================================================
#
# Ports the four tests of crates/hostkeeper-coordinator/src/unmark_tests.rs (the undoing, the acknowledgements, the refusals and
# the store failure) and, of the tests of the mark, the audit entry and `already_bad`. `unmark_bad_undoes_mark_bad_and_is_audited`
# is ported in part; not ported of it: its decisions of the host (the reply of a heartbeat before and after the mark, which is the
# fleet's decision, tested with the fleet) and its comparison of the file on disk (the files backend is the store's).
# Differences: the audit is read from the store's log, and the refused caller is the kind it names.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import MarkBadRequest, ReleasesRefusal, UnmarkBadRequest
from hostkeeper_wire import Class, Outcome, Phase, ServiceBeat, UpdateResult, Version

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.testing import runs, web_db_services

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_store.halts import FailureAck
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, mark_bad, unmark_bad
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import NONE, World

comptime _R = ReleasesRefusal
comptime WEB = "web"


def _world() raises -> World:
    var world = World()
    world.rig.c.core.services = web_db_services()
    return world^


def _report(target: String, phase: Phase, class_: Optional[Class]) raises -> UpdateResult:
    var report = UpdateResult(Version.parse(target), Outcome.FAILED)
    report.phase = Optional[Phase](phase)
    report.class_ = class_.copy()
    return report^


def _failed(target: String, phase: Phase, class_: Optional[Class]) raises -> List[ServiceBeat]:
    var one = runs(WEB, "1.0")
    one.last_update = Optional[UpdateResult](_report(target, phase, class_))
    var out = List[ServiceBeat]()
    out.append(one^)
    return out^


def _mark_of(service: String, version: String) -> MarkBadRequest:
    return MarkBadRequest(service.copy(), version.copy(), "crashes on start")


def _unmark_of(service: String, version: String) -> UnmarkBadRequest:
    return UnmarkBadRequest(service.copy(), version.copy(), "the crash was the disk")


def _marked(mut world: World, who: Caller, request: MarkBadRequest) -> Int:
    try:
        _ = mark_bad(world.rig.c, world.seams, who, request)
    except refused:
        return refused.number
    return NONE


def _unmarked(mut world: World, who: Caller, request: UnmarkBadRequest) -> Int:
    try:
        _ = unmark_bad(world.rig.c, world.seams, who, request)
    except refused:
        return refused.number
    return NONE


def _actions(world: World) raises -> List[String]:
    var out = List[String]()
    var log = world.audit()
    for i in range(len(log)):
        out.append(log[i].action.copy())
    return out^


# Proves: `MarkBad` marks the version bad and answers the audit entry `mark_bad` about the service, under the operator, with the
# reason `<version>: <reason>`; a second mark of the same version is `already_bad` and changes nothing; the mark is the state's.
# Catches: a mark that is not audited, or one made twice.
def test_mark_bad_marks_the_version_and_is_audited() raises:
    var world = _world()
    var done = mark_bad(world.rig.c, world.seams, caller(), _mark_of(WEB, "2.0"))
    var entry = done.entry.value().copy()
    assert_equal(entry.action, "mark_bad")
    assert_equal(entry.service.value(), WEB)
    assert_equal(entry.reason.value(), "2.0: crashes on start")
    assert_equal(entry.by_name.value(), "operator")
    assert_equal(len(world.rig.c.core.ops.marks(WEB).bad), 1)
    var marked = world.state()
    assert_equal(_marked(world, caller(), _mark_of(WEB, "2.0")), _R.RELEASES_REFUSAL_ALREADY_BAD)
    assert_true(world.state().same(marked))
    assert_equal(len(world.rig.c.core.ops.marks(WEB).bad), 1)


# Proves: `MarkBad` is refused with the value of its cause and changes nothing: no token `unauthorized`, CI's token `forbidden`, a
# service the coordinator does not manage `unknown_service`, a version that is no version, or a blank reason, `invalid_request`; a
# store that fails `store_failed` and one whose audit line cannot be kept `audit_unavailable`.
# Catches: a refusal that marks the version all the same.
def test_mark_bad_refuses_with_the_value_of_its_cause_and_changes_nothing() raises:
    var world = _world()
    var before = world.state()
    var blank = _mark_of(WEB, "2.0")
    blank.reason = "   "
    assert_equal(_marked(world, Caller.anonymous(), _mark_of(WEB, "2.0")), _R.RELEASES_REFUSAL_UNAUTHORIZED)
    assert_equal(_marked(world, Caller.ci(), _mark_of(WEB, "2.0")), _R.RELEASES_REFUSAL_FORBIDDEN)
    assert_equal(_marked(world, caller(), _mark_of("nope", "2.0")), _R.RELEASES_REFUSAL_UNKNOWN_SERVICE)
    assert_equal(_marked(world, caller(), _mark_of(WEB, "not a version")), _R.RELEASES_REFUSAL_INVALID_REQUEST)
    assert_equal(_marked(world, caller(), blank), _R.RELEASES_REFUSAL_INVALID_REQUEST)
    world.rig.fake.refuse(store_failure())
    assert_equal(_marked(world, caller(), _mark_of(WEB, "2.0")), _R.RELEASES_REFUSAL_STORE_FAILED)
    world.rig.fake.heal()
    world.rig.fake.refuse(audit_failure())
    assert_equal(_marked(world, caller(), _mark_of(WEB, "2.0")), _R.RELEASES_REFUSAL_AUDIT_UNAVAILABLE)
    world.rig.fake.heal()
    assert_true(world.state().same(before))
    assert_equal(len(_actions(world)), 0)


# Proves: `UnmarkBad` of a version that was marked answers the audit entry `unmark_bad` and leaves the service's marks as they were
# before the mark; the two entries are the last two of the audit.
# Catches: an unmark that leaves a trace of the mark.
def test_unmark_bad_undoes_mark_bad_and_is_audited() raises:
    var world = _world()
    var before = world.rig.c.core.ops.marks(WEB)
    _ = mark_bad(world.rig.c, world.seams, caller(), _mark_of(WEB, "2.0"))
    var done = unmark_bad(world.rig.c, world.seams, caller(), _unmark_of(WEB, "2.0"))
    assert_true(world.rig.c.core.ops.marks(WEB) == before)
    var entry = done.entry.value().copy()
    assert_equal(entry.action, "unmark_bad")
    assert_equal(entry.service.value(), WEB)
    assert_false(Bool(entry.node_id))
    assert_equal(entry.reason.value(), "2.0: the crash was the disk")
    assert_equal(entry.by_name.value(), "operator")
    var actions = _actions(world)
    assert_equal(actions[len(actions) - 2], "mark_bad")
    assert_equal(actions[len(actions) - 1], "unmark_bad")


# Proves: `UnmarkBad` acknowledges, in the same write, the failure reports of the version the fleet holds that are the release's
# fault (a failure after the commit or at the release gate, the hook not blaming the environment), replacing a host's older
# acknowledgement and leaving the other reports unacknowledged, and lifts the mark and its force mark but not another version's.
# Catches: an unmark that lets the same reports raise a halt again, or one that acknowledges an environment's failure.
def test_unmark_bad_acks_the_release_failures_of_the_version_and_lifts_a_force_mark() raises:
    var world = _world()
    _ = world.told_beats("d1", _failed("2.0", Phase.AFTER_COMMIT, Optional[Class](Class.RELEASE)), "daemon")
    _ = world.told_beats("d2", _failed("2.0", Phase.GATE_RELEASE, Optional[Class]()), "daemon")
    _ = world.told_beats("d3", _failed("2.0", Phase.AFTER_COMMIT, Optional[Class](Class.ENVIRONMENT)), "daemon")
    _ = world.told_beats("d4", _failed("2.0", Phase.BEFORE_COMMIT, Optional[Class]()), "daemon")
    _ = world.told_beats("d5", _failed("3.0", Phase.AFTER_COMMIT, Optional[Class]()), "daemon")
    var plain = List[ServiceBeat]()
    plain.append(runs(WEB, "1.0"))
    _ = world.told_beats("d6", plain^, "daemon")
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    var marks = ServiceOps()
    marks.bad.append(Version.parse("2.0"))
    marks.bad.append(Version.parse("3.0"))
    marks.bad_by_force.append(Version.parse("2.0"))
    marks.bad_by_force.append(Version.parse("3.0"))
    marks.failure_acked.append(FailureAck("d1", _report("1.5", Phase.AFTER_COMMIT, Optional[Class]())))
    _ = open.state.services.insert(WEB, marks^)
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("operator", "seed"))
    _ = unmark_bad(world.rig.c, world.seams, caller(), _unmark_of(WEB, "2.0"))
    var kept = world.rig.c.core.ops.marks(WEB)
    assert_equal(len(kept.bad), 1)
    assert_equal(kept.bad[0].as_str(), "3.0")
    assert_equal(len(kept.bad_by_force), 1)
    assert_equal(kept.bad_by_force[0].as_str(), "3.0")
    assert_equal(len(kept.failure_acked), 2)
    assert_equal(kept.failure_acked[0].node_id, "d1")
    assert_true(kept.failure_acked[0].report == _report("2.0", Phase.AFTER_COMMIT, Optional[Class](Class.RELEASE)))
    assert_equal(kept.failure_acked[1].node_id, "d2")
    assert_true(kept.failure_acked[1].report == _report("2.0", Phase.GATE_RELEASE, Optional[Class]()))


# Proves: `UnmarkBad` is refused with the value of its cause and changes nothing: no token `unauthorized`, CI's token `forbidden`,
# a service the coordinator does not manage `unknown_service`, a version that is no version or a blank reason `invalid_request`, a
# version that is not marked `not_marked_bad`, also for a second unmark.
# Catches: a refusal that changes the marks or writes an audit line.
def test_unmark_bad_refuses_with_the_value_of_its_cause_and_changes_nothing() raises:
    var world = _world()
    _ = mark_bad(world.rig.c, world.seams, caller(), _mark_of(WEB, "2.0"))
    var marked = world.state()
    var audited = len(world.audit())
    var blank = _unmark_of(WEB, "2.0")
    blank.reason = "   "
    assert_equal(_unmarked(world, Caller.anonymous(), _unmark_of(WEB, "2.0")), _R.RELEASES_REFUSAL_UNAUTHORIZED)
    assert_equal(_unmarked(world, Caller.ci(), _unmark_of(WEB, "2.0")), _R.RELEASES_REFUSAL_FORBIDDEN)
    assert_equal(_unmarked(world, caller(), _unmark_of("nope", "2.0")), _R.RELEASES_REFUSAL_UNKNOWN_SERVICE)
    assert_equal(_unmarked(world, caller(), _unmark_of(WEB, "not a version")), _R.RELEASES_REFUSAL_INVALID_REQUEST)
    assert_equal(_unmarked(world, caller(), blank), _R.RELEASES_REFUSAL_INVALID_REQUEST)
    assert_equal(_unmarked(world, caller(), _unmark_of(WEB, "2.1")), _R.RELEASES_REFUSAL_NOT_MARKED_BAD)
    assert_true(world.state().same(marked))
    assert_equal(len(world.audit()), audited)
    _ = unmark_bad(world.rig.c, world.seams, caller(), _unmark_of(WEB, "2.0"))
    var unmarked = world.state()
    assert_equal(_unmarked(world, caller(), _unmark_of(WEB, "2.0")), _R.RELEASES_REFUSAL_NOT_MARKED_BAD)
    assert_true(world.state().same(unmarked))


# Proves: an `UnmarkBad` whose write fails is `store_failed` (`audit_unavailable` when only its audit line cannot be kept) and keeps
# the mark.
# Catches: a mark lifted in memory that the store still holds.
def test_unmark_bad_whose_write_fails_is_store_failed_and_keeps_the_mark() raises:
    var world = _world()
    _ = mark_bad(world.rig.c, world.seams, caller(), _mark_of(WEB, "2.0"))
    world.rig.fake.refuse(store_failure())
    assert_equal(_unmarked(world, caller(), _unmark_of(WEB, "2.0")), _R.RELEASES_REFUSAL_STORE_FAILED)
    world.rig.fake.heal()
    world.rig.fake.refuse(audit_failure())
    assert_equal(_unmarked(world, caller(), _unmark_of(WEB, "2.0")), _R.RELEASES_REFUSAL_AUDIT_UNAVAILABLE)
    world.rig.fake.heal()
    var bad = world.rig.c.core.ops.marks(WEB).bad.copy()
    assert_equal(len(bad), 1)
    assert_equal(bad[0].as_str(), "2.0")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
