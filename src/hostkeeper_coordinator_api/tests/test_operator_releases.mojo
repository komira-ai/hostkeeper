# =============================================================================
# test_operator_releases.mojo -- the adapters of `Releases` that G7 owns (operator_releases.mojo): Converge, Force, MarkBad, UnmarkBad,
# Halt, ClearHalt, WaitConverged and GetRelease, over the H9 functions they call.
# =============================================================================
#
# What this file proves: each method answers what the coordinator's function answers, each refusal is the gRPC status of the value its
# cause names (code and token exactly), a call admitted for no one is `unauthorized` and a CI caller `forbidden` on the methods that
# take the operator's, `WaitConverged` ends as `outcome_of` says (and at its deadline or the stop after one more read), and a wait is
# never held: the table answers at its first read or at once with the deadline's answer.
#
# Ports (crates/hostkeeper-coordinator/src/grpc/tests/):
#   adapters.rs:  converge_answers_the_operator_and_refuses_a_call_admitted_as_neither_ci_nor_operator,
#                 converge_reports_the_service_named_or_the_legacy_one_and_refuses_an_unknown_one,
#                 converge_without_a_service_is_invalid_when_there_is_no_legacy_service,
#                 mark_bad_halt_and_clear_halt_answer_their_entries_and_their_refusals, releases_refuses_a_caller_that_is_not_the_operator.
#   operator.rs:  grpc_clear_halt_and_json_operator_clear_halt_leave_the_same_ops_state (the twin is `operate_as`, the JSON route's
#                 function; the compared state is the audit, not the bytes of a file),
#                 a_failed_operator_action_is_refused_by_releases_with_the_value_its_cause_names,
#                 every_way_a_convergence_is_not_read_is_refused_with_its_value.
#   waits.rs (16): the nine over a scripted `Parker` on the manual clock: a_wait_that_is_over_already_is_answered_at_once_with_the_convergence,
#                 a_wait_ends_converged_at_the_heartbeat_that_converges_the_service, a_wait_ends_halted_at_the_heartbeat_that_halts_the_service,
#                 a_wait_ends_superseded_when_another_version_is_set, a_blocked_service_keeps_the_wait_until_it_converges,
#                 a_wait_ends_deadline_at_its_wait_secs_on_the_paused_clock, a_wait_at_its_deadline_says_each_host_it_still_waits_on,
#                 a_wait_reads_again_at_its_deadline, the_stop_answers_every_held_wait_as_its_deadline_would; the three through the table:
#                 a_wait_outside_its_bounds_or_for_an_unknown_service_is_refused_by_name, a_ci_token_is_admitted_and_a_wait_outlives_its_exp,
#                 a_wait_admitted_as_neither_ci_nor_an_operator_is_unauthorized; the four differences (decision 13, the wait is not held):
#                 a_grpc_wait_is_held_past_one_patience_and_answered -> a_grpc_wait_is_not_held_and_is_answered_at_once,
#                 a_gateway_wait_is_held_past_one_patience_and_answered -> the same function serves the gateway (test_operator_wires asserts it),
#                 a_wait_whose_request_never_arrives_is_cut_at_one_patience -> a_wait_whose_message_is_cut_short_is_refused_and_holds_nothing,
#                 the_17th_wait_held_at_once_is_too_many_waits -> the_17th_wait_is_too_many_waits_and_no_wait_is_held (the cap is H9's test_wait).
#   group_releases.rs: converge_wait_and_get_release_name_their_group_over_both_wires (the gRPC half: the gateway half is test_operator_wires').
# Differences stated once: a heartbeat cannot land between the two reads of one call (the parker cannot reach the `Api` its call holds),
# so each "ends at the heartbeat" test asserts the call that keeps waiting (the parker's script) and then the call that ends once the
# heartbeat has been heard; a wait ended by a hook's halt is a wait ended by an operator's `Halt` (the state is the same).
# Not here: what_a_wait_waits_on_is_read_from_the_pairs_it_reads (the `not_yet` function is test_not_yet's), the SetDesired
# tests of operator.rs and adapters.rs (G8), the Status ones (G11), Hosts (G11).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_oidc import AllowList
from hostkeeper_testkit.oidc_issuer import NOW, STATIC_ISSUER, config_text, good_claims, jwks_of, mint, test_keys

from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_proto.operator import (
    ClearHaltRequest,
    ClearHaltResponse,
    ConvergeRequest,
    ConvergeResponse,
    ConvergenceState,
    GetReleaseRequest,
    GetReleaseResponse,
    HaltRequest,
    HaltResponse,
    MarkBadRequest,
    MarkBadResponse,
    UnmarkBadRequest,
    UnmarkBadResponse,
    WaitConvergedRequest,
    WaitConvergedResponse,
    WaitOutcome,
)
from hostkeeper_proto.waits import WaitingState
from hostkeeper_wire import Heartbeat, Outcome, Version
from hostkeeper_proto.hostgroups import RolloutPolicy

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import audit_failure
from hostkeeper_coordinator_store.host_groups import GroupDesired
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import KeepAll
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.write_record import WriteAsk

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.clock import Time
from hostkeeper_coordinator_fleet.converge_types import State
from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_coordinator_fleet.testing import heartbeat_request, service_beat, who
from hostkeeper_coordinator_fleet.testing_forces import fleet_request
from hostkeeper_coordinator_fleet.wait import Parked, Parker, hold_wait
from hostkeeper_coordinator_fleet.waits import Held, MAX_WAITS
from hostkeeper_coordinator_groups.operate import operate_as
from hostkeeper_coordinator_groups.host_group_put import host_groups_put
from hostkeeper_coordinator_groups.testing_host_groups import body, put_of
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.trusted_match import import_allow_list
from hostkeeper_decide.consts import TARGET_FEATURE
from hostkeeper_decide.testing import KBF_ENTRY, LEGACY, beat, digest, last

from hostkeeper_coordinator_api.grpc_reply import frame
from hostkeeper_coordinator_api.grpc_status import (
    GRPC_FAILED_PRECONDITION,
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_OK,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAUTHENTICATED,
    GrpcAnswer,
)
from hostkeeper_coordinator_api.operator_releases import AtOnce, releases_call, wait_converged_call
from hostkeeper_coordinator_api.operator_table import operator_grpc
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup, TestApi
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.types import ApiRequest, Header, Peer, Surface

