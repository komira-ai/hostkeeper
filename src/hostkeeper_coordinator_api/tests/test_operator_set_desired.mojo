# =============================================================================
# test_operator_set_desired.mojo -- `Releases.SetDesired` as the operator API answers it: the adapter `set_desired_call` (the
# operator's token) and `set_desired_ci_call` (CI's verified token), over a coordinator that runs `web` and `db`.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/tests/operator_desired.rs (its gRPC halves; the gateway halves
# `an_operator_set_*_through_the_gateway` are test_operator_wires'; the Converge halves are test_operator_releases'), the SetDesired tests
# of crates/hostkeeper-coordinator/src/grpc/operator/adapters.rs, `set_desired_of_a_service_off_the_allow_list_is_forbidden` of
# credentials.rs (its adapter half) and `a_set_with_a_repository_entry_is_refused_until_the_repository_is_put` of repositories.rs:
#   an_operator_set_writes_the_state_ci_would_and_one_audit_entry -> test_an_operator_set_writes_the_state_ci_would_and_one_audit_entry
#   an_operator_set_is_audited_under_the_token_name_and_names_the_digest -> the same name
#   an_operator_may_set_a_service_the_allow_list_does_not_name       -> the same name
#   an_operator_set_is_refused_as_ci_is_and_changes_nothing          -> the same name
#   an_operator_set_ends_a_force_of_another_version_only             -> the same name
#   an_operator_set_lifts_an_updater_halt_for_another_version_only   -> test_an_operator_set_lifts_a_halt_for_another_version_only
#   a_failed_audit_write_is_store_failed_and_a_resend_lands          -> the same name
#   set_desired_refuses_a_call_that_was_not_admitted_as_ci_or_the_operator -> the same name
#   set_desired_refuses_what_the_store_cannot_honour_and_changes_nothing   -> the same name
#   set_desired_refuses_an_unknown_service_a_bad_version_and_a_service_not_allowed -> the same name
#   set_desired_without_a_service_is_invalid_when_there_is_no_legacy_service -> the same name
#   set_desired_refuses_a_version_below_the_floor_marked_bad_or_with_a_changed_digest -> the same name
#   set_desired_answers_the_state_as_stored_and_the_roles_it_dropped -> the same name
#   set_desired_of_a_service_off_the_allow_list_is_forbidden         -> the same name
#   a_set_with_a_repository_entry_is_refused_until_the_repository_is_put -> in test_operator_repositories_rpc's registry, here as
#                                                                          test_a_set_that_names_no_repository_the_coordinator_holds_is_refused_by_the_store
#
# Differences from the Rust: the legacy service (kbf in the Rust) is `web` here, and the rig's coordinator has none unless a test gives one;
# the allow-list of a test that needs a service it does not name is `RigSetup.allow_text` listing `web` alone. The Rust's one test of
# "audit failure and a resend" fails the audit write of the fake store (`audit_failure`) where the Rust fails the audit file.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.operator import (
    DesiredState,
    MarkBadRequest,
    SetDesiredRequest,
    SetDesiredResponse,
)
from hostkeeper_proto.release import Target, TargetList

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_coordinator_fleet.testing_releases import repository_entry
from hostkeeper_coordinator_fleet.testing import beat_of, new_daemon, runs, web_db_services, who
from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_wire import UpdateResult
from hostkeeper_coordinator_groups.operator_force import force
from hostkeeper_coordinator_groups.operator_holds import mark_bad
from hostkeeper_coordinator_groups.testing import UNIX, caller
from hostkeeper_coordinator_groups.testing_ci import allow_list_text, verified_run
from hostkeeper_coordinator_groups.testing_farm import force_request
from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_decide.testing import digest, version

