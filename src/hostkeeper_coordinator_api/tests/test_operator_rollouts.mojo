# =============================================================================
# test_operator_rollouts.mojo -- the three calls of `Rollouts` (Advance, Pause, Resume) as the operator API answers them: the adapter
# `rollouts_call` over a coordinator that has heard one host and has a desired version of `web`.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/tests/rollouts.rs (its gRPC half; the gateway half is test_operator_wires'):
#   pause_then_resume_move_the_plan_and_are_audited_under_the_token_name
#       -> test_pause_then_resume_move_the_plan_and_are_audited_under_the_token_name
#   a_second_pause_an_unpaused_resume_and_an_advance_not_waiting_are_refused
#       -> test_a_second_pause_an_unpaused_resume_and_an_advance_not_waiting_are_refused
#   an_unknown_service_a_missing_reason_and_no_desired_version_are_refused
#       -> test_an_unknown_service_a_missing_reason_and_no_desired_version_are_refused
#   rollouts_take_the_operator_token_only                 -> test_rollouts_take_the_operator_token_only
#   advance_enters_the_manual_first_stage_and_a_second_advance_is_refused
#       -> test_advance_enters_the_manual_first_stage_and_a_second_advance_is_refused
# The plan arithmetic (stage sizes, which hosts are ordered, the gates) is the fleet package's (test_rollouts_advance and the rollouts
# tests of the groups); here is what the adapter adds: the caller, the decoding, the status of each refusal, the audit entry on the wire.
#
# The world: `web` desired at 2.0 (digest of 1) and one host `d1` heard running web 1.0, the coordinator's clock at 2000 (past its quiet
# start); `MANUAL_FIRST_STAGE` makes the one stage wait for an operator.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.rollouts import (
    AdvanceRequest,
    AdvanceResponse,
    PauseRequest,
    PauseResponse,
    ResumeRequest,
    ResumeResponse,
)

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_coordinator_fleet.testing import beat_of, new_daemon, runs, web_db_services, who
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import KeepAll
from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.write_record import WriteAsk
from hostkeeper_decide.testing import digest

from hostkeeper_coordinator_api.grpc_status import (
    GRPC_FAILED_PRECONDITION,
    GRPC_INTERNAL,
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAUTHENTICATED,
    GRPC_UNAVAILABLE,
    GRPC_UNIMPLEMENTED,
    GrpcAnswer,
    GrpcStatus,
)
from hostkeeper_coordinator_api.operator_rollouts import rollouts_call
from hostkeeper_coordinator_api.testing import ApiRig

comptime MANUAL_FIRST_STAGE: StaticString = 'stages = [{ percent = 100, advance = "manual" }]'
comptime PLAN_PAUSED: UInt8 = 3
comptime PLAN_MANUAL_ADVANCE: UInt8 = 6
comptime REASON: StaticString = "stage looks healthy"


def _world(extra: String = "") raises -> ApiRig:
    """A coordinator of `web` and `db` (`web` with `extra` lines) with `web` desired at 2.0 and `d1` heard running 1.0."""
    var rig = ApiRig()
    rig.api.coordinator.core.services = web_db_services(extra)
    rig.at(2000)
    var wanted = StoreDesired.parse(String('{"version":"2.0","max_updating":{"daemon":1},"min_up":{"storage":0,"frontend":0}}'))
    var targets = String('{"linux-x86_64":{"entries":[{"installer":"apt","digest":"', digest(1), '"}]}}')
    var release = Kept.new(parse_document(targets), Optional[Digest]())
    _ = rig.api.coordinator.core.desired.record_as(
        String("web"), wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^)
    )
    rig.api.coordinator.core.waits.changed()
    var seams = NoSeams()
    _ = heartbeat_with_orders(
        rig.api.coordinator.core,
        seams,
        who(String("d1"), String("daemon")),
        beat_of(new_daemon(), [runs(String("web"), String("1.0"))]),
        TrustedRootSaid(),
    )
    return rig^


def _call(mut rig: ApiRig, method: String, who: Caller, service: String, reason: String) raises -> GrpcAnswer:
    var bytes = List[UInt8]()
    if method == "Advance":
        bytes = encode_proto(AdvanceRequest(service.copy(), reason.copy(), String()))
    elif method == "Pause":
        bytes = encode_proto(PauseRequest(service.copy(), reason.copy(), String()))
    else:
        bytes = encode_proto(ResumeRequest(service.copy(), reason.copy(), String()))
    return rollouts_call(rig.api, method, who, Span(bytes))


