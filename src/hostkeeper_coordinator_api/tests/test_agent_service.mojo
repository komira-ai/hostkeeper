# =============================================================================
# test_agent_service.mojo -- `hostkeeper.agent.v1.Coordinator` at the coordinator: what `Heartbeat` answers, how a heartbeat the
# coordinator cannot read or may not hear is refused, and how `Enroll`, `Poll` and `Renew` reach the enrollment or are told it
# is not there. Called as the listener's gRPC arm calls it (`agent_call`, with the peer's certificate), no socket.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/tests/ (the Rust name is the Mojo name unless a row says otherwise):
#
#   agent.rs       a_heartbeat_the_coordinator_cannot_read_is_invalid_heartbeat
#                  a_heartbeat_is_answered_with_the_order_and_the_features_the_decision_names
#                  the_adapter_refuses_a_call_the_router_did_not_admit
#                  enroll_poll_and_renew_without_enrollment_are_unavailable
#                  (the three tests of agent.rs that need a real enrollment, and heartbeat.rs
#                  `a_denied_host_is_refused_denied_and_a_retiring_one_is_heard_for_its_final_report`, are in `test_enrollment_port`)
#   heartbeat.rs   grpc_heartbeat_and_json_heartbeat_give_the_same_decision
#                  heartbeat_identity_comes_from_the_certificate_not_the_message
#                  a_heartbeat_without_an_updater_certificate_is_refused_unread      (the body-read flag is not portable: see the test)
#                  a_bad_optional_fact_is_dropped_alike_on_grpc_and_json
#   acks.rs        a_stored_verdict_is_acknowledged_alike_on_grpc_and_json
#                  an_agent_that_did_not_ask_is_acknowledged_nothing
#   facts.rs       a_grpc_heartbeat_is_answered_the_facts_until_the_daemon_reports_them
#   limits.rs      the_wire_and_proto_service_limits_are_one_constant
#                  a_service_list_over_the_limit_is_refused_on_grpc_and_json_alike
#                  (the other two limits tests are `test_grpc_route`'s: they frame a message and read the declared length)
#   new            an_oversize_message_is_out_of_range, an_unknown_agent_path_is_unimplemented
#
# Not ported here, and why: grpc/tests/restart.rs `a_service_that_stays_unready_is_answered_a_force_of_its_version_on_the_wire`,
# force.rs and install.rs ride on the fleet's decision (H9: test_readiness_restart, test_force_calls, test_install in
# hostkeeper_coordinator_fleet and _groups) and need a release manifest with a health URL; the route-level facts they pin (the order
# and its features reach the response) are the first two tests below and `test_heartbeat_route`. facts.rs
# `a_grpc_heartbeat_reports_the_generation_a_move_waits_for` reads the fleet's private `facts.awaits` (H9's test_facts_state).
# grpc/tests/host_health.rs is the health machinery of step H12.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import CertificateTemplate, P256PrivateKey, certificate_self_sign
from json import JsonValue, parse_json_bytes
from proto_codec import decode_proto, encode_proto

from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_coordinator_enrollment.testing import enroll_request
from hostkeeper_coordinator_groups.operate import operate_as
from hostkeeper_coordinator_store.audit import Named
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import KeepAll
from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.write_record import WriteAsk
from hostkeeper_decide.testing import KBF_ENTRY, digest
from hostkeeper_enrollment.testing import HostKey
from hostkeeper_proto.agent import (
    AgentInfo,
    CommitState,
    FailurePhase,
    FullDiskAccess,
    Health,
    HeartbeatRequest,
    HeartbeatResponse,
    Outcome,
    PollRequest,
    Platform,
    RenewRequest,
    ServiceBeat,
    StepRun,
    TrustedRootReason,
    UpdateResult,
    FailureClass,
    DeferredReport,
)

from hostkeeper_coordinator_api.agent import agent_call
from hostkeeper_coordinator_api.grpc_status import (
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_OK,
    GRPC_OUT_OF_RANGE,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAVAILABLE,
    GRPC_UNIMPLEMENTED,
    GrpcAnswer,
)
from hostkeeper_coordinator_api.heartbeat_route import heartbeat_answer
from hostkeeper_coordinator_api.testing import BareRig, RigSetup
from hostkeeper_coordinator_api.types import ApiResponse, Peer, Surface

comptime AGENT = "/hostkeeper.agent.v1.Coordinator/"
comptime HEARTBEAT = "/hostkeeper.agent.v1.Coordinator/Heartbeat"
comptime ENROLL = "/hostkeeper.agent.v1.Coordinator/Enroll"
comptime POLL = "/hostkeeper.agent.v1.Coordinator/Poll"
comptime RENEW = "/hostkeeper.agent.v1.Coordinator/Renew"
comptime SERVICES_TEXT = '[[service]]\nname = "other"\nroles = ["daemon"]\n'
comptime ANSWERED = "deferred-v1,halt-v1,force-rollback-v1,order-v1,target-v1,maintenance-v1,host-health-v1"
comptime AGREED = "deferred-v1,halt-v1,order-v1,target-v1"


# -- certificates ------------------------------------------------------------------------------


def _der(uris: List[String], dns: List[String]) raises -> List[UInt8]:
    """The DER of a self-signed client certificate with these names."""
    var template = CertificateTemplate(UInt64(1), Int64(1_700_000_000), Int64(1_800_000_000), String("test"))
    template.uri_names = uris.copy()
    template.dns_names = dns.copy()
    template.client_auth = True
    return certificate_self_sign(template, P256PrivateKey.generate())