comptime OPERATOR: StaticString = "operator-token-0123456789abcdef0123456789"
comptime WAIT_CONVERGED: StaticString = "/hostkeeper.operator.v1.Releases/WaitConverged"
comptime DESIRED: StaticString = '{"version":"2.0","min_up":{"storage":0,"frontend":0}}'
"""The desired state CI sets before each wait: kbf at 2.0, no role kept up."""


def _rig() raises -> ApiRig:
    """A coordinator past its quiet start (its clock at 1100) that manages kbf (the legacy service), has the operator token and
    trusts CI's token, with kbf at 2.0 desired."""
    var setup = RigSetup()
    setup.services_text = String(KBF_ENTRY) + "\n[[service]]\nname = \"other\"\nroles = [\"daemon\", \"search\"]\n"
    setup.legacy = Optional[String](String(LEGACY))
    setup.allow_text = config_text(String(STATIC_ISSUER))
    setup.jwks_text = jwks_of(test_keys())
    setup.ci_now = NOW
    var rig = ApiRig(setup^)
    rig.api.tokens = OperatorTokens.single(String(OPERATOR))
    rig.api.coordinator.listed_publishers = import_allow_list(
        AllowList.parse(config_text(String(STATIC_ISSUER))), Optional[String](String(LEGACY))
    )
    rig.at(1100)
    _set_native(rig.api, "kbf", String(DESIRED))
    return rig^


def _ci(jti: String) raises -> Optional[String]:
    var keys = test_keys()
    return Optional[String](mint(keys[0], good_claims(String(STATIC_ISSUER), jti)))


def _set_native(mut api: TestApi, service: String, body: String) raises:
    """Sets the desired state of `service` from `body` as CI would, with the release whose one platform lists the entry `apt`."""
    var wanted = StoreDesired.parse(body)
    var targets = String('{"linux-x86_64":{"entries":[{"installer":"apt","digest":"', digest(1), '"}]}}')
    var release = Kept.new(parse_document(targets), Optional[Digest]())
    _ = api.coordinator.core.desired.record_as(service, wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^))
    api.coordinator.core.waits.changed()


def _beat(mut api: TestApi, host: String, role_name: String, var heartbeat: Heartbeat) raises:
    """The daemon `host` of the role `role_name` announces `target-v1`, lists `apt` and sends `heartbeat` (the Rust `beat`)."""
    var identity = who(host, role_name)
    var services = List[ProtoServiceBeat]()
    var names = api.coordinator.core.services.names()
    for i in range(len(names)):
        services.append(service_beat(names[i], Optional[String](String("apt"))))
    var features = List[String]()
    features.append(String(TARGET_FEATURE))
    var installers = List[String]()
    installers.append(String("apt"))
    _ = api.coordinator.core.hear_installers(
        identity.host_id.copy(), heartbeat_request(features^, installers^, services^, Optional[UInt64]())
    )
    heartbeat.agent_features.append(String(TARGET_FEATURE))
    var seams = NoSeams()
    _ = heartbeat_with_orders(api.coordinator.core, seams, identity.copy(), heartbeat^, TrustedRootSaid())


def _at(mut api: TestApi, host: String, role_name: String, running: String) raises:
    """A healthy kbf host at `running`."""
    _beat(api, host, role_name, beat(running))


def _failed(mut api: TestApi, host: String, role_name: String) raises:
    """A kbf host at 1.0 whose update to 2.0 failed: it blocks the service."""
    _beat(api, host, role_name, last(beat("1.0"), "2.0", Outcome.FAILED))


def _operator_caller() -> Caller:
    return caller()


def _refused(answer: GrpcAnswer, code: UInt8, token: String, what: String = "") raises:
    """The answer is a refusal of `code` whose message is exactly `token`, with no response message."""
    assert_equal(Int(answer.status.code), Int(code), what)
    assert_equal(answer.status.message, token, what)
    assert_equal(len(answer.body), 0, what)


def _ok(answer: GrpcAnswer, what: String = "") raises:
    assert_equal(Int(answer.status.code), Int(GRPC_OK), what)
    assert_equal(answer.status.message, "", what)


def _call(mut api: TestApi, method: String, who_calls: Caller, var message: List[UInt8]) -> GrpcAnswer:
    return releases_call(api, method, who_calls, Span(message))


def _entry_action(answer: GrpcAnswer, method: String) raises -> String:
    """The action of the audit entry an answer of `method` carries."""
    if method == "Halt":
        return decode_proto[HaltResponse](answer.body.copy()).entry.value().action
    if method == "ClearHalt":
        return decode_proto[ClearHaltResponse](answer.body.copy()).entry.value().action
    if method == "MarkBad":
        return decode_proto[MarkBadResponse](answer.body.copy()).entry.value().action
    return decode_proto[UnmarkBadResponse](answer.body.copy()).entry.value().action


def _audited(mut api: TestApi) raises -> List[String]:
    """`by:action:service:reason` of each audit entry, in order."""
    var out = List[String]()
    var entries = api.coordinator.core.ops.audit_after(0)
    for i in range(len(entries)):
        var e = entries[i].copy()
        out.append(String(e.by, ":", e.action, ":", e.service.or_else(""), ":", e.reason.or_else("")))
    return out^


def _waiting(service: String, version: String, wait_secs: UInt32, group: String = "") raises -> List[UInt8]:
    return encode_proto(WaitConvergedRequest(service.copy(), version.copy(), wait_secs, group.copy()))


struct ScriptedParker(Parker, Copyable, Movable):
    """A parker that says what ends each park from a script and keeps the state each park found; past the script the coordinator
    stops."""

    var script: List[Int]
    var found: List[State]

    def __init__(out self, var script: List[Int]):
        self.script = script^
        self.found = List[State]()

    def park(mut self, found: State) -> Parked:
        var at = len(self.found)
        self.found.append(found)
        if at < len(self.script):
            return Parked(self.script[at])
        return Parked(Parked.STOPPED)


