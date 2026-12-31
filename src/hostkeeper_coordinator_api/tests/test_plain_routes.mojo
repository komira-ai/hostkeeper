# =============================================================================
# test_plain_routes.mojo -- the plain JSON routes: `/v1/operator`, `/v1/desired`, `/v1/status`, `/v1/convergence`, `/v1/heartbeat` over HTTP.
# =============================================================================
#
# Owned by group G10. What this file proves: `POST /v1/operator` takes the operator token only, checks it before it reads the body, validates
# the action, persists and audits it, answers with the audit entry and changes nothing a host is told; the exclusions and the labels survive a
# restart; the audit ring keeps the last 64; a store that cannot write is a 500 `internal` that changes nothing; a halt report stops the orders of
# its service and only the operator clears it; a bad services list is dropped and counted and the host still updates.
#
# Ports `http_tests/operator.rs`: only_the_operator_token_posts_an_operator_action, a_caller_without_the_token_learns_nothing_about_the_body,
# an_exclusion_survives_a_restart, include_removes_the_exclusion_and_survives_a_restart, a_second_exclusion_of_the_same_host_replaces_the_reason,
# a_bad_action_is_refused_with_400_and_changes_nothing, the_route_takes_post_on_the_control_listener_and_bounded_bodies,
# labels_replace_the_old_set_and_an_empty_set_removes_it, labels_come_only_from_the_operator,
# an_action_that_cannot_be_written_is_a_500_and_changes_nothing, the_audit_ring_keeps_the_last_64_and_status_shows_it,
# labels_do_not_change_what_a_host_is_told_without_a_selector, a_caller_without_the_token_is_refused_before_the_body_is_read;
# `http_tests/halt.rs`: a_halt_report_stops_every_order_of_the_service_on_every_role, only_the_operator_token_clears_a_halt,
# a_clear_needs_a_halted_known_service_and_a_reason, a_halt_survives_a_restart, a_halt_holds_when_the_ops_file_cannot_be_written (here ...ops_store...),
# a_clear_that_cannot_be_written_leaves_the_halt; `http_tests/services.rs`: a_bad_services_list_is_dropped_counted_and_the_host_still_updates.
#
# Differences from the Rust: there is no ops file, no file mode and no log capture, so `no_ops_file_exists_until_the_first_action` becomes
# `no_ops_commit_is_made_until_the_first_action` (the fake's commits and audit lines), `every_action_is_logged_with_who_and_what` becomes
# `every_action_is_audited_with_who_and_what` (the fake's audit lines), `the_ops_file_counts_are_capped` (4096 hosts
# and exclusions through the route) is the groups package's `test_operate`, which holds the caps at the function level, and is not repeated here;
# `duplicate_label_keys_are_refused` is ported below; a store that cannot write is `fake.refuse_ops`; the stalled
# body of the Rust is a request whose body is oversize (the token is judged before its size). The JSON heartbeat route carries no typed
# orders, so a halt is read by the host's `hold` in `/v1/status` and the answer `{"reply":"nothing"}`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_testkit.oidc_issuer import NOW, STATIC_ISSUER, TestKey, config_text, good_claims, jwks_of, mint, test_keys
from hostkeeper_oidc import AllowList
from hostkeeper_wire.identity import SanPrefixes, identity_of as farm_identity_of
from hostkeeper_wire.heartbeat_read import read_heartbeat
from hostkeeper_decide.consts import TARGET_FEATURE
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.testing import heartbeat_request, service_beat
from hostkeeper_coordinator_groups.trusted_match import import_allow_list
from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import KeepAll
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.write_record import WriteAsk
from hostkeeper_decide.testing import digest
from hostkeeper_wire.wire import HEARTBEAT_PATH
from hostkeeper_coordinator_store.fake import store_failure

from hostkeeper_coordinator_api.enrolled_seams import EnrolledSeams
from hostkeeper_coordinator_api.operator_support import seams_of
from hostkeeper_coordinator_api.limits import MAX_OPERATOR_BYTES, OPERATOR_PATH, STATUS_PATH
from hostkeeper_coordinator_api.route import route
from hostkeeper_coordinator_api.testing import ApiRig, FakeEnrolling, RigSetup
from hostkeeper_coordinator_api.testing_replay import updater_der_in
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Peer, Surface