def _updater(name: String, host_role: String) raises -> Peer:
    """The certificate of the farm's updater `name` whose host role is `host_role`."""
    var uris = List[String]()
    uris.append("urn:kbf:role:updater")
    uris.append("urn:kbf:host-role:" + host_role)
    var dns = List[String]()
    dns.append(name)
    return _peer_of(_der(uris, dns))


def _peer_of(der: List[UInt8]) -> Peer:
    return Peer(Optional[List[UInt8]](der.copy()), Optional[String]())


def _storage_node() raises -> Peer:
    var uris = List[String]()
    uris.append("urn:kbf:role:storage")
    uris.append("urn:kbf:host-role:storage")
    var dns = List[String]()
    dns.append("h1")
    return _peer_of(_der(uris, dns))


def _name_of(n: Int) -> String:
    """The name `s01` .. `s16` of the n-th extra service."""
    return String("s0", n) if n < 10 else String("s", n)


def _bytes(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


# -- the farm ----------------------------------------------------------------------------------


def _setup() -> RigSetup:
    var setup = RigSetup()
    setup.services_text = String(KBF_ENTRY) + "\n" + String(SERVICES_TEXT)
    setup.legacy = Optional[String]("kbf")
    setup.role_prefix = String("urn:kbf:role:")
    setup.host_role_prefix = String("urn:kbf:host-role:")
    return setup^


def _farm() raises -> BareRig:
    """A farm of `kbf` (the legacy service, wanting 2.0) and `other` (a daemon service wanting 3.0), CI having registered the package
    digest `1` x 64 for both versions, no enrollment, past its quiet start (the Rust `farm`)."""
    var rig = BareRig(_setup())
    for pair in [(String("kbf"), String("2.0")), (String("other"), String("3.0"))]:
        var wanted = StoreDesired.parse(
            String('{"version":"', pair[1], '","min_up":{"storage":0,"frontend":0}}')
        )
        var targets = String('{"linux-x86_64":{"entries":[{"installer":"apt","digest":"', digest(17), '"}]}}')
        var release = Kept.new(parse_document(targets), Optional[Digest]())
        _ = rig.api.coordinator.core.desired.record_as(
            pair[0], wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^)
        )
        rig.api.coordinator.core.waits.changed()
    rig.at(2000)
    return rig^


# -- messages ----------------------------------------------------------------------------------


def _beat(name: String, version: String, updating: Optional[String] = Optional[String]()) -> ServiceBeat:
    """A healthy entry of `name` at `version` that runs with `apt`."""
    return ServiceBeat(
        name.copy(),
        version.copy(),
        Health(Health.HEALTH_HEALTHY),
        None,
        updating.copy(),
        None,
        CommitState(CommitState.COMMIT_STATE_UNSPECIFIED),
        Dict[String, UInt64](),
        False,
        None,
        None,
        None,
        Optional[String]("apt"),
        None,
        None,
        None,
        None,
        None,
    )


def _request(
    agent: Optional[AgentInfo], features: List[String], var services: List[ServiceBeat], platform: Int
) -> HeartbeatRequest:
    var installers = List[String]()
    installers.append("apt")
    return HeartbeatRequest(
        Platform(platform),
        agent.copy(),
        features.copy(),
        services^,
        None,
        None,
        None,
        None,
        TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED),
        installers^,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_UNSPECIFIED),
        None,
        None,
    )


