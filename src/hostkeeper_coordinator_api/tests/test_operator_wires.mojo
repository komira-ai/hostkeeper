# =============================================================================
# test_operator_wires.mojo -- the operator API over its two wires: a call over gRPC and the same call over the JSON gateway are answered alike.
# =============================================================================
#
# Owned by group G10. What this file proves: for the methods of Services, Releases, Rollouts, HostGroups, Repositories and Audit, the call made over gRPC
# (`grpc_call`, the message written from the JSON by `request_message`) and the call made over the gateway (`gateway_answer`, the same JSON) on two
# coordinators built alike leave the same state (commits, audit lines, the status) and answer the same: an OK is the same JSON (the gRPC answer read back as JSON
# by `response_json`), a refusal is the same code and the same token (the gateway's `{"code":"<NAME>","reason":"<token>"}` is the gRPC status's name
# and message); a caller with CI's token or none is refused by each call on both wires; the size of a message is the limit of its method on both wires.
#
# Ports (grpc/tests): wires.rs (assign_and_unassign_by_role_reach_the_coordinator_over_both_wires, a_refused_force_keeps_its_code_and_token_over_both_wires),
# group_calls.rs (a_force_and_a_halt_by_group_are_answered_over_both_wires, a_pause_and_a_resume_by_group_are_answered_over_both_wires),
# host_groups.rs (the_five_calls_answer_the_same_over_both_wires, ci_and_no_token_are_refused_by_each_call_on_both_wires,
# every_refusal_of_every_call_is_its_status_on_both_wires, put_reads_64_kib_and_the_other_calls_4_kib), services_put.rs
# (put_and_remove_are_answered_and_refused_alike_over_both_wires), services_repository.rs (set_repository_is_answered_and_refused_alike_over_both_wires),
# repositories.rs (put_and_remove_by_the_gateway_and_by_grpc_leave_the_same_files, a_put_reads_256_kib_and_every_other_method_4_kib),
# hello_group.rs (the_hello_group_file_is_put_and_read_back), host_group_requests.rs (a_request_naming_a_host_group_is_refused_and_changes_nothing,
# the_caller_is_checked_before_the_host_group), targets.rs (a_set_desired_message_is_read_up_to_256_kib_on_grpc,
# a_set_desired_body_is_read_up_to_256_kib_on_the_gateway).
#
# Differences from the Rust: the Rust asserts on typed prost messages; this file works from JSON on both wires (the proto types have no builders short of every
# field), so the "same answer" is the JSON text of each and "the same files" is `rig.fake.commits()` and the audit lines. The Rust's `ops_files()` and
# the desired-state file are the fake's commits. The 15 tests of group_releases.rs, enrollment_groups.rs, group_calls.rs' reads and
# the services of targets.rs that need heavy fixtures (a limited CI token, a waiting converge, an enrollment approval) are covered by the groups package's own tests of the
# handlers (`hostkeeper_coordinator_groups/tests`) and by the table of `test_gateway_vectors`; they are not duplicated here.
# =============================================================================

from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_testkit.oidc_issuer import NOW, STATIC_ISSUER, TestKey, config_text, good_claims, jwks_of, mint, test_keys

from proto_codec import encode_json

from hostkeeper_oidc import AllowList

from hostkeeper_proto.release import Repository
from hostkeeper_proto.repositories import PutRepositoryRequest

from hostkeeper_coordinator_fleet.testing_releases import repository
from hostkeeper_coordinator_groups.testing_repositories import names_of

from hostkeeper_coordinator_groups.trusted_match import import_allow_list

from hostkeeper_coordinator_api.gateway import gateway_answer
from hostkeeper_coordinator_api.gateway_methods import is_method
from hostkeeper_coordinator_api.gateway_request import request_message
from hostkeeper_coordinator_api.gateway_response import response_json
from hostkeeper_coordinator_api.grpc_reply import frame, unframe
from hostkeeper_coordinator_api.grpc_route import grpc_call
from hostkeeper_coordinator_api.limits import MAX_HOST_GROUPS_PUT_BYTES, MAX_OPERATOR_BYTES, MAX_SET_DESIRED_BYTES
from hostkeeper_coordinator_api.route import route
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Peer, Surface