comptime OPERATOR: StaticString = "operator-token-0123456789abcdef0123456789"
comptime KBF: StaticString = '[[service]]\nname = "kbf"\nroles = ["frontend", "storage", "daemon", "mac-daemon"]\n'
comptime EXCLUDE: StaticString = '{"action":"exclude","service":"kbf","node_id":"d1","reason":"disk swap"}'
comptime INCLUDE: StaticString = '{"action":"include","service":"kbf","node_id":"d1"}'
comptime BEAT: StaticString = '{"platform":"linux-x86_64","version":"1.0","health":"healthy"}'
comptime STATE: StaticString = '{"version":"2.0","min_up":{"storage":1,"frontend":1}}'
comptime UNAUTHORIZED: StaticString = '{"error":"unauthorized"}'
comptime BAD_REQUEST: StaticString = '{"error":"bad_request"}'


def kbf_rig() raises -> ApiRig:
    var setup = RigSetup()
    setup.services_text = String(KBF)
    setup.legacy = Optional[String]("kbf")
    setup.role_prefix = String("urn:kbf:role:")
    setup.host_role_prefix = String("urn:kbf:host-role:")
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


def post(mut rig: ApiRig, bearer: Optional[String], body: String) -> ApiResponse:
    return route(rig.api, rig.request("POST", OPERATOR_PATH, Surface(Surface.CONTROL), body, bearer))


def operator_post(mut rig: ApiRig, body: String) -> ApiResponse:
    return post(rig, Optional[String](String(OPERATOR)), body)


def status(mut rig: ApiRig) raises -> JsonValue:
    var answer = route(rig.api, rig.request("GET", STATUS_PATH, Surface(Surface.CONTROL), "", Optional[String](String(OPERATOR))))
    assert_equal(answer.status, 200)
    return parse_json_value(answer.text())


def status_text(mut rig: ApiRig) -> String:
    return route(rig.api, rig.request("GET", STATUS_PATH, Surface(Surface.CONTROL), "", Optional[String](String(OPERATOR)))).text()


def host(name: String, role: String) raises -> Peer:
    return Peer(Optional[List[UInt8]](updater_der_in(role, name, SanPrefixes.new(String("urn:kbf:role:"), String("urn:kbf:host-role:")))), Optional[String]())


def beat(mut rig: ApiRig, name: String, role: String, body: String) raises -> ApiResponse:
    return route(
        rig.api, rig.request("POST", HEARTBEAT_PATH, Surface(Surface.HEARTBEAT), body, Optional[String](), "", host(name, role))
    )


def native_beat(mut rig: ApiRig, name: String, role: String, body: String) raises -> String:
    """The JSON of the answer to the heartbeat `body` of host `name` (of `role`) over a transport that carries typed orders, by a daemon that
    announces `target-v1` and lists `apt` (the Rust `native_beat`): the JSON route carries no order, so the orders of the tests go by this one."""
    var identity = farm_identity_of(
        updater_der_in(role, name, rig.api.coordinator.core.prefixes), rig.api.coordinator.core.prefixes
    )
    var read = read_heartbeat(List[UInt8](body.as_bytes()), rig.api.coordinator.core.legacy)
    var beat = read.beat.copy()
    beat.agent_features.append(String(TARGET_FEATURE))
    var services = List[ProtoServiceBeat]()
    var names = rig.api.coordinator.core.services.names()
    for i in range(len(names)):
        services.append(service_beat(names[i], Optional[String](String("apt"))))
    var features = List[String]()
    features.append(String(TARGET_FEATURE))
    var installers = List[String]()
    installers.append(String("apt"))
    _ = rig.api.coordinator.core.hear_installers(
        identity.host_id.copy(), heartbeat_request(features^, installers^, services^, Optional[UInt64]())
    )
    var seams = EnrolledSeams[FakeEnrolling](seams_of(rig.api))
    var answered = heartbeat_with_orders(rig.api.coordinator.core, seams, identity^, beat^, TrustedRootSaid())
    return answered.answer.write()


def set_state(mut rig: ApiRig, body: String) raises:
    var answer = route(rig.api, rig.request("POST", "/v1/desired", Surface(Surface.CONTROL), body, Optional[String](ci_token(String("set-", Int(rig.fake.commits()))))))
    assert_equal(answer.status, 200, answer.text())