struct ClockParker(Parker, Movable):
    """A parker whose first park moves the coordinator's manual clock to `target` seconds and answers `then`: the time that
    passes while a wait is held, with no sleep. It keeps the number of parks."""

    var time: Time
    var target: Int
    var then: Int
    var parks: Int

    def __init__(out self, var time: Time, target: Int, then: Int):
        self.time = time^
        self.target = target
        self.then = then
        self.parks = 0

    def park(mut self, found: State) -> Parked:
        self.parks += 1
        if self.target > self.time.elapsed_secs():
            self.time.advance_secs(self.target - self.time.elapsed_secs())
        return Parked(self.then)


def _wait[
    P: Parker
](mut api: TestApi, who_calls: Caller, version: String, wait_secs: UInt32, mut parker: P, group: String = "") raises -> GrpcAnswer:
    """`WaitConverged` of kbf at `version` for `wait_secs` over `parker`."""
    var message = _waiting("kbf", version, wait_secs, group)
    return wait_converged_call(api, who_calls, Span(message), parker)


def _ends(answer: GrpcAnswer, outcome: Int, state: Int, what: String = "") raises:
    """The wait was answered with `outcome` and the convergence in `state`."""
    _ok(answer, what)
    var reply = decode_proto[WaitConvergedResponse](answer.body.copy())
    assert_equal(reply.outcome.number(), outcome, what)
    assert_equal(reply.convergence.value().state.number(), state, what)


comptime CONVERGED_STATE = ConvergenceState.CONVERGENCE_STATE_CONVERGED
comptime IN_PROGRESS_STATE = ConvergenceState.CONVERGENCE_STATE_IN_PROGRESS
comptime HALTED_STATE = ConvergenceState.CONVERGENCE_STATE_HALTED
comptime CONVERGED = WaitOutcome.WAIT_OUTCOME_CONVERGED
comptime HALTED = WaitOutcome.WAIT_OUTCOME_HALTED
comptime SUPERSEDED = WaitOutcome.WAIT_OUTCOME_SUPERSEDED
comptime DEADLINE = WaitOutcome.WAIT_OUTCOME_DEADLINE
comptime NO_DESIRED = WaitOutcome.WAIT_OUTCOME_NO_DESIRED


# ---- the adapters (adapters.rs, operator.rs) ------------------------------------------------------------------------------


# Catches: a convergence read for a caller nobody admitted.
def test_converge_answers_the_operator_and_refuses_a_call_admitted_as_neither_ci_nor_operator() raises:
    """Proves: Converge is unauthorized for no one and answers a convergence for the operator."""
    var rig = _rig()
    var request = encode_proto(ConvergeRequest(String("kbf"), String()))
    _refused(_call(rig.api, "Converge", Caller.anonymous(), request.copy()), GRPC_UNAUTHENTICATED, "unauthorized")
    var answer = _call(rig.api, "Converge", _operator_caller(), request^)
    _ok(answer)
    assert_true(Bool(decode_proto[ConvergeResponse](answer.body.copy()).convergence))


# Catches: an empty service that is not the legacy one, or an unknown one answered as an empty convergence.
def test_converge_reports_the_service_named_or_the_legacy_one_and_refuses_an_unknown_one() raises:
    """Proves: kbf and the empty service report 2.0 for CI and the operator; `nope` is NOT_FOUND unknown_service."""
    var rig = _rig()
    for name in ["kbf", ""]:
        for which in range(2):
            var who_calls = Caller.ci()
            if which == 1:
                who_calls = _operator_caller()
            var answer = _call(rig.api, "Converge", who_calls^, encode_proto(ConvergeRequest(String(name), String())))
            _ok(answer, name)
            var convergence = decode_proto[ConvergeResponse](answer.body.copy()).convergence.value().copy()
            assert_equal(convergence.desired.value(), "2.0", name)
    _refused(
        _call(rig.api, "Converge", Caller.ci(), encode_proto(ConvergeRequest(String("nope"), String()))),
        GRPC_NOT_FOUND,
        "unknown_service",
    )


# Catches: a convergence read of a service named by nothing.
def test_converge_without_a_service_is_invalid_when_there_is_no_legacy_service() raises:
    """Proves: with no legacy service an empty Converge is INVALID_ARGUMENT invalid_request."""
    var rig = _rig()
    rig.api.coordinator.core.legacy = Optional[String]()
    _refused(
        _call(rig.api, "Converge", Caller.ci(), encode_proto(ConvergeRequest(String(), String()))),
        GRPC_INVALID_ARGUMENT,
        "invalid_request",
    )


# Catches: an entry that is not the change's, a repeated halt that is taken, or a clear whose refusal is another status.
def test_mark_bad_halt_and_clear_halt_answer_their_entries_and_their_refusals() raises:
    """Proves: the three adapters answer their entries and the seven refusals the Rust pins, code and token exactly."""
    var rig = _rig()
    var mark = _call(
        rig.api,
        "MarkBad",
        _operator_caller(),
        encode_proto(MarkBadRequest(String("kbf"), String("1.5"), String("crashes at start"))),
    )
    _ok(mark)
    assert_equal(_entry_action(mark, "MarkBad"), "mark_bad")
    var halt = encode_proto(HaltRequest(String("kbf"), String("stop the line")))
    var halted = _call(rig.api, "Halt", _operator_caller(), halt.copy())
    _ok(halted)
    assert_equal(_entry_action(halted, "Halt"), "halt")
    _refused(_call(rig.api, "Halt", _operator_caller(), halt^), GRPC_FAILED_PRECONDITION, "already_halted")
    _refused(
        _call(rig.api, "ClearHalt", _operator_caller(), encode_proto(ClearHaltRequest(String("nope"), String("fixed")))),
        GRPC_NOT_FOUND,
        "unknown_service",
    )
    _refused(
        _call(rig.api, "ClearHalt", _operator_caller(), encode_proto(ClearHaltRequest(String("kbf"), String()))),
        GRPC_INVALID_ARGUMENT,
        "invalid_request",
    )
    var fixed = encode_proto(ClearHaltRequest(String("kbf"), String("fixed")))
    _refused(_call(rig.api, "ClearHalt", Caller.anonymous(), fixed.copy()), GRPC_UNAUTHENTICATED, "unauthorized")
    var cleared = _call(rig.api, "ClearHalt", _operator_caller(), fixed.copy())
    _ok(cleared)
    assert_equal(_entry_action(cleared, "ClearHalt"), "clear_halt")
    _refused(_call(rig.api, "ClearHalt", _operator_caller(), fixed^), GRPC_FAILED_PRECONDITION, "not_halted")