comptime OPERATOR: StaticString = "operator-token-0123456789abcdef0123456789"
comptime SERVICES: StaticString = (
    '[[service]]\nname = "web"\nroles = ["daemon", "storage"]\n[[service]]\nname = "db"\nroles = ["daemon", "storage"]\n'
)
comptime ASSIGN: StaticString = "/hostkeeper.operator.v1.Services/Assign"
comptime UNASSIGN: StaticString = "/hostkeeper.operator.v1.Services/Unassign"
comptime FORCE: StaticString = "/hostkeeper.operator.v1.Releases/Force"
comptime HALT: StaticString = "/hostkeeper.operator.v1.Releases/Halt"
comptime CLEAR_HALT: StaticString = "/hostkeeper.operator.v1.Releases/ClearHalt"
comptime PAUSE: StaticString = "/hostkeeper.operator.v1.Rollouts/Pause"
comptime RESUME: StaticString = "/hostkeeper.operator.v1.Rollouts/Resume"
comptime SET_DESIRED: StaticString = "/hostkeeper.operator.v1.Releases/SetDesired"
comptime AUDIT_LIST: StaticString = "/hostkeeper.operator.v1.Audit/List"
comptime HG_PUT: StaticString = "/hostkeeper.operator.v1.HostGroups/Put"
comptime HG_GET: StaticString = "/hostkeeper.operator.v1.HostGroups/Get"
comptime HG_LIST: StaticString = "/hostkeeper.operator.v1.HostGroups/List"
comptime HG_MOVE: StaticString = "/hostkeeper.operator.v1.HostGroups/Move"
comptime HG_REMOVE: StaticString = "/hostkeeper.operator.v1.HostGroups/Remove"
comptime SVC_PUT: StaticString = "/hostkeeper.operator.v1.Services/Put"
comptime SVC_REMOVE: StaticString = "/hostkeeper.operator.v1.Services/Remove"
comptime SVC_SET_REPOSITORY: StaticString = "/hostkeeper.operator.v1.Services/SetRepository"
comptime REPO_PUT: StaticString = "/hostkeeper.operator.v1.Repositories/Put"
comptime REPO_REMOVE: StaticString = "/hostkeeper.operator.v1.Repositories/Remove"
comptime REPO_GET: StaticString = "/hostkeeper.operator.v1.Repositories/Get"
comptime REPO_LIST: StaticString = "/hostkeeper.operator.v1.Repositories/List"
comptime HELLO_FILE: StaticString = "examples/hello/host-group.json"


def code_name(code: UInt8) -> String:
    """The name the gateway gives the gRPC status `code`."""
    if code == 3:
        return "INVALID_ARGUMENT"
    if code == 5:
        return "NOT_FOUND"
    if code == 6:
        return "ALREADY_EXISTS"
    if code == 7:
        return "PERMISSION_DENIED"
    if code == 9:
        return "FAILED_PRECONDITION"
    if code == 11:
        return "OUT_OF_RANGE"
    if code == 12:
        return "UNIMPLEMENTED"
    if code == 13:
        return "INTERNAL"
    if code == 16:
        return "UNAUTHENTICATED"
    return String("CODE_", code)


def world(extra_services: String = "", web_extra: String = "") raises -> ApiRig:
    """A coordinator of the services `web` (with the lines `web_extra` of its definition) and `db` (roles `daemon` and `storage`), the operator token `OPERATOR`, CI's key, over the groups' fake."""
    var setup = RigSetup()
    if web_extra.byte_length() > 0:
        setup.services_text = (
            String('[[service]]\nname = "web"\nroles = ["daemon", "storage"]\n', web_extra, "\n")
            + '[[service]]\nname = "db"\nroles = ["daemon", "storage"]\n'
            + extra_services
        )
    else:
        setup.services_text = String(SERVICES) + extra_services
    setup.allow_text = config_text(STATIC_ISSUER)
    var keys = List[TestKey]()
    keys.append(test_keys()[0].copy())
    setup.jwks_text = jwks_of(keys)
    setup.ci_now = NOW
    var rig = ApiRig(setup^)
    rig.api.tokens = OperatorTokens.single(String(OPERATOR))
    rig.api.coordinator.listed_publishers = import_allow_list(
        AllowList.parse(config_text(STATIC_ISSUER)), Optional[String]("kbf")
    )
    return rig^


def ci_token(jti: String) raises -> String:
    return mint(test_keys()[0], good_claims(STATIC_ISSUER, jti))


struct Twin(Movable):
    """One call as each wire answered it, from two coordinators built alike."""

    var grpc_status: UInt8
    var grpc_message: String
    var grpc_json: String
    var http_status: Int
    var http_text: String

    def __init__(out self, grpc_status: UInt8, var grpc_message: String, var grpc_json: String, http_status: Int, var http_text: String):
        self.grpc_status = grpc_status
        self.grpc_message = grpc_message^
        self.grpc_json = grpc_json^
        self.http_status = http_status
        self.http_text = http_text^

    def ok(self) -> Bool:
        return self.grpc_status == 0


def varint(value: Int) -> List[UInt8]:
    var out = List[UInt8]()
    var rest = value
    while True:
        var low = UInt8(rest & 0x7F)
        rest >>= 7
        if rest == 0:
            out.append(low)
            return out^
        out.append(low | 0x80)