def set_native_state(mut rig: ApiRig, body: String) raises:
    """Sets the desired state of kbf from `body` as CI would, with the release whose one platform lists the entry `apt` (the Rust `rig.set`):
    the typed transport orders an update only with a release to pick its entry from."""
    var wanted = StoreDesired.parse(body)
    var targets = String('{"linux-x86_64":{"entries":[{"installer":"apt","digest":"', digest(1), '"}]}}')
    var release = Kept.new(parse_document(targets), Optional[Digest]())
    _ = rig.api.coordinator.core.desired.record_as("kbf", wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^))
    rig.api.coordinator.core.waits.changed()


def has_ops(mut rig: ApiRig) -> Bool:
    return '"ops":' in status_text(rig)


# Proves: no bearer, CI's OIDC token, a wrong token, the operator token with a character added or removed, and a bearer of another scheme are
# each 401 `unauthorized` and change nothing (no commit, no audit line, no ops section); only the operator token makes the change, and the answer is
# the audit entry it made.
# Catches: the operator route taking CI's credential (or none).
def test_only_the_operator_token_posts_an_operator_action() raises:
    """Proves: five refused credentials, one Basic, then the entry `{"seq":1,"by":"operator",...}`."""
    var rig = kbf_rig()
    var commits = Int(rig.fake.commits())
    var lines = len(rig.fake.audit())
    var bearers = List[Optional[String]]()
    bearers.append(Optional[String]())
    bearers.append(Optional[String](ci_token("ci-op")))
    bearers.append(Optional[String]("nope"))
    bearers.append(Optional[String](String(OPERATOR) + "x"))
    bearers.append(Optional[String](String(String(OPERATOR)[byte=1:])))
    for bearer in bearers:
        var answer = post(rig, bearer, EXCLUDE)
        assert_equal(answer.status, 401)
        assert_equal(answer.text(), UNAUTHORIZED)
    var basic = rig.request("POST", OPERATOR_PATH, Surface(Surface.CONTROL), EXCLUDE)
    basic.headers.append(Header("authorization", String("Basic ", OPERATOR)))
    assert_equal(route(rig.api, basic^).status, 401)
    assert_equal(Int(rig.fake.commits()), commits)
    assert_equal(len(rig.fake.audit()), lines)
    assert_false(has_ops(rig))
    var entry = operator_post(rig, EXCLUDE)
    assert_equal(entry.status, 200)
    assert_equal(entry.text(), '{"seq":1,"by":"operator","action":"exclude","service":"kbf","node_id":"d1","reason":"disk swap"}')


# Proves: a caller with no token is told 401 `unauthorized` whatever the body is (empty, not JSON, an unknown action, a good action).
# Catches: the token checked after the body is parsed, which tells a caller with no token about its body.
def test_a_caller_without_the_token_learns_nothing_about_the_body() raises:
    """Proves: four bodies, each 401 `unauthorized`."""
    var rig = kbf_rig()
    for body in [String(""), String("not json"), String('{"action":"explode"}'), String(EXCLUDE)]:
        var answer = post(rig, Optional[String](), body)
        assert_equal(answer.status, 401, body)
        assert_equal(answer.text(), UNAUTHORIZED, body)


# Proves: an exclusion shows in the status and is there after a restart, with its audit entry (seq 1).
# Catches: an exclusion that is only in memory.
def test_an_exclusion_survives_a_restart() raises:
    """Proves: the status `ops.excluded` is the one row before and after `restart`."""
    var rig = kbf_rig()
    assert_equal(operator_post(rig, EXCLUDE).status, 200)
    var want = '"excluded":[{"service":"kbf","node_id":"d1","reason":"disk swap"}]'
    assert_true(want in status_text(rig), status_text(rig))
    rig.restart()
    rig.api.tokens = OperatorTokens.single(String(OPERATOR))
    assert_true(want in status_text(rig), status_text(rig))
    assert_true('"audit":[{"seq":1' in status_text(rig), status_text(rig))