# Catches: a method that trusts its path rather than its caller.
def test_releases_refuses_a_caller_that_is_not_the_operator() raises:
    """Proves: Force, MarkBad, UnmarkBad and Halt refuse no caller as unauthorized and CI as forbidden."""
    var rig = _rig()
    var nobody = Caller.anonymous()
    var ci = Caller.ci()
    _refused(_call(rig.api, "Force", nobody.copy(), List[UInt8]()), GRPC_UNAUTHENTICATED, "unauthorized")
    _refused(_call(rig.api, "Force", ci.copy(), List[UInt8]()), GRPC_PERMISSION_DENIED, "forbidden")
    _refused(_call(rig.api, "MarkBad", nobody.copy(), List[UInt8]()), GRPC_UNAUTHENTICATED, "unauthorized")
    _refused(_call(rig.api, "UnmarkBad", nobody.copy(), List[UInt8]()), GRPC_UNAUTHENTICATED, "unauthorized")
    _refused(_call(rig.api, "Halt", ci.copy(), List[UInt8]()), GRPC_PERMISSION_DENIED, "forbidden")
    _refused(_call(rig.api, "ClearHalt", ci.copy(), List[UInt8]()), GRPC_PERMISSION_DENIED, "forbidden")
    assert_equal(len(_audited(rig.api)), 0)


# Catches: an adapter whose clear differs from the JSON route's, which is the frozen one (a different reason, actor or sequence number).
def test_grpc_clear_halt_and_json_operator_clear_halt_leave_the_same_ops_state() raises:
    """Proves: ClearHalt over the adapter and `operate_as` write the same audit and the answer carries entry 2."""
    var by_grpc = _rig()
    var by_json = _rig()
    var halt = encode_proto(HaltRequest(String("kbf"), String("stop the line")))
    _ok(_call(by_grpc.api, "Halt", _operator_caller(), halt.copy()))
    _ok(_call(by_json.api, "Halt", _operator_caller(), halt^))
    assert_equal(len(_audited(by_grpc.api)), 1)
    assert_equal(_audited(by_grpc.api)[0], _audited(by_json.api)[0])

    var seams = NoSeams()
    var made = operate_as(
        by_json.api.coordinator,
        seams,
        _operator_caller().operator(),
        String('{"action":"clear_halt","service":"kbf","reason":"fixed"}'),
    )
    assert_equal(made.seq, UInt64(2))
    var answer = _call(
        by_grpc.api, "ClearHalt", _operator_caller(), encode_proto(ClearHaltRequest(String("kbf"), String("fixed")))
    )
    _ok(answer)
    var entry = decode_proto[ClearHaltResponse](answer.body.copy()).entry.value().copy()
    assert_equal(entry.seq, UInt64(2))
    assert_equal(entry.action, "clear_halt")
    assert_equal(entry.service.value(), "kbf")
    assert_equal(entry.reason.value(), "fixed")
    assert_equal(entry.by_name.value(), "operator")
    var grpc_lines = _audited(by_grpc.api)
    var json_lines = _audited(by_json.api)
    assert_equal(len(grpc_lines), 2)
    assert_equal(len(json_lines), 2)
    assert_equal(grpc_lines[1], json_lines[1])
    assert_equal(grpc_lines[1], "operator:clear_halt:kbf:fixed")


# Catches: a cause that reaches the caller under the value of another, the operator told a failed write as a refusal of their request.
def test_a_failed_operator_action_is_refused_by_releases_with_the_value_its_cause_names() raises:
    """Proves: each cause of a failed ClearHalt/Halt is the status of its value and a failed write changes nothing."""
    var rig = _rig()
    var clear = encode_proto(ClearHaltRequest(String("kbf"), String("fixed")))
    _refused(_call(rig.api, "ClearHalt", Caller.anonymous(), clear.copy()), GRPC_UNAUTHENTICATED, "unauthorized")
    _refused(_call(rig.api, "ClearHalt", Caller.ci(), clear.copy()), GRPC_PERMISSION_DENIED, "forbidden")
    _refused(
        _call(rig.api, "ClearHalt", _operator_caller(), encode_proto(ClearHaltRequest(String("nope"), String("fixed")))),
        GRPC_NOT_FOUND,
        "unknown_service",
    )
    _refused(_call(rig.api, "ClearHalt", _operator_caller(), clear.copy()), GRPC_FAILED_PRECONDITION, "not_halted")
    _refused(
        _call(rig.api, "Halt", _operator_caller(), encode_proto(HaltRequest(String("kbf"), String()))),
        GRPC_INVALID_ARGUMENT,
        "invalid_request",
    )
    var halt = encode_proto(HaltRequest(String("kbf"), String("stop the line")))
    rig.fake.fail()
    _refused(_call(rig.api, "Halt", _operator_caller(), halt.copy()), 13, "store_failed")
    rig.fake.heal()
    assert_equal(len(_audited(rig.api)), 0)
    # A halt stands in memory when its write fails (the Rust `OpsStore::held_first`, `ops_edit.rs`): asking again finds it halted.
    _refused(_call(rig.api, "Halt", _operator_caller(), halt.copy()), GRPC_FAILED_PRECONDITION, "already_halted")
    # A halt whose audit line alone cannot be kept stands and is answered (`ops_edit.rs` `audited_changes`: `Err(AuditUnavailable)
    # => Ok(entries)`; `operator.rs` header: Releases.Halt is excepted from `audit_unavailable`).
    var other = _rig()
    other.fake.refuse(audit_failure())
    _ok(_call(other.api, "Halt", _operator_caller(), halt^))
    other.fake.heal()
    _refused(
        _call(other.api, "Halt", _operator_caller(), encode_proto(HaltRequest(String("kbf"), String("again")))),
        GRPC_FAILED_PRECONDITION,
        "already_halted",
    )


# Catches: a convergence refusal that reaches the caller as the status of another value.
def test_every_way_a_convergence_is_not_read_is_refused_with_its_value() raises:
    """Proves: unknown service and unheld host group are the statuses of their values on Converge."""
    var rig = _rig()
    _refused(
        _call(rig.api, "Converge", Caller.ci(), encode_proto(ConvergeRequest(String("nope"), String()))),
        GRPC_NOT_FOUND,
        "unknown_service",
    )
    _refused(
        _call(rig.api, "Converge", Caller.ci(), encode_proto(ConvergeRequest(String("kbf"), String("alpha")))),
        GRPC_FAILED_PRECONDITION,
        "not_in_host_group",
    )