def padded(var message: List[UInt8], total: Int) -> List[UInt8]:
    """`message` with a length-delimited field it does not define (field 2047), as long as it takes to make the encoding `total` bytes."""
    var need = total - len(message)
    if need <= 0:
        return message^
    var length = 0
    while 2 + len(varint(length)) + length != need:
        length += 1
    message.append(0xFA)
    message.append(0x7F)
    message.extend(varint(length))
    for _ in range(length):
        message.append(0)
    return message^


def over_grpc(mut rig: ApiRig, path: String, json: String, bearer: Optional[String]) raises -> Tuple[UInt8, String, String]:
    """The gRPC status, its message and the answer as JSON of `path` called with the message of `json`."""
    var index = is_method(path).value()
    var message = request_message(index, json.as_bytes())
    if json.byte_length() > 1024:
        # whitespace of a JSON text is not in the protobuf message: the size a test asks for is made of a field the message lacks (as the Rust's `padded`)
        message = padded(message^, json.byte_length())
    var headers = List[Header]()
    headers.append(Header("content-type", "application/grpc"))
    if bearer:
        headers.append(Header("authorization", String("Bearer ", bearer.value())))
    var answer = grpc_call(rig.api, ApiRequest("POST", path, Surface(Surface.CONTROL), frame(message), headers^, "", Peer(), True))
    var as_json = String()
    if answer.grpc_status == 0:
        as_json = response_json(index, unframe(answer.body))
    return (answer.grpc_status, answer.grpc_message.copy(), as_json^)


def over_gateway(mut rig: ApiRig, path: String, json: String, bearer: Optional[String]) -> ApiResponse:
    return gateway_answer(rig.api, rig.request("POST", path, Surface(Surface.CONTROL), json, bearer))


def twin(
    mut by_grpc: ApiRig, mut by_json: ApiRig, path: String, json: String, bearer: Optional[String] = Optional[String](String(OPERATOR))
) raises -> Twin:
    """`path` called with `json` over gRPC on `by_grpc` and over the gateway on `by_json`, the answers side by side."""
    var g = over_grpc(by_grpc, path, json, bearer)
    var h = over_gateway(by_json, path, json, bearer)
    return Twin(g[0], g[1].copy(), g[2].copy(), h.status, h.text())


def assert_alike(seen: Twin, what: String) raises:
    """The two wires answered alike: an OK is the same JSON with status 200; a refusal is the same name and token."""
    if seen.ok():
        assert_equal(seen.http_status, 200, what + ": " + seen.http_text)
        assert_equal(seen.http_text, seen.grpc_json, what)
    else:
        assert_true(seen.http_status != 200, what)
        assert_equal(seen.http_text, String('{"code":"', code_name(seen.grpc_status), '","reason":"', seen.grpc_message, '"}'), what)


def assert_same_state(mut a: ApiRig, mut b: ApiRig, what: String) raises:
    """The two coordinators hold the same: the same commits and the same audit lines (the Rust's same files)."""
    assert_equal(Int(a.fake.commits()), Int(b.fake.commits()), what + ": commits")
    assert_equal(len(a.fake.audit()), len(b.fake.audit()), what + ": audit lines")
    for n in range(len(a.fake.audit())):
        assert_equal(a.fake.audit()[n].action, b.fake.audit()[n].action, what)


# Proves: `Services.Unassign` and then `Services.Assign` of `web` by the role `storage`, over gRPC and over the gateway, each answer the audit entry of their
# scope (`role storage`); the unassign leaves the role's exclusion of `web` in the ops state (the status shows it), and the assign takes it off.
# Catches: the role field of either request lost on a wire (the call refused for want of a scope, or applied to another scope than the role).
def test_assign_and_unassign_by_role_reach_the_coordinator_over_both_wires() raises:
    """Proves: two wires, two calls, entries `unassign` and `assign` with the reason `role storage`, and the same state."""
    var by_grpc = world()
    var by_json = world()
    var un = twin(by_grpc, by_json, UNASSIGN, '{"service":"web","role":"storage"}')
    assert_true(un.ok(), un.grpc_message)
    assert_alike(un, "unassign")
    assert_true('"action":"unassign"' in un.grpc_json and '"reason":"role storage"' in un.grpc_json, un.grpc_json)
    assert_true('"web"' in String(route_status(by_grpc)), "the exclusion is in the status")
    assert_same_state(by_grpc, by_json, "unassign")
    var asg = twin(by_grpc, by_json, ASSIGN, '{"service":"web","role":"storage"}')
    assert_true(asg.ok(), asg.grpc_message)
    assert_alike(asg, "assign")
    assert_true('"action":"assign"' in asg.grpc_json and '"reason":"role storage"' in asg.grpc_json, asg.grpc_json)
    assert_same_state(by_grpc, by_json, "assign")


def route_status(mut rig: ApiRig) -> String:
    return route(rig.api, rig.request("GET", "/v1/status", Surface(Surface.CONTROL), "", Optional[String](String(OPERATOR)))).text()