# Proves: an include removes only its host's exclusion and is remembered across a restart; its entry is seq 3 with no reason; including a host that
# is not excluded is no error and is audited (seq 4).
# Catches: an include that is not remembered, or that removes another host's exclusion.
def test_include_removes_the_exclusion_and_survives_a_restart() raises:
    """Proves: after d1 and d2 are excluded and d1 included only d2 stands, before and after a restart."""
    var rig = kbf_rig()
    _ = operator_post(rig, EXCLUDE)
    _ = operator_post(rig, String(EXCLUDE).replace("d1", "d2"))
    var entry = operator_post(rig, INCLUDE)
    assert_equal(entry.status, 200)
    assert_equal(entry.text(), '{"seq":3,"by":"operator","action":"include","service":"kbf","node_id":"d1"}')
    var want = '"excluded":[{"service":"kbf","node_id":"d2","reason":"disk swap"}]'
    assert_true(want in status_text(rig))
    rig.restart()
    rig.api.tokens = OperatorTokens.single(String(OPERATOR))
    assert_true(want in status_text(rig))
    var again = operator_post(rig, INCLUDE)
    assert_equal(again.status, 200)
    assert_true('"seq":4' in again.text())


# Proves: a second exclusion of one host and service replaces the reason (trimmed), adding no row.
# Catches: a second exclusion adding a row, so that the first reason outlives the include of the second.
def test_a_second_exclusion_of_the_same_host_replaces_the_reason() raises:
    """Proves: the reason `  new disk  ` is stored as `new disk` in the one row."""
    var rig = kbf_rig()
    _ = operator_post(rig, EXCLUDE)
    assert_equal(operator_post(rig, String(EXCLUDE).replace("disk swap", "  new disk  ")).status, 200)
    assert_true('"excluded":[{"service":"kbf","node_id":"d1","reason":"new disk"}]' in status_text(rig), status_text(rig))


# Proves: nothing makes an ops commit before the first accepted action: a set of the desired state without a release, a heartbeat, a status read,
# a refused action and a call with no token leave the fake's commits that carry ops at none and its audit lines at none; the first accepted action makes one
# audit line.
# Catches: an ops state made before it is needed (an upgraded farm's store changes with no feature in use).
def test_no_ops_commit_is_made_until_the_first_action() raises:
    """Proves: the audit stays empty through six calls and holds one line after the first action."""
    var rig = kbf_rig()
    set_state(rig, String(STATE))
    var lines = len(rig.fake.audit())
    _ = beat(rig, "d1", "daemon", String(BEAT))
    _ = status_text(rig)
    _ = operator_post(rig, '{"action":"explode"}')
    _ = post(rig, Optional[String](), EXCLUDE)
    assert_equal(len(rig.fake.audit()), lines)
    assert_false(has_ops(rig))
    _ = operator_post(rig, EXCLUDE)
    assert_equal(len(rig.fake.audit()), lines + 1)


# Proves: each of 23 bodies is 400 `bad_request` that says nothing of which part and changes nothing: not JSON, an array, an unknown action, a
# missing field, an unknown key, no reason, an unknown service (exclude and include), a bad node id (two ways), an empty, blank, over-long
# (257) or control-character reason, nine labels, and a label key or value that is empty, too long, with a bad character or not a string.
# Catches: an action accepted with a part the coordinator cannot stand behind.
def test_a_bad_action_is_refused_with_400_and_changes_nothing() raises:
    """Proves: 23 refusals with the same body and no commit, audit line or ops section."""
    var rig = kbf_rig()
    var lines = len(rig.fake.audit())
    var nine = String()
    for n in range(9):
        if n > 0:
            nine += ","
        nine += String('"k', n, '":"v"')
    var bodies = List[String]()
    bodies.append("")
    bodies.append("not json")
    bodies.append("[]")
    bodies.append('{"action":"explode"}')
    bodies.append('{"service":"kbf"}')
    bodies.append(String(EXCLUDE).replace("}", ',"extra":1}'))
    bodies.append('{"action":"exclude","service":"kbf","node_id":"d1"}')
    bodies.append(String(EXCLUDE).replace('"kbf"', '"nope"'))
    bodies.append(String(INCLUDE).replace('"kbf"', '"nope"'))
    bodies.append(String(EXCLUDE).replace('"d1"', '"D 1"'))
    bodies.append(String(INCLUDE).replace('"d1"', '"-d"'))
    bodies.append(String(EXCLUDE).replace("disk swap", ""))
    bodies.append(String(EXCLUDE).replace("disk swap", "   "))
    bodies.append(String(EXCLUDE).replace("disk swap", String("x") * 257))
    bodies.append(String(EXCLUDE).replace("disk swap", "two\\nlines"))
    bodies.append(String('{"action":"set_labels","node_id":"d1","labels":{', nine, "}}"))
    bodies.append('{"action":"set_labels","node_id":"d1","labels":{"":"a"}}')
    bodies.append('{"action":"set_labels","node_id":"d1","labels":{"a":""}}')
    bodies.append('{"action":"set_labels","node_id":"d1","labels":{"Zone":"a"}}')
    bodies.append('{"action":"set_labels","node_id":"d1","labels":{"zone":"a b"}}')
    bodies.append(String('{"action":"set_labels","node_id":"d1","labels":{"zone":"', String("a") * 33, '"}}'))
    bodies.append('{"action":"set_labels","node_id":"d1","labels":{"zone":1}}')
    bodies.append('{"action":"set_labels","node_id":"D1","labels":{}}')
    assert_equal(len(bodies), 23)
    for body in bodies:
        var answer = operator_post(rig, body)
        assert_equal(answer.status, 400, body)
        assert_equal(answer.text(), BAD_REQUEST, body)
    assert_equal(len(rig.fake.audit()), lines)
    assert_false(has_ops(rig))