def _refused(mut rig: ApiRig, method: String, service: String, reason: String, code: UInt8, token: String) raises:
    var answer = _call(rig, method, caller(), service, reason)
    assert_equal(answer.status, GrpcStatus(code, token))
    assert_equal(len(answer.body), 0)


def _advance(mut rig: ApiRig) raises -> AdvanceResponse:
    var answer = _call(rig, "Advance", caller(), "web", String(REASON))
    assert_equal(answer.status, GrpcStatus.ok())
    return decode_proto[AdvanceResponse](answer.body.copy())


def _pause(mut rig: ApiRig, reason: String = String(REASON)) raises -> PauseResponse:
    var answer = _call(rig, "Pause", caller(), "web", reason)
    assert_equal(answer.status, GrpcStatus.ok())
    return decode_proto[PauseResponse](answer.body.copy())


def _resume(mut rig: ApiRig, reason: String = String(REASON)) raises -> ResumeResponse:
    var answer = _call(rig, "Resume", caller(), "web", reason)
    assert_equal(answer.status, GrpcStatus.ok())
    return decode_proto[ResumeResponse](answer.body.copy())


# Proves: `Pause` answers the entry `rollout_pause` by the token name `operator` with the reason as given, and a plan that is paused,
# by `operator`, with the reason, waiting `paused`; `Resume` answers `rollout_resume` and a plan that is not paused, with no operator
# and no reason; both entries are in the audit and numbered one after the other.
# Catches: an entry under the coordinator's name, a plan that does not say who paused it and why, or a resume that leaves the pause.
def test_pause_then_resume_move_the_plan_and_are_audited_under_the_token_name() raises:
    var rig = _world()
    var lines = len(rig.fake.audit())
    var paused = _pause(rig)
    var entry = paused.entry.value().copy()
    assert_equal(entry.action, "rollout_pause")
    assert_equal(entry.by_name.value(), "operator")
    assert_equal(entry.service.value(), "web")
    assert_equal(entry.reason.value(), String(REASON))
    var plan = paused.plan.value().copy()
    assert_true(plan.paused)
    assert_equal(plan.paused_by.value(), "operator")
    assert_equal(plan.pause_reason.value(), String(REASON))
    assert_equal(plan.waiting.number(), Int(PLAN_PAUSED))
    assert_equal(plan.version, "2.0")

    var resumed = _resume(rig, "all clear")
    var back = resumed.entry.value().copy()
    assert_equal(back.action, "rollout_resume")
    assert_equal(back.by_name.value(), "operator")
    assert_equal(back.reason.value(), "all clear")
    assert_equal(back.seq, entry.seq + 1)
    var after = resumed.plan.value().copy()
    assert_false(after.paused)
    assert_false(Bool(after.paused_by))
    assert_false(Bool(after.pause_reason))
    assert_equal(len(rig.fake.audit()), lines + 2)


# Proves: a second `Pause` is FAILED_PRECONDITION `already_paused`, a `Resume` of a plan that is not paused `not_paused`, an `Advance`
# of a plan that does not wait for an operator `not_waiting`; each answers no message and writes no audit line.
# Catches: a refusal that is answered as success, or one that still writes its line.
def test_a_second_pause_an_unpaused_resume_and_an_advance_not_waiting_are_refused() raises:
    var rig = _world()
    var lines = len(rig.fake.audit())
    _refused(rig, "Resume", "web", String(REASON), GRPC_FAILED_PRECONDITION, "not_paused")
    _refused(rig, "Advance", "web", String(REASON), GRPC_FAILED_PRECONDITION, "not_waiting")
    assert_equal(len(rig.fake.audit()), lines)
    _ = _pause(rig)
    lines = len(rig.fake.audit())
    _refused(rig, "Pause", "web", "again", GRPC_FAILED_PRECONDITION, "already_paused")
    _refused(rig, "Advance", "web", String(REASON), GRPC_FAILED_PRECONDITION, "not_waiting")
    assert_equal(len(rig.fake.audit()), lines)
    _ = _resume(rig)
    _refused(rig, "Resume", "web", String(REASON), GRPC_FAILED_PRECONDITION, "not_paused")