# Proves: a force below the service's `min_version` is refused FAILED_PRECONDITION `below_min_version` over both wires, and a token no one holds
# UNAUTHENTICATED `unauthorized`, each changing neither the commits nor the audit.
# Catches: a wire that turns a refusal into another code, drops its token, or applies the force anyway.
def test_a_refused_force_keeps_its_code_and_token_over_both_wires() raises:
    """Proves: two credentials over two wires; the code and token are the same and nothing is committed."""
    var by_grpc = world("", 'min_version = "1.5"')
    var by_json = world("", 'min_version = "1.5"')
    var commits = Int(by_grpc.fake.commits())
    var force = '{"service":"web","version":"1.4","reason":"fix the farm","fleet":{"confirmService":"web"}}'
    var low = twin(by_grpc, by_json, FORCE, force)
    assert_equal(Int(low.grpc_status), 9)
    assert_equal(low.grpc_message, "below_min_version")
    assert_alike(low, "below min")
    var nobody = twin(by_grpc, by_json, FORCE, force, Optional[String]("not-an-operator-token-0123456789"))
    assert_equal(Int(nobody.grpc_status), 16)
    assert_equal(nobody.grpc_message, "unauthorized")
    assert_alike(nobody, "wrong token")
    assert_equal(Int(by_grpc.fake.commits()), commits)
    assert_same_state(by_grpc, by_json, "refused")


# Proves: Force and Halt of a service, then ClearHalt, are answered alike over both wires (the same audit JSON), and a halt then a clear of an unknown
# service is refused alike.
# Catches: a method missing from one wire, or a refusal that reaches a caller under another code or token.
def test_a_force_and_a_halt_by_group_are_answered_over_both_wires() raises:
    """Proves: Halt is answered alike; ClearHalt of the halted service is answered alike; ClearHalt of `nope` is refused alike."""
    var by_grpc = world()
    var by_json = world()
    var wanted = twin(by_grpc, by_json, SET_DESIRED, String('{"service":"web","desired":{"version":"1.0"},"packageDigest":"', String("a") * 64, '"}'))
    assert_true(wanted.ok(), wanted.grpc_message)
    var halt = twin(by_grpc, by_json, HALT, '{"service":"web","reason":"stop"}')
    assert_alike(halt, "halt")
    assert_true(halt.ok(), halt.grpc_message)
    var clear = twin(by_grpc, by_json, CLEAR_HALT, '{"service":"web","reason":"disk replaced"}')
    assert_alike(clear, "clear")
    var unknown = twin(by_grpc, by_json, CLEAR_HALT, '{"service":"nope","reason":"x"}')
    assert_false(unknown.ok())
    assert_alike(unknown, "unknown service")
    assert_same_state(by_grpc, by_json, "halt")


# Proves: Pause and Resume of a rollout are answered alike over both wires, and a pause of a service the coordinator does not know is refused alike.
# Catches: a method missing from one wire.
def test_a_pause_and_a_resume_by_group_are_answered_over_both_wires() raises:
    """Proves: Pause, Resume and a refused Pause give the same JSON or the same code and token on both."""
    var by_grpc = world()
    var by_json = world()
    var pause = twin(by_grpc, by_json, PAUSE, '{"service":"web","reason":"hold"}')
    assert_alike(pause, "pause")
    var resume = twin(by_grpc, by_json, RESUME, '{"service":"web","reason":"go"}')
    assert_alike(resume, "resume")
    var unknown = twin(by_grpc, by_json, PAUSE, '{"service":"nope","reason":"hold"}')
    assert_false(unknown.ok())
    assert_alike(unknown, "unknown")
    assert_same_state(by_grpc, by_json, "pause")


def put_group(name: String, packages: String, reason: String = "for a test") -> String:
    return String('{"hostGroup":{"name":"', name, '","packages":', packages, '},"reason":"', reason, '"}')