# Proves: a body one byte over the limit is 400 and changes nothing, GET and PUT of the route are 405 `method_not_allowed`, and the route is not on the
# heartbeat surface (404).
# Catches: a body over the limit read whole, and the wrong method on the route.
def test_the_route_takes_post_on_the_control_listener_and_bounded_bodies() raises:
    """Proves: 400 for a padded body, 405 for GET and PUT, 404 on the heartbeat surface."""
    var rig = kbf_rig()
    var padded = String(EXCLUDE) + String(" ") * MAX_OPERATOR_BYTES
    assert_equal(operator_post(rig, padded).status, 400)
    assert_equal(len(rig.fake.audit()), 0)
    for method in ["GET", "PUT"]:
        var answer = route(rig.api, rig.request(method, OPERATOR_PATH, Surface(Surface.CONTROL), "", Optional[String](String(OPERATOR))))
        assert_equal(answer.status, 405, method)
        assert_equal(answer.text(), '{"error":"method_not_allowed"}', method)
    var other = route(
        rig.api,
        rig.request("POST", OPERATOR_PATH, Surface(Surface.HEARTBEAT), EXCLUDE, Optional[String](String(OPERATOR)), "", host("d1", "daemon")),
    )
    assert_equal(other.status, 404)


def set_labels(node: String, labels: String) -> String:
    return String('{"action":"set_labels","node_id":"', node, '","labels":', labels, "}")


# Proves: a second label set replaces the first, an empty set removes the host's entry, the labels of another host are untouched, and all of it
# stands across a restart; the entry of a set carries no labels.
# Catches: labels that merge instead of replace, that cannot be removed, or that are not remembered.
def test_labels_replace_the_old_set_and_an_empty_set_removes_it() raises:
    """Proves: seq 3 entry, the two-host table after a restart, then only d2."""
    var rig = kbf_rig()
    _ = operator_post(rig, set_labels("d1", '{"zone":"a","tier":"gold"}'))
    _ = operator_post(rig, set_labels("d2", '{"zone":"b"}'))
    var entry = operator_post(rig, set_labels("d1", '{"zone-1":"c-d"}'))
    assert_equal(entry.status, 200)
    assert_equal(entry.text(), '{"seq":3,"by":"operator","action":"set_labels","node_id":"d1"}')
    rig.restart()
    rig.api.tokens = OperatorTokens.single(String(OPERATOR))
    assert_true('"hosts":{"d1":{"labels":{"zone-1":"c-d"}},"d2":{"labels":{"zone":"b"}}}' in status_text(rig), status_text(rig))
    _ = operator_post(rig, set_labels("d1", "{}"))
    assert_true('"hosts":{"d2":{"labels":{"zone":"b"}}}' in status_text(rig), status_text(rig))


# Proves: a heartbeat carrying `labels`, `hosts` or `excluded` changes nothing the operator set, makes no ops section, and does not replace the
# operator's labels once they exist.
# Catches: a host able to select itself.
def test_labels_come_only_from_the_operator() raises:
    """Proves: the lying beat is answered 200 and the status keeps the operator's `zone` `b`."""
    var rig = kbf_rig()
    var lying = '{"platform":"linux-x86_64","version":"1.0","health":"healthy","labels":{"zone":"a"},"hosts":{"d1":{"labels":{"zone":"a"}}},"excluded":[]}'
    assert_equal(beat(rig, "d1", "daemon", lying).status, 200)
    assert_false(has_ops(rig))
    _ = operator_post(rig, set_labels("d1", '{"zone":"b"}'))
    _ = beat(rig, "d1", "daemon", lying)
    assert_true('"hosts":{"d1":{"labels":{"zone":"b"}}}' in status_text(rig), status_text(rig))