# Catches: a repeated mark that is audited twice, an unmark of nothing that is taken, a force that goes on after a wrong confirmation.
def test_mark_bad_unmark_bad_and_force_refuse_with_the_value_their_cause_names() raises:
    """Proves: already_bad, not_marked_bad and confirm_mismatch are the statuses of their values."""
    var rig = _rig()
    var mark = encode_proto(MarkBadRequest(String("kbf"), String("1.5"), String("crashes at start")))
    _ok(_call(rig.api, "MarkBad", _operator_caller(), mark.copy()))
    _refused(_call(rig.api, "MarkBad", _operator_caller(), mark^), GRPC_FAILED_PRECONDITION, "already_bad")
    var unmark = encode_proto(UnmarkBadRequest(String("kbf"), String("1.5"), String("it was the disk")))
    var done = _call(rig.api, "UnmarkBad", _operator_caller(), unmark.copy())
    _ok(done)
    assert_equal(_entry_action(done, "UnmarkBad"), "unmark_bad")
    _refused(_call(rig.api, "UnmarkBad", _operator_caller(), unmark^), GRPC_FAILED_PRECONDITION, "not_marked_bad")
    var lines = len(_audited(rig.api))
    _refused(
        _call(rig.api, "Force", _operator_caller(), encode_proto(fleet_request("kbf", "2.0", "other"))),
        GRPC_INVALID_ARGUMENT,
        "confirm_mismatch",
    )
    assert_equal(len(_audited(rig.api)), lines)


# Catches: a release read for a version nothing recorded, or one that is not read for the version that was set.
def test_get_release_answers_a_recorded_release_and_refuses_what_it_cannot() raises:
    """Proves: GetRelease of 2.0 answers OK, of 9.9 is release_unknown, of `nope` is unknown_service, of none is unauthorized."""
    var rig = _rig()
    var asked = encode_proto(GetReleaseRequest(String("kbf"), String("2.0"), String()))
    var answer = _call(rig.api, "GetRelease", Caller.ci(), asked.copy())
    _ok(answer)
    var release = decode_proto[GetReleaseResponse](answer.body.copy())
    assert_true(len(release.targets) > 0)
    _refused(
        _call(rig.api, "GetRelease", _operator_caller(), encode_proto(GetReleaseRequest(String("kbf"), String("9.9"), String()))),
        GRPC_NOT_FOUND,
        "release_unknown",
    )
    _refused(
        _call(rig.api, "GetRelease", _operator_caller(), encode_proto(GetReleaseRequest(String("nope"), String("2.0"), String()))),
        GRPC_NOT_FOUND,
        "unknown_service",
    )
    _refused(_call(rig.api, "GetRelease", Caller.anonymous(), asked^), GRPC_UNAUTHENTICATED, "unauthorized")


# ---- WaitConverged over a scripted parker (waits.rs) ---------------------------------------------------------------------


# Catches: a wait that always waits for a change, an answer whose convergence is not the one `Converge` reads, and a wait that audits.
def test_a_wait_that_is_over_already_is_answered_at_once_with_the_convergence() raises:
    """Proves: CONVERGED for 2.0 and SUPERSEDED for 1.9 at the first read, the same bytes as Converge, no park, no audit."""
    var rig = _rig()
    _at(rig.api, "s1", "storage", "2.0")
    var parker = ScriptedParker(List[Int]())
    var answer = _wait(rig.api, _operator_caller(), "2.0", 1800, parker)
    _ends(answer, CONVERGED, CONVERGED_STATE)
    assert_equal(len(parker.found), 0)
    var read = _call(rig.api, "Converge", _operator_caller(), encode_proto(ConvergeRequest(String(), String())))
    var reply = decode_proto[WaitConvergedResponse](answer.body.copy())
    var converge = decode_proto[ConvergeResponse](read.body.copy())
    assert_equal(encode_proto(reply.convergence.value()), encode_proto(converge.convergence.value()))
    assert_equal(reply.convergence.value().desired.value(), "2.0")
    var other = _wait(rig.api, _operator_caller(), "1.9", 1800, parker)
    _ends(other, SUPERSEDED, CONVERGED_STATE)
    assert_equal(len(parker.found), 0)
    assert_equal(len(_audited(rig.api)), 0)


# Catches: a wait that does not read again after a change, that ends while the service is still in progress, or that needs a park to end.
def test_a_wait_ends_converged_at_the_heartbeat_that_converges_the_service() raises:
    """Proves: three reads in progress through two changes, then CONVERGED at the first read once the host is at 2.0."""
    var rig = _rig()
    _at(rig.api, "s1", "storage", "1.0")
    var script = List[Int]()
    script.append(Parked.CHANGED)
    script.append(Parked.CHANGED)
    script.append(Parked.DEADLINE)
    var parker = ScriptedParker(script^)
    _ends(_wait(rig.api, _operator_caller(), "2.0", 1800, parker), DEADLINE, IN_PROGRESS_STATE)
    assert_equal(len(parker.found), 3)
    for i in range(3):
        assert_true(parker.found[i] == State.IN_PROGRESS)
    _at(rig.api, "s1", "storage", "2.0")
    var after = ScriptedParker(List[Int]())
    _ends(_wait(rig.api, _operator_caller(), "2.0", 1800, after), CONVERGED, CONVERGED_STATE)
    assert_equal(len(after.found), 0)


# Catches: a halted service that keeps the wait for its whole budget.
def test_a_wait_ends_halted_at_the_heartbeat_that_halts_the_service() raises:
    """Proves: HALTED once the service is halted, and IN_PROGRESS before."""
    var rig = _rig()
    _at(rig.api, "s1", "storage", "1.0")
    var script = List[Int]()
    script.append(Parked.DEADLINE)
    var before = ScriptedParker(script^)
    _ends(_wait(rig.api, _operator_caller(), "2.0", 1800, before), DEADLINE, IN_PROGRESS_STATE)
    _ok(_call(rig.api, "Halt", _operator_caller(), encode_proto(HaltRequest(String("kbf"), String("disk tainted")))))
    var after = ScriptedParker(List[Int]())
    _ends(_wait(rig.api, _operator_caller(), "2.0", 1800, after), HALTED, HALTED_STATE)
    assert_equal(len(after.found), 0)