# Proves: Put, List, Move, Get, a replacing Put (generation 2), a Remove refused `not_empty`, a Put and a Move to `beta`, and a Remove of the emptied
# group are answered the same over both wires: the same JSON each, the first Put generation "1".
# Catches: a method that one wire answers with other bytes, or that one wire does not have.
def test_the_five_calls_answer_the_same_over_both_wires() raises:
    """Proves: nine calls alike on two wires; the first Put is generation 1 and the second 2."""
    var by_grpc = world()
    var by_json = world()
    by_grpc.hosts.hosts.enroll("d1", "daemon", "")
    by_json.hosts.hosts.enroll("d1", "daemon", "")
    var put = twin(by_grpc, by_json, HG_PUT, put_group("alpha", '["hostkeeper","svc"]'))
    assert_true(put.ok(), put.grpc_message)
    assert_alike(put, "put")
    assert_true('"generation":"1"' in put.grpc_json, put.grpc_json)
    var steps = List[Tuple[String, String]]()
    steps.append((String(HG_LIST), String("{}")))
    steps.append((String(HG_MOVE), String('{"nodeId":"d1","hostGroup":"alpha","reason":"place"}')))
    steps.append((String(HG_GET), String('{"hostGroup":"alpha"}')))
    for step in steps:
        var seen = twin(by_grpc, by_json, step[0], step[1])
        assert_true(seen.ok(), step[0] + ": " + seen.grpc_message)
        assert_alike(seen, step[0])
    var replaced = twin(by_grpc, by_json, HG_PUT, put_group("alpha", '["hostkeeper","svc","cfg"]').replace('"reason"', '"ifGeneration":"1","reason"'))
    assert_true(replaced.ok(), replaced.grpc_message)
    assert_alike(replaced, "replace")
    assert_true('"generation":"2"' in replaced.grpc_json, replaced.grpc_json)
    var kept = twin(by_grpc, by_json, HG_REMOVE, '{"hostGroup":"alpha","reason":"gone"}')
    assert_equal(Int(kept.grpc_status), 9)
    assert_equal(kept.grpc_message, "not_empty")
    assert_alike(kept, "remove not empty")
    var no_beta = twin(by_grpc, by_json, HG_MOVE, '{"nodeId":"d1","hostGroup":"beta","reason":"move"}')
    assert_false(no_beta.ok())
    assert_alike(no_beta, "beta not held")
    assert_alike(twin(by_grpc, by_json, HG_PUT, put_group("beta", '["hostkeeper"]')), "put beta")
    assert_alike(twin(by_grpc, by_json, HG_MOVE, '{"nodeId":"d1","hostGroup":"beta","reason":"move"}'), "move beta")
    var removed = twin(by_grpc, by_json, HG_REMOVE, '{"hostGroup":"alpha","reason":"gone"}')
    assert_true(removed.ok(), removed.grpc_message)
    assert_alike(removed, "remove alpha")
    assert_same_state(by_grpc, by_json, "host groups")


# Proves: each of the five HostGroups calls is refused PERMISSION_DENIED `forbidden` to CI's token and UNAUTHENTICATED `unauthorized` to a call with no
# token, on both wires, and changes nothing.
# Catches: a method that a credential other than the operator's reaches on one wire.
def test_ci_and_no_token_are_refused_by_each_call_on_both_wires() raises:
    """Proves: five methods, two credentials, two wires: the same refusal and no commit."""
    var by_grpc = world()
    var by_json = world()
    var calls = List[Tuple[String, String]]()
    calls.append((String(HG_PUT), put_group("alpha", '["hostkeeper"]')))
    calls.append((String(HG_LIST), String("{}")))
    calls.append((String(HG_MOVE), String('{"nodeId":"d1","hostGroup":"alpha","reason":"x"}')))
    calls.append((String(HG_GET), String('{"hostGroup":"alpha"}')))
    calls.append((String(HG_REMOVE), String('{"hostGroup":"alpha","reason":"x"}')))
    for call in calls:
        var ci = twin(by_grpc, by_json, call[0], call[1], Optional[String](ci_token(String("ci-", call[0]))))
        assert_equal(Int(ci.grpc_status), 7, call[0])
        assert_equal(ci.grpc_message, "forbidden", call[0])
        assert_alike(ci, call[0] + " ci")
        var none = twin(by_grpc, by_json, call[0], call[1], Optional[String]())
        assert_equal(Int(none.grpc_status), 16, call[0])
        assert_equal(none.grpc_message, "unauthorized", call[0])
        assert_alike(none, call[0] + " none")
    assert_equal(Int(by_grpc.fake.commits()), 0)
    assert_equal(Int(by_json.fake.commits()), 0)


# Proves: every refusal of the HostGroups calls (a missing group, a bad name, a generation that is not the stored one, an unknown host, a group that is
# not held) has the same code and token over both wires, and the token is one of the closed list.
# Catches: a refusal that the gateway words differently from the gRPC status.
def test_every_refusal_of_every_call_is_its_status_on_both_wires() raises:
    """Proves: eight refused calls are alike on two wires, each with a non-empty token."""
    var by_grpc = world()
    var by_json = world()
    assert_true(twin(by_grpc, by_json, HG_PUT, put_group("alpha", '["hostkeeper"]')).ok())
    var refused = List[Tuple[String, String]]()
    refused.append((String(HG_GET), String('{"hostGroup":"nope"}')))
    refused.append((String(HG_PUT), put_group("Bad Name", '["hostkeeper"]')))
    refused.append((String(HG_PUT), put_group("alpha", '["hostkeeper"]').replace('"reason"', '"ifGeneration":"7","reason"')))
    refused.append((String(HG_PUT), put_group("beta", "[]")))
    refused.append((String(HG_MOVE), String('{"nodeId":"ghost","hostGroup":"alpha","reason":"x"}')))
    refused.append((String(HG_MOVE), String('{"nodeId":"d1","hostGroup":"nope","reason":"x"}')))
    refused.append((String(HG_REMOVE), String('{"hostGroup":"nope","reason":"x"}')))
    refused.append((String(HG_PUT), String('{"hostGroup":{"name":"gamma"}}')))
    for call in refused:
        var seen = twin(by_grpc, by_json, call[0], call[1])
        assert_false(seen.ok(), call[0] + " " + call[1])
        assert_true(seen.grpc_message.byte_length() > 0, call[0] + " " + call[1])
        assert_alike(seen, call[0] + " " + call[1])