def _features(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def _legacy_beat(running: String, updating: Optional[String] = Optional[String]()) -> HeartbeatRequest:
    """The heartbeat of a host that runs kbf `running` and sends no agent: its `kbf` entry is the JSON top level."""
    var services = List[ServiceBeat]()
    var entry = _beat("kbf", running, updating)
    entry.installer = Optional[String]()
    services.append(entry^)
    return _request(Optional[AgentInfo](), List[String](), services^, Platform.PLATFORM_LINUX_X86_64)


@fieldwise_init
struct _Svc(Copyable, Movable):
    """One service of a heartbeat, healthy: `report` 0 plain, 1 the update to 2.0 halted, 2 it was declined for the host's moment."""

    var name: String
    var version: String
    var report: Int


def _announced() -> List[String]:
    return _features("order-v1", "halt-v1", "deferred-v1", "target-v1")


def _proto_message(services: List[_Svc]) -> HeartbeatRequest:
    """The heartbeat of an agent that announced the four features and lists `services`, as `Coordinator.Heartbeat` carries it."""
    var listed = List[ServiceBeat]()
    for i in range(len(services)):
        var entry = _beat(services[i].name, services[i].version)
        if services[i].report == 1:
            entry.last_update = Optional[UpdateResult](
                UpdateResult(
                    String("2.0"),
                    Outcome(Outcome.OUTCOME_FAILED),
                    FailurePhase(FailurePhase.FAILURE_PHASE_HALT),
                    FailureClass(FailureClass.FAILURE_CLASS_UNSPECIFIED),
                    String("disk_tainted"),
                    None,
                    None,
                    None,
                    False,
                    None,
                    List[String](),
                )
            )
        elif services[i].report == 2:
            entry.deferred = Optional[DeferredReport](DeferredReport(String("2.0"), String("drain_bound"), UInt64(300)))
        listed.append(entry^)
    return _request(
        Optional[AgentInfo](AgentInfo(String("hostkeeper-daemon"), String("1.0"))),
        _announced(),
        listed^,
        Platform.PLATFORM_LINUX_X86_64,
    )


def _json_text(services: List[_Svc]) -> String:
    """The same heartbeat as `_proto_message`, as the daemon's JSON link sends it: the agent is the top level."""
    var listed = String()
    for i in range(len(services)):
        if i > 0:
            listed += ","
        listed += String('{"name":"', services[i].name, '","version":"', services[i].version, '","health":"healthy"')
        if services[i].report == 1:
            listed += ',"last_update":{"target":"2.0","outcome":"failed","phase":"halt","reason":"disk_tainted"}'
        elif services[i].report == 2:
            listed += ',"deferred":{"target":"2.0","reason":"drain_bound","retry_after_secs":300}'
        listed += "}"
    return String(
        '{"platform":"linux-x86_64","version":"1.0","health":"healthy","services":[',
        listed,
        '],"agent_features":["order-v1","halt-v1","deferred-v1","target-v1"],',
        '"agent":{"name":"hostkeeper-daemon","version":"1.0"}}',
    )


# -- calls -------------------------------------------------------------------------------------


def _call(mut rig: BareRig, peer: Peer, path: String, message: List[UInt8]) -> GrpcAnswer:
    return agent_call(rig.api, path, peer, Span(message))


def _beat_over_grpc(mut rig: BareRig, peer: Peer, request: HeartbeatRequest) raises -> GrpcAnswer:
    return _call(rig, peer, String(HEARTBEAT), encode_proto(request))


def _beat_over_json(mut rig: BareRig, peer: Peer, body: String) -> ApiResponse:
    var request = rig.request("POST", "/v1/heartbeat", Surface(Surface.HEARTBEAT), body, peer=peer.copy())
    return heartbeat_answer(rig.api, request^)


def _response(answer: GrpcAnswer) raises -> HeartbeatResponse:
    assert_equal(answer.status.code, GRPC_OK)
    return decode_proto[HeartbeatResponse](answer.body.copy())


def _heard_hosts(rig: BareRig) -> List[String]:
    """The ids of the hosts the coordinator has heard from, sorted."""
    var ids = rig.api.coordinator.core.fleet_state().fleet.node_ids()
    var out = List[String]()
    for i in range(len(ids)):
        out.append(ids[i].as_str())
    for i in range(1, len(out)):
        var j = i
        while j > 0 and out[j - 1] > out[j]:
            var held = out[j - 1]
            out[j - 1] = out[j]
            out[j] = held
            j -= 1
    return out^


def _joined(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    return out^


# -- the decision both transports share --------------------------------------------------------


@fieldwise_init
struct _Heard(Copyable, Movable):
    """What the coordinator decided for a heartbeat, in the terms both transports share."""

    var refused: Bool
    var service: String
    """The service of the update ordered; empty: none."""
    var version: String
    var order_id: String
    var order_try: UInt64
    var package_digest: String
    var features: String
    """The features answered, joined with commas, in answer order."""
    var halts: String
    """The clear generations, `name=n` sorted and joined with commas."""


def _halts_text(var pairs: List[String]) -> String:
    for i in range(1, len(pairs)):
        var j = i
        while j > 0 and pairs[j - 1] > pairs[j]:
            var held = pairs[j - 1]
            pairs[j - 1] = pairs[j]
            pairs[j] = held
            j -= 1
    return _joined(pairs)


def _heard_json(response: ApiResponse) raises -> _Heard:
    if response.status == 400:
        assert_equal(response.text(), '{"error":"bad_request"}')
        return _Heard(True, String(), String(), String(), UInt64(0), String(), String(), String())
    assert_equal(response.status, 200)
    var body = parse_json_bytes(response.body)
    var service = String()
    var version = String()
    var order_id = String()
    var order_try = UInt64(0)
    var package_digest = String()
    if body.get("reply").as_string() == "update":
        service = body.get("service").as_string()
        version = body.get("version").as_string()
        order_id = body.get("order_id").as_string()
        order_try = body.get("order_try").as_uint64()
        package_digest = body.get("package_digest").as_string()
    else:
        assert_equal(body.get("reply").as_string(), "nothing")
    var features = List[String]()
    if body.has("features"):
        var listed = body.get("features")
        for i in range(listed.array_len()):
            features.append(listed.element_at(i).as_string())
    var halts = List[String]()
    if body.has("halts"):
        var held = body.get("halts")
        for i in range(held.num_members()):
            halts.append(String(held.key_at(i), "=", held.value_at(i).as_uint64()))
    return _Heard(False, service, version, order_id, order_try, package_digest, _joined(features), _halts_text(halts^))


def _heard_proto(answer: GrpcAnswer) raises -> _Heard:
    if answer.status.code == GRPC_INVALID_ARGUMENT:
        assert_equal(answer.status.message, "invalid_heartbeat")
        return _Heard(True, String(), String(), String(), UInt64(0), String(), String(), String())
    var response = _response(answer)
    var service = String()
    var version = String()
    var order_id = String()
    var order_try = UInt64(0)
    var package_digest = String()
    if response.order:
        var order = response.order.value().copy()
        assert_true(Bool(order.update), "the order is an update")
        service = order.update.value().service
        version = order.update.value().version
        order_id = order.order_id
        order_try = order.try_
        package_digest = order.update.value().package_digest
    var halts = List[String]()
    for item in response.halt_generations.items():
        halts.append(String(item.key, "=", item.value))
    return _Heard(
        False, service, version, order_id, order_try, package_digest, _joined(response.features), _halts_text(halts^)
    )


def _without_update(heard: _Heard) -> _Heard:
    """The same decision with no update and without `force-rollback-v1`, `maintenance-v1` and `host-health-v1`: what the JSON
    route, which carries no order and offers no feature a heartbeat did not name, says of it."""
    if heard.refused:
        return heard.copy()
    var kept = List[String]()
    var words = heard.features.split(",")
    for i in range(len(words)):
        var word = String(words[i])
        if word != "" and word != "maintenance-v1" and word != "host-health-v1" and word != "force-rollback-v1":
            kept.append(word)
    return _Heard(False, String(), String(), String(), UInt64(0), String(), _joined(kept), heard.halts)


@fieldwise_init
struct _Step(Copyable, Movable):
    """One step of a case: `clear` is the operator clearing the halt of kbf; else the host `host` of the host role `role` sends the
    services and the decision is `want_update` (`service/version`, empty: none), the halts `want_halts`, or a refusal."""

    var clear: Bool
    var host: String
    var role: String
    var services: List[_Svc]
    var refused: Bool
    var want_update: String
    var want_halts: String


def _beat_step(host: String, role: String, var services: List[_Svc], want_update: String, want_halts: String = "") -> _Step:
    return _Step(False, host, role, services^, False, want_update, want_halts)


def _clear_halt(mut rig: BareRig) raises:
    var no_seams = NoSeams()
    _ = operate_as(
        rig.api.coordinator,
        no_seams,
        Named(String("operator")),
        String('{"action":"clear_halt","service":"kbf","reason":"disk replaced"}'),
    )


def _run(name: String, steps: List[_Step]) raises:
    """Runs the steps of a case on two farms in the same state, one told over `POST /v1/heartbeat` and one over
    `Coordinator.Heartbeat`: the decisions are equal but for the update, which the JSON route never carries."""
    var over_json = _farm()
    var over_grpc = _farm()
    for n in range(len(steps)):
        var label = String(name, ", step ", n)
        if steps[n].clear:
            _clear_halt(over_json)
            _clear_halt(over_grpc)
            continue
        var who = _updater(steps[n].host, steps[n].role)
        var told_json = _heard_json(_beat_over_json(over_json, who, _json_text(steps[n].services)))
        var told_grpc = _heard_proto(_beat_over_grpc(over_grpc, who, _proto_message(steps[n].services)))
        var plain = _without_update(told_grpc)
        assert_equal(told_json.refused, plain.refused, label + ": JSON and gRPC disagree on the refusal")
        assert_equal(told_json.features, plain.features, label + ": the features")
        assert_equal(told_json.halts, plain.halts, label + ": the clear generations")
        assert_equal(told_json.service, "", label + ": the JSON route carries no order")
        assert_equal(told_grpc.refused, steps[n].refused, label + ": the refusal")
        if steps[n].refused:
            continue
        assert_equal(String(told_grpc.service, "/", told_grpc.version) if told_grpc.service != "" else String(), steps[n].want_update, label + ": the update")
        if told_grpc.service != "":
            assert_equal(told_grpc.package_digest, digest(17), label + ": the digest")
            assert_equal(told_grpc.order_try, UInt64(1), label + ": the try")
            assert_true(told_grpc.order_id.startswith("update-"), label)
        assert_equal(told_grpc.halts, steps[n].want_halts, label + ": the halts")
        assert_equal(told_grpc.features, String(ANSWERED), label + ": the features")
        assert_equal(
            _without_update(told_grpc).features, String(AGREED), label + ": the features agreed, as the JSON route answers them"
        )


def _case(var step: _Step) -> List[_Step]:
    var out = List[_Step]()
    out.append(step^)
    return out^


def _svcs(name: String, version: String, report: Int = 0) -> List[_Svc]:
    var out = List[_Svc]()
    out.append(_Svc(name, version, report))
    return out^


def test_grpc_heartbeat_and_json_heartbeat_give_the_same_decision() raises:
    """Proves: the facts of a heartbeat decide the same whichever way they are sent (up to date, behind, deferral, halted, halt cleared, a role the service runs on, one it does not, a list over the limit): the same features and clear generations, the update only over gRPC."""
    _run("up-to-date", _case(_beat_step("d1", "daemon", _svcs("kbf", "2.0"), "")))
    _run("behind", _case(_beat_step("d1", "daemon", _svcs("kbf", "1.0"), "kbf/2.0")))
    _run("deferral", _case(_beat_step("d1", "daemon", _svcs("kbf", "1.0", 2), "")))

    var halted = _case(_beat_step("d1", "daemon", _svcs("kbf", "1.0", 1), ""))
    halted.append(_beat_step("d2", "daemon", _svcs("kbf", "1.0"), ""))
    _run("halted", halted)

    var cleared = _case(_beat_step("d1", "daemon", _svcs("kbf", "1.0", 1), ""))
    cleared.append(_Step(True, String(), String(), List[_Svc](), False, String(), String()))
    cleared.append(_beat_step("d2", "daemon", _svcs("kbf", "1.0"), "kbf/2.0", "kbf=1"))
    _run("halt-cleared", cleared)

    _run("role-matches", _case(_beat_step("d1", "daemon", _svcs("other", "1.0"), "other/3.0")))
    _run("role-does-not-match", _case(_beat_step("s1", "storage", _svcs("other", "1.0"), "")))

    var too_many = _svcs("kbf", "1.0")
    for n in range(1, 17):
        too_many.append(_Svc(_name_of(n), String("1.0"), 0))
    assert_equal(len(too_many), 17)
    _run("service-list-over-the-limit", _case(_Step(False, String("d1"), String("daemon"), too_many^, True, String(), String())))


def test_heartbeat_identity_comes_from_the_certificate_not_the_message() raises:
    """Proves: a message that names other hosts (an agent, a service and unknown fields numbered where a host id could be) is recorded under the host and role of the certificate, once per certificate, with nothing dropped."""
    var rig = _farm()
    var message = _legacy_beat("1.0")
    message.agent = Optional[AgentInfo](AgentInfo(String("frontend-1"), String("1.0")))
    message.services.append(_beat("frontend-1", "1.0"))
    var bytes = encode_proto(message)
    # Strings in fields 40 and 41, which the message does not define.
    bytes.append(0xC2)
    bytes.append(0x02)
    bytes.append(10)
    bytes.extend(_bytes("frontend-1"))
    bytes.append(0xCA)
    bytes.append(0x02)
    bytes.append(8)
    bytes.extend(_bytes("frontend"))
    var roles = List[Tuple[String, String]]()
    roles.append((String("real-host"), String("storage")))
    roles.append((String("other-host"), String("daemon")))
    for i in range(len(roles)):
        var answer = _call(rig, _updater(roles[i][0], roles[i][1]), String(HEARTBEAT), bytes.copy())
        assert_equal(answer.status.code, GRPC_OK)
        assert_equal(answer.status.message, "")
    assert_equal(_joined(_heard_hosts(rig)), "other-host,real-host")
    assert_equal(rig.api.coordinator.core.services_dropped(), UInt64(0))


def test_a_heartbeat_without_an_updater_certificate_is_refused_unread() raises:
    """Proves: no certificate, a storage node's certificate and bytes that are no certificate are each refused PERMISSION_DENIED `forbidden` before the message is decoded (the body is not even a protobuf), and no host is noted."""
    var rig = _farm()
    var strangers = List[Peer]()
    strangers.append(Peer())
    strangers.append(_storage_node())
    strangers.append(Peer(Optional[List[UInt8]](_bytes("not DER")), Optional[String]()))
    # A body that is no protobuf: a refusal that read it would be INVALID_ARGUMENT or INTERNAL, not `forbidden`.
    var unreadable = List[UInt8]()
    unreadable.append(0xFF)
    unreadable.append(0xFF)
    unreadable.append(0xFF)
    for i in range(len(strangers)):
        var answer = _call(rig, strangers[i], String(HEARTBEAT), unreadable.copy())
        assert_equal(answer.status.code, GRPC_PERMISSION_DENIED)
        assert_equal(answer.status.message, "forbidden")
        assert_equal(len(answer.body), 0)
    assert_equal(len(_heard_hosts(rig)), 0)
    assert_equal(rig.api.coordinator.core.services_dropped(), UInt64(0))


def test_a_bad_optional_fact_is_dropped_alike_on_grpc_and_json() raises:
    """Proves: a step with no name, over JSON and over gRPC, is answered and counts one `step` on each farm, and a service entry with no health drops the `services` list, not the heartbeat, on each."""
    var over_json = _farm()
    var over_grpc = _farm()
    var who = _updater("d1", "daemon")

    var json_body = String(
        '{"platform":"linux-x86_64","version":"1.0","health":"healthy","step":{"name":"","attempt":1},'
        '"services":[{"name":"other","version":"1.0"}]}'
    )
    assert_equal(_beat_over_json(over_json, who, json_body).status, 200)

    var message = _legacy_beat("1.0")
    message.services[0].step = Optional[StepRun](StepRun(String(), UInt32(1), None))
    var unhealthy = _beat("other", "1.0")
    unhealthy.health = Health(Health.HEALTH_UNSPECIFIED)
    message.services.append(unhealthy^)
    var answer = _beat_over_grpc(over_grpc, who, message)
    assert_equal(answer.status.code, GRPC_OK)
    assert_equal(answer.status.message, "")

    assert_equal(over_json.api.coordinator.core.services_dropped(), UInt64(1))
    assert_equal(over_grpc.api.coordinator.core.services_dropped(), UInt64(1))
    assert_equal(over_json.api.coordinator.core.extras_dropped("step"), UInt64(1))
    assert_equal(over_grpc.api.coordinator.core.extras_dropped("step"), UInt64(1))
    assert_equal(over_json.api.coordinator.core.extras_counts().__len__(), 1)
    assert_equal(over_grpc.api.coordinator.core.extras_counts().__len__(), 1)


def test_a_heartbeat_the_coordinator_cannot_read_is_invalid_heartbeat() raises:
    """Proves: a message with no platform, and an order-v1 agent whose service has a name that is no name, are refused INVALID_ARGUMENT `invalid_heartbeat` with no body, and no host is noted."""
    var rig = _farm()
    var who = _updater("d1", "daemon")
    var no_platform = _request(Optional[AgentInfo](), List[String](), List[ServiceBeat](), Platform.PLATFORM_UNSPECIFIED)
    var answer = _beat_over_grpc(rig, who, no_platform)
    assert_equal(answer.status.code, GRPC_INVALID_ARGUMENT)
    assert_equal(answer.status.message, "invalid_heartbeat")
    assert_equal(len(answer.body), 0)

    var bad_service = _request(
        Optional[AgentInfo](AgentInfo(String("hostkeeper-daemon"), String("1.0"))),
        _features("order-v1"),
        List[ServiceBeat](),
        Platform.PLATFORM_LINUX_ARM64,
    )
    bad_service.services.append(_beat("Not A Name", "1.0"))
    var refused = _beat_over_grpc(rig, who, bad_service)
    assert_equal(refused.status.code, GRPC_INVALID_ARGUMENT)
    assert_equal(refused.status.message, "invalid_heartbeat")
    assert_equal(len(_heard_hosts(rig)), 0)


def test_a_heartbeat_is_answered_with_the_order_and_the_features_the_decision_names() raises:
    """Proves: an order-v1 agent is answered the update order of the decision (service, version, try, order id, digest, the entry picked for the host) and the features offered to it, and a plain legacy beat of an up to date host is answered the empty response."""
    var rig = _farm()
    var who = _updater("d1", "daemon")
    var running = _beat("kbf", "1.0")
    var announced = _request(
        Optional[AgentInfo](AgentInfo(String("hostkeeper-daemon"), String("1.0"))),
        _features("order-v1", "unknown-v9", "target-v1"),
        List[ServiceBeat](),
        Platform.PLATFORM_LINUX_ARM64,
    )
    announced.services.append(running^)
    # The farm's role entry is a Linux x86_64 release: the host says its platform.
    announced.platform = Platform(Platform.PLATFORM_LINUX_X86_64)
    var response = _response(_beat_over_grpc(rig, who, announced))
    assert_equal(
        _joined(response.features), "force-rollback-v1,order-v1,target-v1,maintenance-v1,host-health-v1"
    )
    var order = response.order.value().copy()
    assert_equal(order.try_, UInt64(1))
    assert_true(order.order_id.startswith("update-"))
    var update = order.update.value().copy()
    assert_equal(update.service, "kbf")
    assert_equal(update.version, "2.0")
    assert_equal(update.package_digest, digest(17))
    assert_equal(update.target.value().installer, "apt")

    var plain = _response(_beat_over_grpc(rig, _updater("d2", "daemon"), _legacy_beat("2.0")))
    assert_false(Bool(plain.order))
    assert_equal(len(plain.features), 0)
    assert_equal(len(plain.acks), 0)
    assert_equal(len(plain.halt_generations), 0)
    assert_false(Bool(plain.facts))


def test_the_adapter_refuses_a_call_the_router_did_not_admit() raises:
    """Proves: a Heartbeat that reaches the adapter without a certificate, or with one that names no updater, is refused `forbidden` and notes no host, and a Renew with no certificate recorded on a coordinator with no enrollment is UNAVAILABLE with no message."""
    var rig = _farm()
    var message = encode_proto(_legacy_beat("1.0"))
    var none = _call(rig, Peer(), String(HEARTBEAT), message.copy())
    assert_equal(none.status.code, GRPC_PERMISSION_DENIED)
    assert_equal(none.status.message, "forbidden")
    var wrong = _call(rig, _storage_node(), String(HEARTBEAT), message.copy())
    assert_equal(wrong.status.code, GRPC_PERMISSION_DENIED)
    assert_equal(wrong.status.message, "forbidden")
    assert_equal(len(_heard_hosts(rig)), 0)
    var renewed = _call(rig, Peer(), String(RENEW), encode_proto(RenewRequest(List[UInt8]())))
    assert_equal(renewed.status.code, GRPC_UNAVAILABLE)
    assert_equal(renewed.status.message, "")


def test_enroll_poll_and_renew_without_enrollment_are_unavailable() raises:
    """Proves: a coordinator without enrollment answers Enroll, Poll and Renew UNAVAILABLE with no message and no body, whoever calls and whatever they send."""
    var rig = _farm()
    var key = HostKey.new()
    var messages = List[List[UInt8]]()
    messages.append(encode_proto(enroll_request(key, "machine-1")))
    messages.append(encode_proto(PollRequest(String(), List[UInt8](), List[UInt8]())))
    messages.append(encode_proto(RenewRequest(List[UInt8]())))
    var paths = List[String]()
    paths.append(String(ENROLL))
    paths.append(String(POLL))
    paths.append(String(RENEW))
    var callers = List[Peer]()
    callers.append(Peer())
    callers.append(_updater("d1", "daemon"))
    for c in range(len(callers)):
        for i in range(len(paths)):
            var answer = _call(rig, callers[c], paths[i], messages[i].copy())
            assert_equal(answer.status.code, GRPC_UNAVAILABLE, paths[i])
            assert_equal(answer.status.message, "", paths[i])
            assert_equal(len(answer.body), 0, paths[i])


def test_an_unknown_agent_path_is_unimplemented() raises:
    """Proves: an agent path that is none of the four methods is answered UNIMPLEMENTED with no message."""
    var rig = _farm()
    var answer = _call(rig, _updater("d1", "daemon"), String(AGENT) + "Nope", List[UInt8]())
    assert_equal(answer.status.code, GRPC_UNIMPLEMENTED)
    assert_equal(answer.status.message, "")
    assert_equal(len(answer.body), 0)


def test_an_oversize_message_is_out_of_range() raises:
    """Proves: a heartbeat message of 16385 bytes is refused OUT_OF_RANGE naming `the limit is: 16384 bytes`, one of 8193 bytes to Enroll, Poll or Renew names `the limit is: 8192 bytes`, and a message at the limit is read."""
    var rig = _farm()
    var who = _updater("d1", "daemon")
    var padded = encode_proto(_legacy_beat("2.0"))
    # Unknown field 2047, length-delimited (tag bytes 0xfa 0x7f), a padding that is skipped when read.
    var at_limit = _padded(padded, 16384)
    var over = _padded(padded, 16385)
    assert_equal(len(at_limit), 16384)
    assert_equal(len(over), 16385)
    assert_equal(_call(rig, who, String(HEARTBEAT), at_limit^).status.code, GRPC_OK)
    var refused = _call(rig, who, String(HEARTBEAT), over^)
    assert_equal(refused.status.code, GRPC_OUT_OF_RANGE)
    assert_true("the limit is: 16384 bytes" in refused.status.message)
    assert_equal(len(refused.body), 0)
    var small = List[UInt8](length=8193, fill=0)
    var paths = List[String]()
    paths.append(String(ENROLL))
    paths.append(String(POLL))
    paths.append(String(RENEW))
    for i in range(len(paths)):
        var answer = _call(rig, who, paths[i], small.copy())
        assert_equal(answer.status.code, GRPC_OUT_OF_RANGE, paths[i])
        assert_true("the limit is: 8192 bytes" in answer.status.message, paths[i])


def _varint(value: Int) -> List[UInt8]:
    var out = List[UInt8]()
    var rest = value
    while rest >= 128:
        out.append(UInt8((rest % 128) + 128))
        rest //= 128
    out.append(UInt8(rest))
    return out^


def _padded(message: List[UInt8], total: Int) -> List[UInt8]:
    """`message` followed by one unknown length-delimited field (2047) that brings it to `total` bytes."""
    var out = message.copy()
    var room = total - len(message)
    # tag (2 bytes) + length varint (1 to 3 bytes) + payload
    var length = room - 3
    if len(_varint(length)) != 1:
        length = room - 2 - len(_varint(room - 2 - 2))
    out.append(0xFA)
    out.append(0x7F)
    var written = _varint(length)
    out.extend(written.copy())
    out.extend(List[UInt8](length=length, fill=0))
    return out^


def test_the_wire_and_proto_service_limits_are_one_constant() raises:
    """Proves: a heartbeat of 16 services is answered on both transports and one of 17 is refused on both, so the proto and JSON limits are one constant."""
    var at_limit = _svcs("kbf", "2.0")
    for n in range(1, 16):
        at_limit.append(_Svc(_name_of(n), String("1.0"), 0))
    assert_equal(len(at_limit), 16)
    var over = at_limit.copy()
    over.append(_Svc(String("s16"), String("1.0"), 0))
    var json_rig = _farm()
    var grpc_rig = _farm()
    var who = _updater("d1", "daemon")
    assert_false(_heard_json(_beat_over_json(json_rig, who, _json_text(at_limit))).refused)
    assert_false(_heard_proto(_beat_over_grpc(grpc_rig, who, _proto_message(at_limit))).refused)
    assert_true(_heard_json(_beat_over_json(json_rig, who, _json_text(over))).refused)
    assert_true(_heard_proto(_beat_over_grpc(grpc_rig, who, _proto_message(over))).refused)


def test_a_service_list_over_the_limit_is_refused_on_grpc_and_json_alike() raises:
    """Proves: without order-v1 the over-long list is dropped and the beat answered, the host recorded, one list dropped on each transport; with order-v1 it is refused on both, two lists dropped in all."""
    var over = _svcs("kbf", "1.0")
    for n in range(1, 17):
        over.append(_Svc(_name_of(n), String("1.0"), 0))
    var json_rig = _farm()
    var grpc_rig = _farm()
    var who = _updater("d1", "daemon")
    # No order-v1: kbf is the top level and the list of the others is dropped.
    var json_legacy = String(
        '{"platform":"linux-x86_64","version":"1.0","health":"healthy","services":['
    )
    # The Rust test lists MAX_SERVICES + 1 others besides the legacy top level: s01 .. s17.
    var others = List[String]()
    for n in range(1, 18):
        others.append(_name_of(n))
    for i in range(len(others)):
        if i > 0:
            json_legacy += ","
        json_legacy += String('{"name":"', others[i], '","version":"1.0","health":"healthy"}')
    json_legacy += "]}"
    assert_equal(_beat_over_json(json_rig, who, json_legacy).status, 200)
    var message = _legacy_beat("1.0")
    for i in range(len(others)):
        message.services.append(_beat(others[i], "1.0"))
    assert_equal(len(message.services), 18)
    assert_equal(_beat_over_grpc(grpc_rig, who, message).status.code, GRPC_OK)
    assert_equal(len(_heard_hosts(json_rig)), 1)
    assert_equal(len(_heard_hosts(grpc_rig)), 1)
    assert_equal(json_rig.api.coordinator.core.services_dropped(), UInt64(1))
    assert_equal(grpc_rig.api.coordinator.core.services_dropped(), UInt64(1))
    # With order-v1: refused on both.
    assert_true(_heard_json(_beat_over_json(json_rig, who, _json_text(over))).refused)
    assert_true(_heard_proto(_beat_over_grpc(grpc_rig, who, _proto_message(over))).refused)


def _verdict_message(features: List[String]) -> HeartbeatRequest:
    """The heartbeat of a host that reports the verdict `o-3`, try 1, of the update to 2.0 that failed."""
    var message = _legacy_beat("1.0")
    message.features = features.copy()
    message.services[0].last_update = Optional[UpdateResult](
        UpdateResult(
            String("2.0"),
            Outcome(Outcome.OUTCOME_FAILED),
            FailurePhase(FailurePhase.FAILURE_PHASE_UNSPECIFIED),
            FailureClass(FailureClass.FAILURE_CLASS_UNSPECIFIED),
            String(),
            None,
            Optional[UInt64](1),
            Optional[String]("o-3"),
            False,
            None,
            List[String](),
        )
    )
    return message^


def _verdict_json(features: String) -> String:
    var out = String(
        '{"platform":"linux-x86_64","version":"1.0","health":"healthy",'
        '"last_update":{"target":"2.0","outcome":"failed","order_id":"o-3","order_try":1}'
    )
    if features != "":
        out += String(',"agent_features":["', features, '"]')
    return out + "}"


def test_a_stored_verdict_is_acknowledged_alike_on_grpc_and_json() raises:
    """Proves: an agent that announced `verdict-acks-v1` and reported a verdict that names its order and try is acknowledged it in `HeartbeatResponse.acks`, the same service, order id and try as the `acks` of the JSON answer to the same heartbeat, with the offered features."""
    var over_json = _farm()
    var over_grpc = _farm()
    var who = _updater("d1", "daemon")
    var json_answer = parse_json_bytes(_beat_over_json(over_json, who, _verdict_json("verdict-acks-v1")).body)
    var json_acks = json_answer.get("acks")
    assert_equal(json_acks.array_len(), 1)
    assert_equal(json_acks.element_at(0).get("service").as_string(), "kbf")
    assert_equal(json_acks.element_at(0).get("order_id").as_string(), "o-3")
    assert_equal(json_acks.element_at(0).get("order_try").as_uint64(), UInt64(1))

    var response = _response(_beat_over_grpc(over_grpc, who, _verdict_message(_features("verdict-acks-v1"))))
    assert_equal(len(response.acks), 1)
    assert_equal(response.acks[0].service, "kbf")
    assert_equal(response.acks[0].order_id, "o-3")
    assert_equal(response.acks[0].order_try, UInt64(1))
    assert_equal(_joined(response.features), "force-rollback-v1,verdict-acks-v1,maintenance-v1,host-health-v1")


def test_an_agent_that_did_not_ask_is_acknowledged_nothing() raises:
    """Proves: an agent that did not announce `verdict-acks-v1` is acknowledged nothing over gRPC, as over JSON, though it reports the same verdict."""
    var over_json = _farm()
    var over_grpc = _farm()
    var who = _updater("d1", "daemon")
    var answer = parse_json_bytes(_beat_over_json(over_json, who, _verdict_json("")).body)
    assert_false(answer.has("acks"))
    var response = _response(_beat_over_grpc(over_grpc, who, _verdict_message(List[String]())))
    assert_equal(len(response.acks), 0)


def _facts_beat(generation: Optional[UInt64], with_feature: Bool = True) -> HeartbeatRequest:
    """A heartbeat over gRPC of a daemon that announces `facts-v1` and reports `generation`."""
    var services = List[ServiceBeat]()
    services.append(_beat("kbf", "2.0"))
    var message = _request(
        Optional[AgentInfo](AgentInfo(String("hostkeeper-daemon"), String("1.0"))),
        _features("heartbeat-v2", "facts-v1") if with_feature else _features("heartbeat-v2"),
        services^,
        Platform.PLATFORM_LINUX_ARM64,
    )
    message.facts_generation = generation
    return message^


def test_a_grpc_heartbeat_is_answered_the_facts_until_the_daemon_reports_them() raises:
    """Proves: a heartbeat that announces `facts-v1` is answered the host's facts (generation, id, group, no labels) until it reports that generation, after the operator sets labels the next is answered them under a higher generation, one that does not announce the feature is answered none, and the same daemon over JSON is answered no `facts` key."""
    var rig = _farm()
    var who = _updater("d1", "daemon")
    var first = _response(_beat_over_grpc(rig, who, _facts_beat(Optional[UInt64]())))
    var facts = first.facts.value().copy()
    assert_equal(facts.host_id, "d1")
    assert_equal(facts.host_group, "daemon")
    assert_equal(len(facts.labels), 0)

    var reported = _response(_beat_over_grpc(rig, who, _facts_beat(Optional[UInt64](facts.generation))))
    assert_false(Bool(reported.facts))

    var no_seams = NoSeams()
    _ = operate_as(
        rig.api.coordinator,
        no_seams,
        Named(String("operator")),
        String('{"action":"set_labels","node_id":"d1","labels":{"zone":"a"}}'),
    )
    var changed = _response(_beat_over_grpc(rig, who, _facts_beat(Optional[UInt64](facts.generation))))
    var newer = changed.facts.value().copy()
    assert_true(newer.generation > facts.generation)
    assert_equal(len(newer.labels), 1)
    assert_equal(newer.labels["zone"], "a")
    var settled = _response(_beat_over_grpc(rig, who, _facts_beat(Optional[UInt64](newer.generation))))
    assert_false(Bool(settled.facts))

    var plain = _response(_beat_over_grpc(rig, _updater("d2", "daemon"), _facts_beat(Optional[UInt64](), False)))
    assert_false(Bool(plain.facts))

    var json = String(
        '{"platform":"linux-x86_64","version":"2.0","health":"healthy","agent_features":["heartbeat-v2","facts-v1"]}'
    )
    var answered = _beat_over_json(rig, _updater("d3", "daemon"), json)
    assert_equal(answered.status, 200)
    assert_false(parse_json_bytes(answered.body).has("facts"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