# Catches: a wait that goes on for a version no longer desired, or that reports the newer version's convergence as the caller's.
def test_a_wait_ends_superseded_when_another_version_is_set() raises:
    """Proves: after kbf is set to 3.0 a wait for 2.0 is SUPERSEDED and its convergence says 3.0."""
    var rig = _rig()
    _at(rig.api, "s1", "storage", "1.0")
    _set_native(rig.api, "kbf", '{"version":"3.0","min_up":{"storage":0,"frontend":0}}')
    var parker = ScriptedParker(List[Int]())
    var answer = _wait(rig.api, _operator_caller(), "2.0", 1800, parker)
    _ok(answer)
    var reply = decode_proto[WaitConvergedResponse](answer.body.copy())
    assert_equal(reply.outcome.number(), SUPERSEDED)
    assert_equal(reply.convergence.value().desired.value(), "3.0")
    assert_equal(len(parker.found), 0)


# Catches: a wait that gives up at `BLOCKED`, which the `hostkeeper ci` of older releases waits through.
def test_a_blocked_service_keeps_the_wait_until_it_converges() raises:
    """Proves: a failed host leaves the wait parked (state BLOCKED at each read) and a host at 2.0 ends it CONVERGED."""
    var rig = _rig()
    _at(rig.api, "s1", "storage", "1.0")
    _failed(rig.api, "s1", "storage")
    var script = List[Int]()
    script.append(Parked.CHANGED)
    script.append(Parked.DEADLINE)
    var parker = ScriptedParker(script^)
    var answer = _wait(rig.api, _operator_caller(), "2.0", 1800, parker)
    assert_equal(len(parker.found), 2)
    assert_true(parker.found[0] == State.BLOCKED)
    assert_true(parker.found[1] == State.BLOCKED)
    assert_equal(decode_proto[WaitConvergedResponse](answer.body.copy()).outcome.number(), DEADLINE)
    _at(rig.api, "s1", "storage", "2.0")
    var after = ScriptedParker(List[Int]())
    _ends(_wait(rig.api, _operator_caller(), "2.0", 1800, after), CONVERGED, CONVERGED_STATE)


# Catches: a wait that ends early, one that never ends, and one that answers without the one more read.
def test_a_wait_ends_deadline_at_its_wait_secs_on_the_paused_clock() raises:
    """Proves: one change then the deadline: two parks, DEADLINE, IN_PROGRESS."""
    var rig = _rig()
    _at(rig.api, "s1", "storage", "1.0")
    var script = List[Int]()
    script.append(Parked.CHANGED)
    script.append(Parked.DEADLINE)
    var parker = ScriptedParker(script^)
    _ends(_wait(rig.api, _operator_caller(), "2.0", 60, parker), DEADLINE, IN_PROGRESS_STATE)
    assert_equal(len(parker.found), 2)


# Catches: a wait that ends at its budget naming no host, which leaves a reader unable to tell a host still updating from one gone silent.
def test_a_wait_at_its_deadline_says_each_host_it_still_waits_on() raises:
    """Proves: f1 FAILED, s1 BEHIND, s2 SILENT, none left out, one plan, and not_yet is absent once converged."""
    var rig = _rig()
    _at(rig.api, "s2", "storage", "1.0")
    rig.at(1150)
    _at(rig.api, "s1", "storage", "1.0")
    _failed(rig.api, "f1", "frontend")
    _at(rig.api, "f2", "frontend", "2.0")
    var script = List[Int]()
    script.append(Parked.DEADLINE)
    var parker = ScriptedParker(script^)
    var answer = _wait(rig.api, _operator_caller(), "2.0", 60, parker)
    _ok(answer)
    var reply = decode_proto[WaitConvergedResponse](answer.body.copy())
    assert_equal(reply.outcome.number(), DEADLINE)
    var not_yet = reply.not_yet.value().copy()
    var nodes = List[String]()
    var states = List[Int]()
    for i in range(len(not_yet.hosts)):
        nodes.append(not_yet.hosts[i].node_id.copy())
        states.append(not_yet.hosts[i].state.number())
    assert_equal(len(nodes), 3)
    assert_equal(nodes[0], "f1")
    assert_equal(states[0], WaitingState.WAITING_STATE_FAILED)
    assert_equal(nodes[1], "s1")
    assert_equal(states[1], WaitingState.WAITING_STATE_BEHIND)
    assert_equal(nodes[2], "s2")
    assert_equal(states[2], WaitingState.WAITING_STATE_SILENT)
    assert_equal(not_yet.hosts_left_out, UInt32(0))
    var silent = not_yet.hosts[2].copy()
    assert_equal(silent.since_unix.value(), not_yet.answered_unix - 50)
    assert_equal(silent.installed_version.value(), "1.0")
    assert_true(not_yet.answered_unix > 0)
    assert_equal(len(not_yet.plans), 1)
    assert_equal(not_yet.plans[0].host_group, "")

    rig.at(1200)
    _at(rig.api, "s1", "storage", "2.0")
    _at(rig.api, "f1", "frontend", "2.0")
    _at(rig.api, "f2", "frontend", "2.0")
    var again = ScriptedParker(List[Int]())
    var converged = _wait(rig.api, _operator_caller(), "2.0", 60, again)
    var read = decode_proto[WaitConvergedResponse](converged.body.copy())
    assert_equal(read.outcome.number(), CONVERGED)
    assert_false(Bool(read.not_yet))


# Catches: an answer at the deadline that contradicts the convergence it carries.
def test_a_wait_reads_again_at_its_deadline() raises:
    """Proves: the clock moving to 1150 while parked ends the wait CONVERGED, after one park found IN_PROGRESS."""
    var rig = _rig()
    _at(rig.api, "f1", "frontend", "1.0")
    rig.at(1140)
    _at(rig.api, "s1", "storage", "2.0")
    var parker = ClockParker(rig.time.copy(), 1150, Parked.DEADLINE)
    _ends(_wait(rig.api, _operator_caller(), "2.0", 60, parker), CONVERGED, CONVERGED_STATE)
    assert_equal(parker.parks, 1)