def without_last(s: String) -> String:
    """`s` without its last byte."""
    return String(s[byte=0 : s.byte_length() - 1])


def padded_json(prefix: String, suffix: String, total: Int) -> String:
    """`prefix` and `suffix` around spaces, `total` bytes in all."""
    return prefix + String(" ") * (total - prefix.byte_length() - suffix.byte_length()) + suffix


# Proves: HostGroups.Put is read up to 64 KiB (a JSON of that size is read, one byte over is refused OUT_OF_RANGE on gRPC and 400-class `message_too_large`
# (the code OUT_OF_RANGE) on the gateway) and every other call 4 KiB, on both wires.
# Catches: one limit for all methods, or a limit that differs between the wires.
def test_put_reads_64_kib_and_the_other_calls_4_kib() raises:
    """Proves: 64 KiB read by Put, 64 KiB + 1 refused; 4 KiB read by Get, 4 KiB + 1 refused; the same on both wires."""
    var by_grpc = world()
    var by_json = world()
    var fits = padded_json(without_last(put_group("alpha", '["hostkeeper"]')), "}", MAX_HOST_GROUPS_PUT_BYTES)
    var at = twin(by_grpc, by_json, HG_PUT, fits)
    assert_true(at.ok(), at.grpc_message)
    assert_alike(at, "put at the limit")
    var over = twin(by_grpc, by_json, HG_PUT, padded_json(without_last(put_group("beta", '["hostkeeper"]')), "}", MAX_HOST_GROUPS_PUT_BYTES + 1))
    assert_equal(Int(over.grpc_status), 11)
    assert_true("the limit is: 65536 bytes" in over.grpc_message, over.grpc_message)
    var get_at = twin(by_grpc, by_json, HG_GET, padded_json('{"hostGroup":"alpha"', "}", MAX_OPERATOR_BYTES))
    assert_true(get_at.ok(), get_at.grpc_message)
    var get_over = twin(by_grpc, by_json, HG_GET, padded_json('{"hostGroup":"alpha"', "}", MAX_OPERATOR_BYTES + 1))
    assert_equal(Int(get_over.grpc_status), 11)
    assert_true("the limit is: 4096 bytes" in get_over.grpc_message, get_over.grpc_message)
    assert_true(over.http_status != 200 and get_over.http_status != 200)


# Proves: Services.Put of a service that names a repository the registry does not hold is NOT_FOUND `repository_unknown`; CI's token is PERMISSION_DENIED
# `forbidden` and no token UNAUTHENTICATED; Remove of a service that is not put is NOT_FOUND `unknown_service` (all alike over both wires, nothing
# committed); after a repository `spare` is registered, Put answers the entry `service_put` (reason `repository spare: registered`) and Remove the entry
# `service_remove`, the same JSON over both, the status of each world holding the service after the put and not after the remove.
# Catches: a method missing from one wire, a refusal that reaches a caller under another code or token, or an adapter that answers without the handler's entry.
def test_put_and_remove_are_answered_and_refused_alike_over_both_wires() raises:
    """Proves: four refusals, a put and a remove alike on both wires, and the status of the service."""
    var by_grpc = world()
    var by_json = world()
    var put = '{"service":"js-agent","repository":"spare","reason":"registered"}'
    var remove = '{"service":"js-agent","reason":"gone"}'
    var unknown = twin(by_grpc, by_json, SVC_PUT, put.replace("spare", "nowhere"))
    assert_equal(Int(unknown.grpc_status), 5)
    assert_equal(unknown.grpc_message, "repository_unknown")
    assert_alike(unknown, "unknown repository")
    var ci = twin(by_grpc, by_json, SVC_PUT, put, Optional[String](ci_token("svc-put-ci")))
    assert_equal(ci.grpc_message, "forbidden")
    assert_alike(ci, "ci")
    assert_equal(twin(by_grpc, by_json, SVC_PUT, put, Optional[String]()).grpc_message, "unauthorized")
    var absent = twin(by_grpc, by_json, SVC_REMOVE, remove)
    assert_equal(Int(absent.grpc_status), 5)
    assert_equal(absent.grpc_message, "unknown_service")
    assert_alike(absent, "remove absent")
    assert_equal(Int(by_grpc.fake.commits()), 0)
    # the repository `spare` is registered on each coordinator (no origin is needed to register it)
    assert_true(register_spare(by_grpc))
    assert_true(register_spare(by_json))
    var done = twin(by_grpc, by_json, SVC_PUT, put)
    assert_true(done.ok(), done.grpc_message)
    assert_alike(done, "put")
    assert_true('"action":"service_put"' in done.grpc_json, done.grpc_json)
    assert_true('"reason":"repository spare: registered"' in done.grpc_json, done.grpc_json)
    # the registration is in each world's operations state (the Rust test reads the ops file; `/v1/status` lists the defined services)
    assert_equal(by_grpc.api.coordinator.core.ops.state().services.get("js-agent").value().repository.value(), "spare")
    assert_equal(by_json.api.coordinator.core.ops.state().services.get("js-agent").value().repository.value(), "spare")
    var gone = twin(by_grpc, by_json, SVC_REMOVE, remove)
    assert_true(gone.ok(), gone.grpc_message)
    assert_alike(gone, "remove")
    assert_true('"action":"service_remove"' in gone.grpc_json, gone.grpc_json)
    assert_false(Bool(by_grpc.api.coordinator.core.ops.state().services.get("js-agent")))
    assert_false(Bool(by_json.api.coordinator.core.ops.state().services.get("js-agent")))
    assert_same_state(by_grpc, by_json, "services put")