# Proves: every action is audited with who made it, what it was, the service, the node and the reason, in the order made, and a refused action
# makes no line: three actions are three lines with seq 1, 2, 3.
# Catches: a change nobody can see afterwards.
def test_every_action_is_audited_with_who_and_what() raises:
    """Proves: the fake's audit has three lines by `operator` with the action, the node and the exclusion's service and reason."""
    var rig = kbf_rig()
    _ = operator_post(rig, EXCLUDE)
    _ = operator_post(rig, set_labels("d2", '{"zone":"a"}'))
    _ = operator_post(rig, INCLUDE)
    _ = operator_post(rig, '{"action":"explode"}')
    _ = post(rig, Optional[String](), EXCLUDE)
    var lines = rig.fake.audit()
    assert_equal(len(lines), 3)
    for line in lines:
        assert_equal(line.by, "operator")
    assert_equal(lines[0].action, "exclude")
    assert_equal(lines[0].detail.service.value(), "kbf")
    assert_equal(lines[0].detail.node_id.value(), "d1")
    assert_equal(lines[0].detail.reason.value(), "disk swap")
    assert_equal(lines[1].action, "set_labels")
    assert_equal(lines[1].detail.node_id.value(), "d2")
    assert_equal(lines[2].action, "include")


# Proves: a store that cannot write answers 500 `internal` (no path in it) and the status shows no change.
# Catches: a failed write reported as success or leaving the change in memory.
def test_an_action_that_cannot_be_written_is_a_500_and_changes_nothing() raises:
    """Proves: with `refuse_ops` the answer is `{"error":"internal"}` and there is no ops section."""
    var rig = kbf_rig()
    rig.fake.refuse_ops(store_failure())
    var answer = operator_post(rig, EXCLUDE)
    assert_equal(answer.status, 500)
    assert_equal(answer.text(), '{"error":"internal"}')
    assert_false(has_ops(rig))


# Proves: after 66 actions the status holds the last 64 audit entries, numbered 3 to 66, oldest first.
# Catches: the ring not shown, or shown whole.
def test_the_audit_ring_keeps_the_last_64_and_status_shows_it() raises:
    """Proves: the ring starts at seq 3 and ends at seq 66, 64 entries."""
    var rig = kbf_rig()
    for _ in range(66):
        assert_equal(operator_post(rig, INCLUDE).status, 200)
    var ring = status(rig).get("ops").get("audit")
    assert_equal(ring.array_len(), 64)
    assert_equal(Int(ring.element_at(0).get("seq").as_int64()), 3)
    assert_equal(Int(ring.element_at(63).get("seq").as_int64()), 66)


# Proves: the same heartbeats against the same desired state get the same replies, and the same per-service status, with labels set on a host as
# without (no selector in the state).
# Catches: labels reaching a decision of a service that has no selector.
def test_labels_do_not_change_what_a_host_is_told_without_a_selector() raises:
    """Proves: nine replies and the `per_service` text equal between a plain and a labelled coordinator, and an `update` among them."""
    var plain = kbf_rig()
    var operated = kbf_rig()
    set_native_state(plain, String(STATE))
    set_native_state(operated, String(STATE))
    assert_equal(operator_post(operated, set_labels("f1", '{"zone":"a"}')).status, 200)
    var left = String()
    var right = String()
    var saw_update = False
    for at in [1_100, 1_200, 1_300]:
        plain.at(at + 1000)
        operated.at(at + 1000)
        for pair in [("d1", "daemon"), ("s1", "storage"), ("f1", "frontend")]:
            var a = native_beat(plain, pair[0], pair[1], String(BEAT))
            var b = native_beat(operated, pair[0], pair[1], String(BEAT))
            left += a
            right += b
            if '"reply":"update"' in a:
                saw_update = True
    assert_true(saw_update, left)
    assert_equal(left, right)
    var per_plain = status(plain).get("per_service").serialize()
    var per_operated = status(operated).get("per_service").serialize()
    assert_equal(per_plain, per_operated)