# Proves: a service the coordinator does not manage is NOT_FOUND `unknown_service` for all three calls (judged before the reason); a
# reason that is empty, blanks, holds a control character or is 257 bytes is INVALID_ARGUMENT `invalid_request` (judged before the
# service has a desired version: `Advance` of `db` with an empty reason is `invalid_request`); an `Advance` of `db`, which has no
# desired version, is FAILED_PRECONDITION `no_desired`; and a reason of 256 bytes is taken whole, blanks around it trimmed.
# Catches: a reason taken unchecked into the audit log, or the checks made in another order.
def test_an_unknown_service_a_missing_reason_and_no_desired_version_are_refused() raises:
    var rig = _world()
    var lines = len(rig.fake.audit())
    var methods = List[String]()
    methods.append(String("Advance"))
    methods.append(String("Pause"))
    methods.append(String("Resume"))
    for i in range(len(methods)):
        _refused(rig, methods[i], "nosuch", String(REASON), GRPC_NOT_FOUND, "unknown_service")
        _refused(rig, methods[i], "nosuch", "", GRPC_NOT_FOUND, "unknown_service")
        var bad = List[String]()
        bad.append(String(""))
        bad.append(String("   "))
        bad.append(String("two\nlines"))
        bad.append(String("a\ttab"))
        bad.append(String("bell\x07"))
        bad.append(String("x") * 257)
        for j in range(len(bad)):
            _refused(rig, methods[i], "web", bad[j], GRPC_INVALID_ARGUMENT, "invalid_request")
    _refused(rig, "Advance", "db", "", GRPC_INVALID_ARGUMENT, "invalid_request")
    _refused(rig, "Advance", "db", String(REASON), GRPC_FAILED_PRECONDITION, "no_desired")
    assert_equal(len(rig.fake.audit()), lines)
    var long = String("y") * 256
    var paused = _pause(rig, String("  ", long, "  "))
    assert_equal(paused.entry.value().reason.value(), long)
    var resumed = _resume(rig, "\tdone\t")
    assert_equal(resumed.entry.value().reason.value(), "done")