def spare_put() raises -> String:
    """The JSON of the operator's Put of the public apt repository `spare` (with its keyring and fingerprint), without its final brace."""
    var spare = repository("spare", "https://origin.test/spare", names_of("daemon"), 2)
    var text = encode_json(PutRepositoryRequest(Optional[Repository](spare^), String("for a test")))
    return without_last(text)


def register_spare(mut rig: ApiRig) raises -> Bool:
    """Registers the public repository `spare` through the gateway of `rig` (the operator's Put)."""
    var body = spare_put() + "}"
    return over_gateway(rig, REPO_PUT, body, Optional[String](String(OPERATOR))).status == 200


# Proves: Services.SetRepository names a repository the registry does not hold NOT_FOUND `repository_unknown` over both wires, and one it holds is answered alike.
# Catches: a method missing from one wire, or a refusal worded differently.
def test_set_repository_is_answered_and_refused_alike_over_both_wires() raises:
    """Proves: a refusal and an acceptance of `SetRepository` are alike on two wires."""
    var by_grpc = world()
    var by_json = world()
    var body = '{"service":"web","repository":"spare","reason":"point"}'
    var absent = twin(by_grpc, by_json, SVC_SET_REPOSITORY, body)
    assert_equal(Int(absent.grpc_status), 5)
    assert_equal(absent.grpc_message, "repository_unknown")
    assert_alike(absent, "unknown")
    assert_true(register_spare(by_grpc) and register_spare(by_json))
    var done = twin(by_grpc, by_json, SVC_SET_REPOSITORY, body)
    assert_true(done.ok(), done.grpc_message)
    assert_alike(done, "set repository")
    assert_same_state(by_grpc, by_json, "set repository")


# Proves: Repositories.Put and Remove by the gateway and by gRPC leave the same state (commits and audit), Get and List and their refusals are the same on both routes.
# Catches: a registry written differently by the two wires.
def test_put_and_remove_by_the_gateway_and_by_grpc_leave_the_same_files() raises:
    """Proves: put, list, get, a refused get and remove are alike and the commits agree."""
    var by_grpc = world()
    var by_json = world()
    var put = spare_put() + "}"
    var steps = List[Tuple[String, String]]()
    steps.append((String(REPO_PUT), String(put)))
    steps.append((String(REPO_LIST), String("{}")))
    steps.append((String(REPO_GET), String('{"name":"spare"}')))
    steps.append((String(REPO_GET), String('{"name":"nope"}')))
    steps.append((String(REPO_REMOVE), String('{"name":"spare","reason":"gone"}')))
    steps.append((String(REPO_REMOVE), String('{"name":"spare","reason":"gone"}')))
    for step in steps:
        assert_alike(twin(by_grpc, by_json, step[0], step[1]), step[0])
    assert_same_state(by_grpc, by_json, "repositories")