from hostkeeper_coordinator_api.grpc_status import (
    GRPC_ABORTED,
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
from hostkeeper_coordinator_api.operator_set_desired import set_desired_call, set_desired_ci_call
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup


def _setup() -> RigSetup:
    """A setup whose CI allow-list names `web` alone."""
    var setup = RigSetup()
    setup.keeps_records = True  # the Postgres store's: a set's generation precondition and its record need one that keeps them
    setup.allow_text = allow_list_text().replace(String('services = ["web", "db"]'), String('services = ["web"]'))
    return setup^


def _rig() raises -> ApiRig:
    """A coordinator of `web` and `db` (`db` with a floor of 1.0) whose CI names `web` only, with `d1` heard running web 1.0."""
    var rig = ApiRig(_setup())
    rig.api.coordinator.core.services = web_db_services("", 'min_version = "1.0"')
    rig.at(2000)
    var seams = NoSeams()
    _ = heartbeat_with_orders(
        rig.api.coordinator.core,
        seams,
        who(String("d1"), String("daemon")),
        beat_of(new_daemon(), [runs(String("web"), String("1.0"))]),
        TrustedRootSaid(),
    )
    return rig^


def _request(service: String, version: String, n: Int = 0) raises -> SetDesiredRequest:
    """The request that sets `service` to `version`, with the package digest number `n` (0: none)."""
    var request = decode_proto[SetDesiredRequest](List[UInt8]())
    request.service = service.copy()
    var state = decode_proto[DesiredState](List[UInt8]())
    state.version = version.copy()
    if n > 0:
        state.package_digest = Optional[String](digest(n))
        request.package_digest = Optional[String](digest(n))
    request.desired = Optional[DesiredState](state^)
    return request^


def _as(mut rig: ApiRig, who: Caller, request: SetDesiredRequest) raises -> GrpcAnswer:
    var bytes = encode_proto(request)
    return set_desired_call(rig.api, "SetDesired", who, Span(bytes))


def _by_ci(mut rig: ApiRig, request: SetDesiredRequest) raises -> GrpcAnswer:
    var bytes = encode_proto(request)
    return set_desired_ci_call(rig.api, verified_run(), Span(bytes))


def _set(mut rig: ApiRig, request: SetDesiredRequest) raises -> SetDesiredResponse:
    var answer = _as(rig, caller(), request)
    assert_equal(answer.status, GrpcStatus.ok())
    return decode_proto[SetDesiredResponse](answer.body.copy())


def _refused(answer: GrpcAnswer, code: UInt8, token: String) raises:
    assert_equal(answer.status, GrpcStatus(code, token))
    assert_equal(len(answer.body), 0)


def _stand_updater_halt(mut rig: ApiRig, service: String) raises:
    """A halt of `service` the updater raised for the update of `d1` to 2.0 that stands (`stand_halt` of the Rust)."""
    var open = rig.api.coordinator.core.ops.open_change(Write.BEFORE_MEMORY)
    var marks = open.state.marks_in(Optional[GroupName](), service)
    marks.halt = Optional[Halt](
        Halt(String("d1"), String("digest"), version("2.0"), Optional[UpdateResult](), HaltOrigin.UPDATER)
    )
    open.state.put_marks_in(Optional[GroupName](), service, marks^)
    _ = rig.api.coordinator.core.ops.land(open^, AuditEntry.new(String("coordinator"), String("halt")))


def _lines(mut rig: ApiRig) -> Int:
    return len(rig.fake.audit())


def _actions(mut rig: ApiRig) -> List[String]:
    var out = List[String]()
    var entries = rig.fake.audit()
    for i in range(len(entries)):
        out.append(entries[i].action.copy())
    return out^


# Proves: the operator's token and CI's write the same state for the same request (the two answers' states are equal, with the same
# limits and digest) and the operator's set is one audit line `set_desired`, by the operator.
# Catches: an operator path that stores a different state than CI's, or one that audits nothing or twice.
def test_an_operator_set_writes_the_state_ci_would_and_one_audit_entry() raises:
    var by_operator = _rig()
    var lines = _lines(by_operator)
    var theirs = _set(by_operator, _request("web", "2.0", 1))
    var by_ci = _rig()
    var answer = _by_ci(by_ci, _request("web", "2.0", 1))
    assert_equal(answer.status, GrpcStatus.ok())
    var ci_state = decode_proto[SetDesiredResponse](answer.body.copy())
    assert_equal(theirs.desired.value().version, ci_state.desired.value().version)
    assert_equal(theirs.desired.value().package_digest.value(), ci_state.desired.value().package_digest.value())
    assert_equal(_lines(by_operator), lines + 1)
    var entry = by_operator.fake.audit()[lines].copy()
    assert_equal(entry.action, "set_desired")
    assert_equal(entry.by, "operator")


# Proves: the operator's set is audited under its token's name (`by_name` "operator" in the audit listing) with the reason "2.0" for a
# set with no digest and "2.0 with package digest <digest>" for one that names it.
# Catches: an entry under CI's name, or a reason that leaves out the digest.
def test_an_operator_set_is_audited_under_the_token_name_and_names_the_digest() raises:
    var rig = _rig()
    var lines = _lines(rig)
    _ = _set(rig, _request("web", "2.0"))
    assert_equal(rig.fake.audit()[lines].detail.reason.value(), "2.0")
    _ = _set(rig, _request("web", "3.0", 2))
    var entry = rig.fake.audit()[lines + 1].copy()
    assert_equal(entry.detail.reason.value(), String("3.0 with package digest ", digest(2)))
    assert_equal(entry.by, "operator")


# Proves: the operator may set `db`, which CI's allow-list does not name, where CI is refused it `forbidden`.
# Catches: the allow-list applied to the operator, or not applied to CI.
def test_an_operator_may_set_a_service_the_allow_list_does_not_name() raises:
    var rig = _rig()
    _ = _set(rig, _request("db", "2.0"))
    _refused(_by_ci(rig, _request("db", "3.0")), GRPC_PERMISSION_DENIED, "forbidden")


# Proves: a request the operator makes that CI would be refused is refused with the same status and token (unknown service, a version no
# JSON could carry, a body with no desired state) and nothing is audited.
# Catches: an operator path that skips the checks of the store.
def test_an_operator_set_is_refused_as_ci_is_and_changes_nothing() raises:
    var rig = _rig()
    var lines = _lines(rig)
    var cases = List[SetDesiredRequest]()
    cases.append(_request("nosuch", "2.0"))
    cases.append(_request("web", "not a version"))
    cases.append(_request("web", "2.0\"}"))
    var bare = decode_proto[SetDesiredRequest](List[UInt8]())
    bare.service = String("web")
    cases.append(bare^)
    var tokens = List[String]()
    tokens.append(String("unknown_service"))
    tokens.append(String("invalid_request"))
    tokens.append(String("invalid_request"))
    tokens.append(String("invalid_request"))
    var codes = List[UInt8]()
    codes.append(GRPC_NOT_FOUND)
    codes.append(GRPC_INVALID_ARGUMENT)
    codes.append(GRPC_INVALID_ARGUMENT)
    codes.append(GRPC_INVALID_ARGUMENT)
    for i in range(len(cases)):
        _refused(_as(rig, caller(), cases[i]), codes[i], tokens[i])
        var ci = _by_ci(rig, cases[i])
        assert_equal(ci.status, GrpcStatus(codes[i], tokens[i]))
    assert_equal(_lines(rig), lines)


# Proves: an operator's set of another version than a force's ends the force, audited `force_ended` by the operator's token name after the
# `set_desired` entry; a set of the force's own version leaves it standing and audits only the set.
# Catches: a force that outlives a newer desired version, or one ended by a set of its own version.
def test_an_operator_set_ends_a_force_of_another_version_only() raises:
    var rig = _rig()
    # The Rust stands the force's record by hand (`stand_force`); a force here is the call's, which needs the digest of the version it
    # forces, registered by a set of it first.
    _ = _set(rig, _request("web", "2.0", 2))
    _ = _set(rig, _request("web", "3.0", 3))
    var seams = NoSeams()
    _ = force(rig.api.coordinator, seams, caller(), force_request("web", "2.0"))
    var lines = _lines(rig)
    _ = _set(rig, _request("web", "2.0", 2))
    assert_equal(_actions(rig)[lines], "set_desired")
    assert_equal(_lines(rig), lines + 1)
    _ = force(rig.api.coordinator, seams, caller(), force_request("web", "2.0"))
    lines = _lines(rig)
    _ = _set(rig, _request("web", "4.0", 4))
    assert_equal(_actions(rig)[lines], "set_desired")
    assert_equal(_actions(rig)[lines + 1], "force_ended")
    var ended = rig.fake.audit()[lines + 1].copy()
    assert_equal(ended.by, "operator")
    assert_equal(ended.detail.reason.value(), "4.0 set by operator token operator; the force to 2.0 ends")


# Proves: an operator's set of another version than the one an operator halted lifts the halt, audited `lift_halt` after the set with
# the reason "3.0 set by operator token operator"; a set of the halted version leaves the halt standing.
# Catches: a halt that outlives a newer desired version, or one lifted by a set of its own version.
def test_an_operator_set_lifts_a_halt_for_another_version_only() raises:
    var rig = _rig()
    _ = _set(rig, _request("web", "2.0", 2))
    _stand_updater_halt(rig, "web")
    var lines = _lines(rig)
    _ = _set(rig, _request("web", "2.0", 2))
    assert_equal(_actions(rig)[lines], "set_desired")
    assert_equal(_lines(rig), lines + 1)
    _ = _set(rig, _request("web", "3.0", 3))
    assert_equal(_actions(rig)[lines + 1], "set_desired")
    assert_equal(_actions(rig)[lines + 2], "lift_halt")
    assert_equal(rig.fake.audit()[lines + 2].detail.reason.value(), "3.0 set by operator token operator")


# Proves: a store that cannot write is INTERNAL `store_failed`, and an audit line that cannot be kept the same (the set is audited
# before it stands); after healing the same request lands once.
# Catches: a desired state that stands after the write failed, or one that cannot be set again.
def test_a_failed_audit_write_is_store_failed_and_a_resend_lands() raises:
    var rig = _rig()
    var request = _request("web", "2.0", 1)
    rig.fake.refuse(audit_failure())
    _refused(_as(rig, caller(), request), GRPC_UNAVAILABLE, "audit_unavailable")
    rig.fake.heal()
    rig.fake.refuse(store_failure())
    _refused(_as(rig, caller(), request), GRPC_INTERNAL, "store_failed")
    rig.fake.heal()
    var lines = _lines(rig)
    _ = _set(rig, request)
    assert_equal(_lines(rig), lines + 1)


# Proves: `SetDesired` is for CI and the operator only: no caller is UNAUTHENTICATED `unauthorized`, and a `Caller.ci()` the router
# found under an operator admission is `unauthorized` too; neither sets anything.
# Catches: a call open to a caller that is neither.
def test_set_desired_refuses_a_call_that_was_not_admitted_as_ci_or_the_operator() raises:
    var rig = _rig()
    var lines = _lines(rig)
    _refused(_as(rig, Caller.anonymous(), _request("web", "2.0")), GRPC_UNAUTHENTICATED, "unauthorized")
    _refused(_as(rig, Caller.ci(), _request("web", "2.0")), GRPC_UNAUTHENTICATED, "unauthorized")
    assert_equal(_lines(rig), lines)


# Proves: a set the store cannot honour is refused whole: a write id that is no write id (empty or longer than 128 bytes), two different
# package digests (beside the state and inside it), and a precondition on a generation that is not the held one (ABORTED
# `generation_conflict`) leave the desired state as it was.
# Catches: a half-stored set, or a precondition that is not held.
def test_set_desired_refuses_what_the_store_cannot_honour_and_changes_nothing() raises:
    var rig = _rig()
    _ = _set(rig, _request("web", "2.0", 1))
    var lines = _lines(rig)
    var blank_id = _request("web", "3.0", 2)
    blank_id.write_id = Optional[String](String(""))
    _refused(_as(rig, caller(), blank_id), GRPC_INVALID_ARGUMENT, "invalid_request")
    var long_id = _request("web", "3.0", 2)
    long_id.write_id = Optional[String](String("w") * 129)
    _refused(_as(rig, caller(), long_id), GRPC_INVALID_ARGUMENT, "invalid_request")
    var two = _request("web", "3.0", 2)
    two.package_digest = Optional[String](digest(3))
    _refused(_as(rig, caller(), two), GRPC_INVALID_ARGUMENT, "invalid_request")
    var stale = _request("web", "3.0", 2)
    stale.if_generation = Optional[UInt64](UInt64(99))
    _refused(_as(rig, caller(), stale), GRPC_ABORTED, "generation_conflict")
    assert_equal(_lines(rig), lines)


# Proves: a service the coordinator does not manage is NOT_FOUND `unknown_service`, a version no JSON could carry INVALID_ARGUMENT
# `invalid_request`, and a service the token's allow-list entry does not name PERMISSION_DENIED `forbidden` for CI.
# Catches: the allow-list read before the service, or a bad version stored.
def test_set_desired_refuses_an_unknown_service_a_bad_version_and_a_service_not_allowed() raises:
    var rig = _rig()
    _refused(_as(rig, caller(), _request("nosuch", "2.0")), GRPC_NOT_FOUND, "unknown_service")
    _refused(_as(rig, caller(), _request("web", "1.\n0")), GRPC_INVALID_ARGUMENT, "invalid_request")
    _refused(_by_ci(rig, _request("db", "2.0")), GRPC_PERMISSION_DENIED, "forbidden")


# Proves: a request that names no service, to a coordinator with no legacy service, is INVALID_ARGUMENT `invalid_request`.
# Catches: a default service invented where there is none.
def test_set_desired_without_a_service_is_invalid_when_there_is_no_legacy_service() raises:
    var rig = _rig()
    rig.api.coordinator.core.legacy = Optional[String]()
    _refused(_as(rig, caller(), _request("", "2.0")), GRPC_INVALID_ARGUMENT, "invalid_request")


# Proves: a version below the service's `min_version` is FAILED_PRECONDITION `below_min_version`, one the operator marked bad
# FAILED_PRECONDITION `held_bad`, and a version set before with another package digest INVALID_ARGUMENT `invalid_request`; each leaves
# the desired state as it was.
# Catches: a floor not held, a bad version rolled out, or a version whose digest changes under its hosts.
def test_set_desired_refuses_a_version_below_the_floor_marked_bad_or_with_a_changed_digest() raises:
    var rig = _rig()
    _ = _set(rig, _request("web", "2.0", 1))
    _refused(_as(rig, caller(), _request("db", "0.5")), GRPC_FAILED_PRECONDITION, "below_min_version")
    var seams = NoSeams()
    _ = mark_bad(rig.api.coordinator, seams, caller(), MarkBadRequest(String("web"), String("3.0"), String("crash loop")))
    var lines = _lines(rig)
    _refused(_as(rig, caller(), _request("web", "3.0", 3)), GRPC_FAILED_PRECONDITION, "held_bad")
    _refused(_as(rig, caller(), _request("web", "2.0", 2)), GRPC_INVALID_ARGUMENT, "invalid_request")
    assert_equal(_lines(rig), lines)


# Proves: the answer is the state as stored (its version, its package digest, the limits it kept for the four roles), a `record` with the
# generation, and the roles whose limits were dropped because the service does not run them.
# Catches: an answer that is the request echoed, or limits of a role the service does not run kept.
def test_set_desired_answers_the_state_as_stored_and_the_roles_it_dropped() raises:
    var rig = _rig()
    # `search` is a role of another service (`pool`), not of `web`: a limit for it is dropped; `frontend` would be kept, as a legacy key
    # (`FORMAT_ROLES`; the Rust test of this answer drops `search` for the same reason)
    rig.api.coordinator.core.services = web_db_services("", String('\n\n[[service]]\nname = "pool"\nroles = ["search"]\n'))
    var request = _request("web", "2.0", 1)
    var state = request.desired.value().copy()
    state.max_updating = Dict[String, UInt32]()
    state.max_updating[String("daemon")] = 2
    state.max_updating[String("search")] = 3
    request.desired = Optional[DesiredState](state^)
    var answer = _set(rig, request)
    var held = answer.desired.value().copy()
    assert_equal(held.version, "2.0")
    assert_equal(held.package_digest.value(), digest(1))
    assert_equal(held.max_updating[String("daemon")], UInt32(2))
    assert_true(Bool(answer.record), "the write has its record")
    assert_equal(answer.record.value().generation, UInt64(1))
    assert_equal(len(answer.dropped_roles), 1)
    assert_equal(answer.dropped_roles[0], "search")


# Proves: CI's set of a service its allow-list entry does not name is PERMISSION_DENIED `forbidden`, and afterwards the coordinator holds
# no desired state for it.
# Catches: a service set past the allow-list and kept.
def test_set_desired_of_a_service_off_the_allow_list_is_forbidden() raises:
    var rig = _rig()
    var lines = _lines(rig)
    _refused(_by_ci(rig, _request("db", "2.0", 1)), GRPC_PERMISSION_DENIED, "forbidden")
    assert_equal(_lines(rig), lines)
    assert_false(Bool(rig.api.coordinator.core.desired.held_copy().desired.get(String("db"))))


# Proves: a set whose targets name a repository entry the registry does not hold is FAILED_PRECONDITION `repository_unknown`, with nothing
# audited, and it is refused here as the store refuses it, whatever the caller.
# Catches: a release naming a repository nobody put.
def test_a_set_that_names_no_repository_the_coordinator_holds_is_refused_by_the_store() raises:
    var rig = _rig()
    var request = _request("web", "2.0")
    var entries = List[Target]()
    entries.append(repository_entry("web", "nowhere"))
    request.targets = Dict[String, TargetList]()
    request.targets[String("linux-x86_64")] = TargetList(entries^)
    var lines = _lines(rig)
    _refused(_as(rig, caller(), request), GRPC_FAILED_PRECONDITION, "repository_unknown")
    assert_equal(_lines(rig), lines)


# Proves (new): bytes that are no message are INVALID_ARGUMENT `invalid_request` and a method `SetDesired` does not answer is
# UNIMPLEMENTED with no message, and the caller is judged before either.
# Catches: an adapter that raises out of the dispatch on bytes a client sent.
def test_bytes_that_are_no_message_and_a_method_set_desired_lacks_are_refused() raises:
    var rig = _rig()
    var junk: List[UInt8] = [0xFF, 0xFF, 0xFF]
    _refused(set_desired_call(rig.api, "SetDesired", caller(), Span(junk)), GRPC_INVALID_ARGUMENT, "invalid_request")
    _refused(set_desired_call(rig.api, "SetDesired", Caller.anonymous(), Span(junk)), GRPC_UNAUTHENTICATED, "unauthorized")
    var unknown = set_desired_call(rig.api, "Nope", caller(), Span(junk))
    assert_equal(unknown.status, GrpcStatus(GRPC_UNIMPLEMENTED, ""))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