# Catches: a stopping coordinator whose waits keep it open, and one that answers a stopped wait with a stale state.
def test_the_stop_answers_every_held_wait_as_its_deadline_would() raises:
    """Proves: a stop is DEADLINE/IN_PROGRESS, a wait after the stop too, and a stop after the clock moved is CONVERGED."""
    var stopping = _rig()
    _at(stopping.api, "s1", "storage", "1.0")
    var script = List[Int]()
    script.append(Parked.STOPPED)
    var parker = ScriptedParker(script^)
    _ends(_wait(stopping.api, _operator_caller(), "2.0", 1800, parker), DEADLINE, IN_PROGRESS_STATE)
    assert_equal(len(parker.found), 1)
    stopping.api.coordinator.core.waits.stop()
    assert_true(stopping.api.coordinator.core.waits.is_stopping())
    var late = AtOnce()
    _ends(_wait(stopping.api, _operator_caller(), "2.0", 1800, late), DEADLINE, IN_PROGRESS_STATE)

    var converging = _rig()
    _at(converging.api, "f1", "frontend", "1.0")
    converging.at(1140)
    _at(converging.api, "s1", "storage", "2.0")
    var by_clock = ClockParker(converging.time.copy(), 1150, Parked.STOPPED)
    _ends(_wait(converging.api, _operator_caller(), "2.0", 1800, by_clock), CONVERGED, CONVERGED_STATE)


# ---- WaitConverged through the table (waits.rs), and the differences of decision 13 ------------------------------------------


# Catches: a bound off by one at either end, a wait for a service that can never converge, and a wait for no version.
def test_a_wait_outside_its_bounds_or_for_an_unknown_service_is_refused_by_name() raises:
    """Proves: five refusals by name and three waits for 1.9 that end SUPERSEDED/IN_PROGRESS through the table."""
    var rig = _rig()
    var cases = List[List[UInt8]]()
    cases.append(_waiting("kbf", "2.0", 0))
    cases.append(_waiting("kbf", "2.0", 1801))
    cases.append(_waiting("kbf", "2.0", UInt32.max))
    var tokens = List[String]()
    tokens.append(String("invalid_wait"))
    tokens.append(String("invalid_wait"))
    tokens.append(String("invalid_wait"))
    var codes = List[UInt8]()
    codes.append(GRPC_INVALID_ARGUMENT)
    codes.append(GRPC_INVALID_ARGUMENT)
    codes.append(GRPC_INVALID_ARGUMENT)
    cases.append(_waiting("nope", "2.0", 60))
    tokens.append(String("unknown_service"))
    codes.append(GRPC_NOT_FOUND)
    cases.append(_waiting("kbf", "", 60))
    tokens.append(String("invalid_request"))
    codes.append(GRPC_INVALID_ARGUMENT)
    for i in range(len(cases)):
        _refused(_call(rig.api, "WaitConverged", _operator_caller(), cases[i].copy()), codes[i], tokens[i], String(i))
    var bounded = List[List[UInt8]]()
    bounded.append(_waiting("kbf", "1.9", 1))
    bounded.append(_waiting("kbf", "1.9", 1800))
    bounded.append(_waiting("", "1.9", 60))
    for i in range(len(bounded)):
        _ends(_call(rig.api, "WaitConverged", _operator_caller(), bounded[i].copy()), SUPERSEDED, IN_PROGRESS_STATE, String(i))


# Catches: a wait that takes only the operator's token, one that takes a token past its `exp`, and one that does not spend the token.
def test_a_ci_token_is_admitted_and_a_wait_outlives_its_exp() raises:
    """Proves: a live CI token waits (DEADLINE at once), the same token id again is refused as a replay (`unauthorized`), and a token
    past its `exp` is unauthorized."""
    var rig = _rig()
    _at(rig.api, "s1", "storage", "1.0")
    var message = _waiting("kbf", "2.0", 1800)
    var live = operator_grpc(rig.api, String(WAIT_CONVERGED), _grpc(String(WAIT_CONVERGED), message, _ci("jti-wait-live")))
    _ends(live, DEADLINE, IN_PROGRESS_STATE)
    var replayed = operator_grpc(rig.api, String(WAIT_CONVERGED), _grpc(String(WAIT_CONVERGED), message, _ci("jti-wait-live")))
    _refused(replayed, GRPC_UNAUTHENTICATED, "unauthorized")
    rig.ci_clock.set(NOW + 300 + 600)
    var late = operator_grpc(rig.api, String(WAIT_CONVERGED), _grpc(String(WAIT_CONVERGED), message, _ci("jti-wait-late")))
    _refused(late, GRPC_UNAUTHENTICATED, "unauthorized")


# Catches: a wait that trusts the path it came by rather than the caller the router admitted.
def test_a_wait_admitted_as_neither_ci_nor_an_operator_is_unauthorized() raises:
    """Proves: no caller is unauthorized on WaitConverged and CI's is answered."""
    var rig = _rig()
    _refused(_call(rig.api, "WaitConverged", Caller.anonymous(), _waiting("kbf", "2.0", 60)), GRPC_UNAUTHENTICATED, "unauthorized")
    _ok(_call(rig.api, "WaitConverged", Caller.ci(), _waiting("kbf", "2.0", 60)))


# Catches: a table that parks a call, which the one-lock rule forbids, or a slot that outlives its call.
def test_a_grpc_wait_is_not_held_and_is_answered_at_once() raises:
    """Proves: DEADLINE/IN_PROGRESS at once for a behind host, CONVERGED once converged, and held() is 0 each time."""
    var rig = _rig()
    _at(rig.api, "s1", "storage", "1.0")
    var message = _waiting("kbf", "2.0", 1800)
    _ends(_call(rig.api, "WaitConverged", _operator_caller(), message.copy()), DEADLINE, IN_PROGRESS_STATE)
    assert_equal(rig.api.coordinator.core.waits.held(), 0)
    _at(rig.api, "s1", "storage", "2.0")
    _ends(_call(rig.api, "WaitConverged", _operator_caller(), message^), CONVERGED, CONVERGED_STATE)
    assert_equal(rig.api.coordinator.core.waits.held(), 0)