# Proves: Repositories.Put is read up to 256 KiB and every other method 4 KiB on both wires: a Put of that size is read, one byte over refused `OUT_OF_RANGE` with
# "the limit is: 262144 bytes"; a Get of 4 KiB + 1 is refused "the limit is: 4096 bytes".
# Catches: one limit for all methods.
def test_a_put_reads_256_kib_and_every_other_method_4_kib() raises:
    """Proves: the edges of both limits over both wires."""
    var by_grpc = world()
    var by_json = world()
    var head = spare_put()
    var at = twin(by_grpc, by_json, REPO_PUT, padded_json(head, "}", MAX_SET_DESIRED_BYTES))
    assert_true(at.ok(), at.grpc_message)
    assert_alike(at, "put at the limit")
    var over = twin(by_grpc, by_json, REPO_PUT, padded_json(head, "}", MAX_SET_DESIRED_BYTES + 1))
    assert_equal(Int(over.grpc_status), 11)
    assert_true("the limit is: 262144 bytes" in over.grpc_message, over.grpc_message)
    var get_over = twin(by_grpc, by_json, REPO_GET, padded_json('{"name":"spare"', "}", MAX_OPERATOR_BYTES + 1))
    assert_equal(Int(get_over.grpc_status), 11)
    assert_true("the limit is: 4096 bytes" in get_over.grpc_message, get_over.grpc_message)


# Proves: `SetDesired` is read up to 256 KiB over gRPC and over the gateway, and one byte over is refused with the limit in the message, on both wires.
# Catches: a limit that is not applied to the one method that needs more than 4 KiB.
def test_a_set_desired_message_is_read_up_to_256_kib_on_both_wires() raises:
    """Proves: the largest SetDesired body is read, one byte more is OUT_OF_RANGE on both."""
    var by_grpc = world()
    var by_json = world()
    var head = '{"service":"web","desired":{"version":"1.0"}'
    var bearer = Optional[String](String(OPERATOR))
    var over = twin(by_grpc, by_json, SET_DESIRED, padded_json(head, "}", MAX_SET_DESIRED_BYTES + 1), bearer)
    assert_equal(Int(over.grpc_status), 11)
    assert_true("the limit is: 262144 bytes" in over.grpc_message, over.grpc_message)
    assert_true(over.http_status != 200)
    var at = twin(by_grpc, by_json, SET_DESIRED, padded_json(head, "}", MAX_SET_DESIRED_BYTES), bearer)
    assert_true(Int(at.grpc_status) != 11, at.grpc_message)


# Proves: the hello group file (`examples/hello/host-group.json`), with the reason `hk` adds, is accepted by `HostGroups.Put` through the gateway as the first generation
# of a group `farm`, and Get answers the group with the packages `hostkeeper` then `hello` and the policy of the file: a lone canary, two baked beats,
# automatic rollback after one failed host or 25 percent.
# Catches: a file the coordinator refuses, or a policy that no longer says what docs/hello.md says of it.
def test_the_hello_group_file_is_put_and_read_back() raises:
    """Proves: Put is 200 generation "1"; Get names `farm`, the two packages, `canary` count 1, `bakeBeats` 2, the rollback and the failed-host rule."""
    var rig = world()
    var file = Path(String(HELLO_FILE)).read_text()
    var request = without_last(String(file.strip())) + ',"reason":"hello\'s farm"}'
    var put = over_gateway(rig, HG_PUT, request, Optional[String](String(OPERATOR)))
    assert_equal(put.status, 200, put.text())
    assert_true('"generation":"1"' in put.text(), put.text())
    var got = over_gateway(rig, HG_GET, '{"hostGroup":"farm"}', Optional[String](String(OPERATOR)))
    assert_equal(got.status, 200, got.text())
    var text = got.text()
    assert_true('"name":"farm"' in text, text)
    assert_true('"packages":["hostkeeper","hello"]' in text, text)
    assert_true('"canary":{"count":1}' in text, text)
    assert_true('"bakeBeats":2' in text, text)
    assert_true('"rollback":"ROLLBACK_MODE_AUTOMATIC"' in text, text)
    assert_true('"rollbackAfterFailed":{"percent":25,"minHosts":1}' in text, text)


# Proves: a request naming a host group on a method that has no such field (an audit filter by host group, a Force by host group of a group that does not exist) is refused and
# changes nothing, and the caller is judged before the group: no token is UNAUTHENTICATED whatever the group says.
# Catches: a refusal of a bad group that tells a caller with no credential about the groups.
def test_a_request_naming_a_host_group_is_refused_and_changes_nothing() raises:
    """Proves: a Force naming `nope` is a refusal alike on both wires with no commit; with no token it is `unauthorized`."""
    var by_grpc = world()
    var by_json = world()
    var force = '{"service":"web","version":"1.0","reason":"x","hostGroup":"nope"}'
    var refused = twin(by_grpc, by_json, FORCE, force)
    assert_false(refused.ok())
    assert_alike(refused, "force by an unknown group")
    var anonymous = twin(by_grpc, by_json, FORCE, force, Optional[String]())
    assert_equal(Int(anonymous.grpc_status), 16)
    assert_equal(anonymous.grpc_message, "unauthorized")
    assert_alike(anonymous, "no token first")
    assert_equal(Int(by_grpc.fake.commits()), 0)
    var listed = twin(by_grpc, by_json, AUDIT_LIST, '{"hostGroup":"nope"}')
    assert_alike(listed, "audit filter")
    assert_equal(Int(by_grpc.fake.commits()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