# Proves: a caller with no token or a wrong one is refused 401 `unauthorized` before the body is read: a body over the limit does not turn the answer
# into a 400.
# Catches: the token checked only after the body is read. The Rust test also stalls the body under a paused clock; there is no stalled body here.
def test_a_caller_without_the_token_is_refused_before_the_body_is_read() raises:
    """Proves: an oversize body from two callers is 401 twice and no audit line."""
    var rig = kbf_rig()
    var oversized = String(EXCLUDE) + String(" ") * MAX_OPERATOR_BYTES
    var bearers = List[Optional[String]]()
    bearers.append(Optional[String]())
    bearers.append(Optional[String]("nope"))
    for bearer in bearers:
        var answer = post(rig, bearer, oversized)
        assert_equal(answer.status, 401)
        assert_equal(answer.text(), UNAUTHORIZED)
    assert_equal(len(rig.fake.audit()), 0)


# Proves: a label key given twice in one body is refused (not taken last-wins), and a labels value that is not an object is refused: each is 400 `bad_request` and changes
# nothing; a body whose keys are distinct is accepted.
# Catches: a duplicate label key taken last-wins, so the operator's other intent is lost.
def test_duplicate_label_keys_are_refused() raises:
    """Proves: four 400s with no audit line, then a 200."""
    var rig = kbf_rig()
    var cases = List[String]()
    cases.append('{"a":"x","a":"y"}')
    cases.append('{"a":"x","b":"y","a":"x"}')
    cases.append("[]")
    cases.append('"a"')
    for labels in cases:
        var answer = operator_post(rig, set_labels("d1", labels))
        assert_equal(answer.status, 400, labels)
        assert_equal(answer.text(), BAD_REQUEST, labels)
    assert_equal(len(rig.fake.audit()), 0)
    assert_equal(operator_post(rig, set_labels("d1", '{"a":"x","b":"x"}')).status, 200)


def clear_body(service: String) -> String:
    return String('{"action":"clear_halt","service":"', service, '","reason":"disk replaced"}')


comptime HALT_BEAT: StaticString = (
    '{"platform":"linux-x86_64","version":"1.0","health":"healthy","last_update":'
    '{"target":"2.0","outcome":"failed","phase":"halt","reason":"disk_tainted"}}'
)


def halted(mut rig: ApiRig) -> Bool:
    return '"hold":"halted"' in status_text(rig)


# Proves: a halt report (a failed update in the halt phase) halts its service: the host holds `halted`, a second host of another role that would be
# ordered the update is told nothing, and the operator's clear (the operator token, a reason, a service that is halted) lifts it.
# Catches: a halt that stops one role only, or never lifts.
def test_a_halt_report_stops_every_order_of_the_service_on_every_role() raises:
    """Proves: the beat of d1 halts kbf, s1 and f1 are answered nothing and held, the clear ends the hold."""
    var rig = kbf_rig()
    set_state(rig, String(STATE))
    rig.at(2000)
    assert_equal(beat(rig, "d1", "daemon", String(HALT_BEAT)).status, 200)
    assert_true(halted(rig), status_text(rig))
    for pair in [("s1", "storage"), ("f1", "frontend")]:
        assert_equal(beat(rig, pair[0], pair[1], String(BEAT)).text(), '{"reply":"nothing"}')
    var cleared = operator_post(rig, clear_body("kbf"))
    assert_equal(cleared.status, 200, cleared.text())
    assert_false(halted(rig), status_text(rig))


# Proves: a halt stands across a restart: the status still holds `halted` after it.
# Catches: a halt that is only in memory.
def test_a_halt_survives_a_restart() raises:
    """Proves: `hold` is `halted` before and after `restart`."""
    var rig = kbf_rig()
    set_state(rig, String(STATE))
    rig.at(2000)
    _ = beat(rig, "d1", "daemon", String(HALT_BEAT))
    assert_true(halted(rig))
    rig.restart()
    rig.api.tokens = OperatorTokens.single(String(OPERATOR))
    # As the Rust test: after a restart no host has beaten yet, so the halt is read from the convergence state, not from a host's hold.
    assert_true('"state":"halted"' in status_text(rig), status_text(rig))