# Catches: a half-read message that takes a slot, or is answered as a wait for nothing.
def test_a_wait_whose_message_is_cut_short_is_refused_and_holds_nothing() raises:
    """Proves: a short frame is invalid_request and held() stays 0."""
    var rig = _rig()
    var cut = List[UInt8]()
    for b in [0, 0, 0, 0, 10, 0x0A, 3]:
        cut.append(UInt8(b))
    var headers = List[Header]()
    headers.append(Header("content-type", "application/grpc"))
    headers.append(Header("authorization", String("Bearer ", String(OPERATOR))))
    var request = ApiRequest("POST", String(WAIT_CONVERGED), Surface(Surface.CONTROL), cut^, headers^, "", Peer(), True)
    _refused(operator_grpc(rig.api, String(WAIT_CONVERGED), request), GRPC_INVALID_ARGUMENT, "invalid_request")
    assert_equal(rig.api.coordinator.core.waits.held(), 0)


# Catches: no cap on held waits, a cap off by one, a slot never given back, and a wait that is refused when nothing is held.
def test_the_17th_wait_is_too_many_waits_and_no_wait_is_held() raises:
    """Proves: 17 sequential waits answer; with 16 slots held the next is too_many_waits; after release it answers."""
    var rig = _rig()
    _at(rig.api, "s1", "storage", "1.0")
    assert_equal(MAX_WAITS, 16)
    var message = _waiting("kbf", "2.0", 1800)
    for i in range(MAX_WAITS + 1):
        _ends(_call(rig.api, "WaitConverged", _operator_caller(), message.copy()), DEADLINE, IN_PROGRESS_STATE, String(i))
        assert_equal(rig.api.coordinator.core.waits.held(), 0)
    var slots = List[Held]()
    for _ in range(MAX_WAITS):
        slots.append(hold_wait(rig.api.coordinator.core, "kbf", ""))
    assert_equal(rig.api.coordinator.core.waits.held(), MAX_WAITS)
    _refused(_call(rig.api, "WaitConverged", _operator_caller(), message.copy()), GRPC_FAILED_PRECONDITION, "too_many_waits")
    slots.clear()
    assert_equal(rig.api.coordinator.core.waits.held(), 0)
    _ends(_call(rig.api, "WaitConverged", _operator_caller(), message^), DEADLINE, IN_PROGRESS_STATE)


# ---- the host groups (group_releases.rs) ------------------------------------------------------------------------------------


# Catches: a refusal of a group that reaches the caller as another status, a named group read as none, a wait on a package no group has.
def test_converge_wait_and_get_release_name_their_group() raises:
    """Proves: NO_DESIRED, then alpha CONVERGED with generation 1, the release of alpha, and not_in_host_group for two groups."""
    var setup = RigSetup()
    setup.services_text = String('[[service]]\nname = "web"\nroles = ["daemon", "storage"]\n')
    var rig = ApiRig(setup^)
    rig.at(2000)
    var seams = NoSeams()
    for group in ["alpha", "beta"]:
        var packages = List[String]()
        packages.append(String("hostkeeper"))
        packages.append(String("web"))
        _ = host_groups_put(
            rig.api.coordinator, seams, rig.api.enrolled, caller(), put_of(body(String(group), packages, Optional[RolloutPolicy]()), Optional[UInt64]())
        )
    var wait = _waiting("web", "2.0", 1, "")
    # No pair has a desired version: the aggregate of no part is in progress (Rust `aggregate`, group_converge.rs: `parts.is_empty()`).
    _ends(_call(rig.api, "WaitConverged", _operator_caller(), wait.copy()), NO_DESIRED, IN_PROGRESS_STATE)
    _seed_group_desired(rig.api, "alpha", "web", "2.0")
    for group in ["alpha", ""]:
        var answer = _call(
            rig.api, "Converge", _operator_caller(), encode_proto(ConvergeRequest(String("web"), String(group)))
        )
        _ok(answer, group)
        var convergence = decode_proto[ConvergeResponse](answer.body.copy()).convergence.value().copy()
        assert_equal(convergence.desired.value(), "2.0", group)
        assert_equal(convergence.state.number(), CONVERGED_STATE, group)
        assert_equal(convergence.record.value().generation, UInt64(1), group)
    _ends(_call(rig.api, "WaitConverged", _operator_caller(), _waiting("web", "2.0", 1, "alpha")), CONVERGED, CONVERGED_STATE)
    _ends(_call(rig.api, "WaitConverged", _operator_caller(), wait^), CONVERGED, CONVERGED_STATE)
    for group in ["missing", "gamma"]:
        _refused(
            _call(rig.api, "Converge", _operator_caller(), encode_proto(ConvergeRequest(String("web"), String(group)))),
            GRPC_FAILED_PRECONDITION,
            "not_in_host_group",
            group,
        )
        _refused(
            _call(rig.api, "WaitConverged", _operator_caller(), _waiting("web", "2.0", 1, group)),
            GRPC_FAILED_PRECONDITION,
            "not_in_host_group",
            group,
        )
        _refused(
            _call(
                rig.api,
                "GetRelease",
                _operator_caller(),
                encode_proto(GetReleaseRequest(String("web"), String("2.0"), String(group))),
            ),
            GRPC_FAILED_PRECONDITION,
            "not_in_host_group",
            group,
        )


def _seed_group_desired(mut api: TestApi, group: String, package: String, version: String) raises:
    """Gives the group `group` the desired version `version` of `package`, as an audited change of the operations state."""
    var staged = api.coordinator.core.desired.stage_open()
    var held = staged.after.host_groups.groups.get(group).value().copy()
    _ = held.desired.insert(package, GroupDesired(Version.parse(version), 1, Optional[String](), Optional[Version]()))
    _ = staged.after.host_groups.groups.insert(group, held^)
    var open = api.coordinator.core.ops.open_change_staged(staged^)
    var entries = List[AuditEntry]()
    entries.append(AuditEntry.new("test", "seed"))
    _ = api.coordinator.core.ops.land_staged(open^, entries^)


def _grpc(path: String, message: List[UInt8], bearer: Optional[String]) -> ApiRequest:
    """A gRPC call of `path` carrying `message` with `bearer` as its token."""
    var headers = List[Header]()
    headers.append(Header("content-type", "application/grpc"))
    if bearer:
        headers.append(Header("authorization", String("Bearer ", bearer.value())))
    return ApiRequest("POST", path, Surface(Surface.CONTROL), frame(Span(message)), headers^, "", Peer(), True)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