# Proves: with no token each of the three calls is UNAUTHENTICATED `unauthorized` and with CI's token PERMISSION_DENIED `forbidden`,
# whatever the service and the reason say (the caller is judged first), with no message and no audit line; with the operator's token
# the same state is changed.
# Catches: a call that reads the service or the reason before the caller, or a CI token that reaches a plan.
def test_rollouts_take_the_operator_token_only() raises:
    var rig = _world()
    var lines = len(rig.fake.audit())
    var methods = List[String]()
    methods.append(String("Advance"))
    methods.append(String("Pause"))
    methods.append(String("Resume"))
    for i in range(len(methods)):
        for service in ["web", "nosuch"]:
            for reason in [String(REASON), String("")]:
                var nobody = _call(rig, methods[i], Caller.anonymous(), String(service), reason)
                assert_equal(nobody.status, GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized"))
                assert_equal(len(nobody.body), 0)
                var by_ci = _call(rig, methods[i], Caller.ci(), String(service), reason)
                assert_equal(by_ci.status, GrpcStatus(GRPC_PERMISSION_DENIED, "forbidden"))
                assert_equal(len(by_ci.body), 0)
    assert_equal(len(rig.fake.audit()), lines)
    _ = _pause(rig)
    assert_equal(len(rig.fake.audit()), lines + 1)


# Proves: with a first stage that waits for an operator the plan before the call waits `manual_advance` at stage 0 (a `Pause` answers
# it so); `Advance` answers the entry `rollout_advance` by `operator` whose reason begins "web 2.0: stage 1 of 1" and ends with the
# operator's reason, and a plan at stage 1 waiting for nothing; a second `Advance` is `not_waiting`.
# Catches: a first manual stage that is never entered, or an Advance answered with a plan that has not entered it.
def test_advance_enters_the_manual_first_stage_and_a_second_advance_is_refused() raises:
    var rig = _world(String(MANUAL_FIRST_STAGE))
    var waiting = _pause(rig).plan.value().copy()
    assert_equal(waiting.current, UInt32(0))
    _ = _resume(rig)
    var lines = len(rig.fake.audit())
    var answer = _advance(rig)
    var entry = answer.entry.value().copy()
    assert_equal(entry.action, "rollout_advance")
    assert_equal(entry.by_name.value(), "operator")
    assert_equal(entry.service.value(), "web")
    assert_true(entry.reason.value().startswith("web 2.0: stage 1 of 1"))
    assert_true(entry.reason.value().endswith(String(REASON)))
    var plan = answer.plan.value().copy()
    assert_equal(plan.current, UInt32(1))
    assert_true(plan.waiting.number() != Int(PLAN_MANUAL_ADVANCE))
    assert_equal(len(rig.fake.audit()), lines + 1)
    _refused(rig, "Advance", "web", String(REASON), GRPC_FAILED_PRECONDITION, "not_waiting")
    assert_equal(len(rig.fake.audit()), lines + 1)


# Proves: a pause is kept across a restart of the coordinator over the same store, so a `Resume` after it is not `not_paused`; and an
# `Advance` that names a host group on a coordinator holding none is FAILED_PRECONDITION `not_in_host_group`, the caller judged first.
# Catches: a pause held in memory only, or a host group taken for a plan of its own where there is none.
def test_a_pause_stands_across_a_restart_and_a_host_group_is_refused_where_none_is_held() raises:
    var rig = _world()
    _ = _pause(rig)
    rig.restart()
    rig.api.coordinator.core.services = web_db_services()
    assert_equal(_resume(rig).entry.value().action, "rollout_resume")
    var request = encode_proto(AdvanceRequest(String("web"), String(REASON), String("g1")))
    var named = rollouts_call(rig.api, "Advance", caller(), Span(request))
    assert_equal(named.status, GrpcStatus(GRPC_FAILED_PRECONDITION, "not_in_host_group"))
    var nobody = rollouts_call(rig.api, "Advance", Caller.anonymous(), Span(request))
    assert_equal(nobody.status, GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized"))


# Proves: a `Pause` whose store cannot write is INTERNAL `store_failed`, one whose audit cannot be kept still stands (the plan is paused)
# and answers the entry, as the Rust's pause does on a full disk; a `Resume` whose audit cannot be kept is UNAVAILABLE
# `audit_unavailable` and the pause stands; once mended the Resume lands.
# Catches: a resume applied after its audit line failed, or a pause refused for its audit.
def test_a_store_that_cannot_write_and_an_audit_that_cannot_be_kept() raises:
    var rig = _world()
    rig.fake.refuse(store_failure())
    _refused(rig, "Pause", "web", String(REASON), GRPC_INTERNAL, "store_failed")
    rig.fake.heal()
    # A pause is written memory first (rollouts.rs, `Write::AfterMemory`): the refused one stands pending in memory, so it is lifted
    # before the pause whose audit cannot be kept is made.
    assert_equal(_resume(rig).entry.value().action, "rollout_resume")
    rig.fake.refuse(audit_failure())
    var paused = _pause(rig)
    assert_true(paused.plan.value().paused)
    _refused(rig, "Resume", "web", String(REASON), GRPC_UNAVAILABLE, "audit_unavailable")
    rig.fake.heal()
    assert_equal(_resume(rig).entry.value().action, "rollout_resume")


# Proves (new): bytes that are no message are INVALID_ARGUMENT `invalid_request` for each call and a method `Rollouts` lacks is
# UNIMPLEMENTED with no message.
# Catches: an adapter that raises out of the dispatch on bytes a client sent.
def test_bytes_that_are_no_message_and_a_method_rollouts_lacks_are_refused() raises:
    var rig = _world()
    var junk: List[UInt8] = [0xFF, 0xFF, 0xFF]
    var methods = List[String]()
    methods.append(String("Advance"))
    methods.append(String("Pause"))
    methods.append(String("Resume"))
    for i in range(len(methods)):
        var answer = rollouts_call(rig.api, methods[i], caller(), Span(junk))
        assert_equal(answer.status, GrpcStatus(GRPC_INVALID_ARGUMENT, "invalid_request"))
        assert_equal(len(answer.body), 0)
    var unknown = rollouts_call(rig.api, "Nope", caller(), Span(junk))
    assert_equal(unknown.status, GrpcStatus(GRPC_UNIMPLEMENTED, ""))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