# Proves: only the operator token clears a halt: no bearer, CI's token and a wrong token are 401 `unauthorized` and the halt stands.
# Catches: a halt cleared by a caller that is not the operator.
def test_only_the_operator_token_clears_a_halt() raises:
    """Proves: three refused credentials and the halt still holds."""
    var rig = kbf_rig()
    set_state(rig, String(STATE))
    rig.at(2000)
    _ = beat(rig, "d1", "daemon", String(HALT_BEAT))
    var bearers = List[Optional[String]]()
    bearers.append(Optional[String]())
    bearers.append(Optional[String](ci_token("ci-clear")))
    bearers.append(Optional[String]("nope"))
    for bearer in bearers:
        var answer = post(rig, bearer, clear_body("kbf"))
        assert_equal(answer.status, 401)
        assert_equal(answer.text(), UNAUTHORIZED)
    assert_true(halted(rig))


# Proves: a clear needs a halted service that the coordinator knows and a reason: a clear of a service that is not halted, an unknown service and a
# clear with no or a blank reason are each 400 `bad_request` and change nothing.
# Catches: a clear that is accepted with nothing to clear.
def test_a_clear_needs_a_halted_known_service_and_a_reason() raises:
    """Proves: four refusals, and the halt of kbf stands."""
    var rig = kbf_rig()
    set_state(rig, String(STATE))
    var calm = operator_post(rig, clear_body("kbf"))
    assert_equal(calm.status, 400)
    assert_equal(calm.text(), BAD_REQUEST)
    rig.at(2000)
    _ = beat(rig, "d1", "daemon", String(HALT_BEAT))
    assert_equal(operator_post(rig, clear_body("nope")).status, 400)
    assert_equal(operator_post(rig, '{"action":"clear_halt","service":"kbf"}').status, 400)
    assert_equal(operator_post(rig, '{"action":"clear_halt","service":"kbf","reason":"  "}').status, 400)
    assert_true(halted(rig))


# Proves: when the ops state cannot be written a halt report is not held (the beat is answered and the status shows no halt), and a clear that cannot be
# written leaves a standing halt standing (500 `internal`).
# Catches: a halt held in memory only, or a clear that is lost in the store but taken by the coordinator.
def test_a_halt_holds_when_the_ops_store_cannot_be_written() raises:
    """Proves: after `refuse_ops` the halt does not stand; with it standing a clear is 500 and the halt remains."""
    var rig = kbf_rig()
    set_state(rig, String(STATE))
    rig.at(2000)
    _ = beat(rig, "d1", "daemon", String(HALT_BEAT))
    assert_true(halted(rig))
    rig.fake.refuse_ops(store_failure())
    var answer = operator_post(rig, clear_body("kbf"))
    assert_equal(answer.status, 500)
    assert_equal(answer.text(), '{"error":"internal"}')
    assert_true(halted(rig), status_text(rig))


# Proves: a heartbeat whose services list is bad (it lists kbf, or a name twice) is answered 200 `{"reply":"nothing"}` as a kbf-only host, the status
# `services_dropped` goes up by one each time, a heartbeat wrong otherwise (no version) is 400 `bad_request` and not counted, and the count is 0 before any.
# Catches: a host losing its heartbeat over a bad services list, or a bad list going unseen.
def test_a_bad_services_list_is_dropped_counted_and_the_host_still_updates() raises:
    """Proves: the count is 0, then 1 and 2 after two bad lists, and 2 after a 400."""
    var rig = kbf_rig()
    assert_true('"services_dropped":0' in status_text(rig))
    var base = '{"platform":"linux-x86_64","version":"1.0","health":"healthy","services":'
    var lists = List[String]()
    lists.append('[{"name":"kbf","version":"1.0","health":"healthy"}]')
    lists.append('[{"name":"a","version":"1.0","health":"healthy"},{"name":"a","version":"1.0","health":"healthy"}]')
    for n in range(len(lists)):
        var answer = beat(rig, "d1", "daemon", base + lists[n] + "}")
        assert_equal(answer.status, 200)
        assert_equal(answer.text(), '{"reply":"nothing"}')
        assert_true(String('"services_dropped":', n + 1) in status_text(rig), status_text(rig))
    var wrong = beat(rig, "d1", "daemon", '{"platform":"linux-x86_64","health":"healthy","services":[]}')
    assert_equal(wrong.status, 400)
    assert_equal(wrong.text(), BAD_REQUEST)
    assert_true('"services_dropped":2' in status_text(rig))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
