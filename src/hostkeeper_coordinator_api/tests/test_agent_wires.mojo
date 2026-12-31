# =============================================================================
# test_agent_wires.mojo -- what a gRPC heartbeat says of its host reaches the operator: the heartbeat through `agent_call`, then
# `Hosts.Get` and `Hosts.List` (through G11's `hosts_call`, as the operator's table calls it) show it, and the answers of a heartbeat
# that carry the operator keys and the facts it reports.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/tests/ (the Rust name is the Mojo name unless a row says otherwise):
#
#   trusted_root.rs     hosts_and_alerts_answer_the_trusted_root_the_last_grpc_heartbeat_said
#                          -> hosts_answer_the_trusted_root_the_last_grpc_heartbeat_said   (the `Alerts.List` assertions are step H12's)
#                       the_json_route_and_an_unknown_reason_leave_the_trusted_root_unknown  -> the same name
#   operator_keys.rs    a_grpc_heartbeat_is_answered_the_keys_of_its_group_until_the_daemon_reports_them -> the same name
#                       a_coordinator_without_a_file_sends_no_keys                           -> the same name
#                       hosts_answer_the_last_operator_keys_report_a_grpc_heartbeat_carried   -> the same name
#   hook_detail.rs      a_halts_detail_reaches_hosts_get_and_the_halt_alert
#                          -> a_halts_detail_reaches_hosts_get                              (the halt alert is step H12's)
#                       a_deferring_verify_reaches_hosts_get                                 -> the same name
#   local_halt.rs       the_hosts_beat_shows_the_halt_it_holds                               -> the same name, through a gRPC heartbeat
#
# `test_agent_wires_1` has the prerequisites (prerequisites.rs). The host-health file (host_health.rs) is step H12's.
#
# The hosts are enrolled in the groups' fake enrollment (the rig's `hosts`) with the host group the farm-CA certificate's host role
# names, and their heartbeats carry updater certificates of the farm CA, so the identity is the farm's and the host group is the
# fake's. The operator side is the operator the groups' tests use.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower_array_32, sha256
from crypto.cert import CertificateTemplate, P256PrivateKey, certificate_self_sign
from encoding import base64_encode
from proto_codec import decode_proto, encode_proto
from runtime_paths import test_tmpdir

from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_prerequisites import Scratch
from hostkeeper_decide.testing import KBF_ENTRY
from hostkeeper_proto.agent import (
    AgentInfo,
    CommitState,
    FailureClass,
    FailurePhase,
    FullDiskAccess,
    Health,
    HeartbeatRequest,
    HeartbeatResponse,
    LocalHalt,
    OperatorKeysRefusal,
    OperatorKeysReport,
    Outcome,
    Platform,
    ServiceBeat,
    StepDeferrals,
    StepRun,
    TrustedRootReason,
    UpdateResult,
)
from hostkeeper_proto.operator import GetHostRequest, GetHostResponse, Host, ListHostsRequest, ListHostsResponse
from hostkeeper_wire.operator_keys import digest as keys_digest

from hostkeeper_coordinator_api.agent import agent_call
from hostkeeper_coordinator_api.grpc_status import GRPC_OK, GrpcAnswer
from hostkeeper_coordinator_api.heartbeat_route import heartbeat_answer
from hostkeeper_coordinator_api.operator_hosts import hosts_call
from hostkeeper_coordinator_api.operator_keys import OperatorKeys, Reload
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup
from hostkeeper_coordinator_api.types import Peer, Surface

comptime HEARTBEAT = "/hostkeeper.agent.v1.Coordinator/Heartbeat"
comptime STALE_AGE: UInt64 = 91 * 86400
"""91 days, in seconds: a root past the daemon's default limit of 90 days."""
comptime FEATURE = "operator-keys-v1"
comptime SAID = "/Library/Application Support/js-agent: No such file or directory (os error 2)"


def _updater(name: String, host_role: String) raises -> Peer:
    var template = CertificateTemplate(UInt64(1), Int64(1_700_000_000), Int64(1_800_000_000), String("test"))
    template.uri_names.append("urn:kbf:role:updater")
    template.uri_names.append("urn:kbf:host-role:" + host_role)
    template.dns_names.append(name)
    template.client_auth = True
    return Peer(Optional[List[UInt8]](certificate_self_sign(template, P256PrivateKey.generate())), Optional[String]())


def _rig() raises -> ApiRig:
    """A coordinator running kbf, past its quiet start, whose fake enrollment holds the hosts `s1` and `d1` (host group `daemon`),
    `d2` (`web`)."""
    var setup = RigSetup()
    setup.services_text = String(KBF_ENTRY)
    setup.legacy = Optional[String]("kbf")
    setup.role_prefix = String("urn:kbf:role:")
    setup.host_role_prefix = String("urn:kbf:host-role:")
    var rig = ApiRig(setup^)
    rig.hosts.hosts.enroll("s1", "storage", "daemon")
    rig.hosts.hosts.enroll("d1", "daemon", "daemon")
    rig.hosts.hosts.enroll("d2", "daemon", "web")
    rig.at(2000)
    return rig^


def _features(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def _kbf(version: String) -> ServiceBeat:
    return ServiceBeat(
        String("kbf"),
        version.copy(),
        Health(Health.HEALTH_HEALTHY),
        None,
        None,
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


def _message(var features: List[String] = _features("order-v1", "halt-v1", "deferred-v1", "target-v1")) -> HeartbeatRequest:
    """The heartbeat of an agent that runs kbf 1.0, announcing `features`."""
    var services = List[ServiceBeat]()
    services.append(_kbf("1.0"))
    var installers = List[String]()
    installers.append("apt")
    return HeartbeatRequest(
        Platform(Platform.PLATFORM_LINUX_X86_64),
        Optional[AgentInfo](AgentInfo(String("hostkeeper-daemon"), String("1.0"))),
        features^,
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


def _send(mut rig: ApiRig, peer: Peer, message: HeartbeatRequest) raises -> HeartbeatResponse:
    var bytes = encode_proto(message)
    var answer = agent_call(rig.api, String(HEARTBEAT), peer, Span(bytes))
    assert_equal(answer.status.code, GRPC_OK)
    assert_equal(answer.status.message, "")
    return decode_proto[HeartbeatResponse](answer.body.copy())


def _host(mut rig: ApiRig, node: String) raises -> Host:
    """`Hosts.Get` of `node`, and `Hosts.List` agrees with it on the node's row."""
    var get = encode_proto(GetHostRequest(node))
    var answer = hosts_call(rig.api, String("Get"), caller(), Span(get))
    assert_equal(answer.status.code, GRPC_OK)
    assert_equal(answer.status.message, "")
    var host = decode_proto[GetHostResponse](answer.body.copy()).host.value().copy()
    var list = encode_proto(ListHostsRequest(UInt32(0), String()))
    var listed = hosts_call(rig.api, String("List"), caller(), Span(list))
    assert_equal(listed.status.code, GRPC_OK)
    var rows = decode_proto[ListHostsResponse](listed.body.copy()).hosts.copy()
    var seen = 0
    for i in range(len(rows)):
        if rows[i].node_id == node:
            seen += 1
            assert_equal(rows[i].trusted_root_reason.number(), host.trusted_root_reason.number())
            assert_equal(Bool(rows[i].trusted_root_age_secs), Bool(host.trusted_root_age_secs))
            assert_equal(Bool(rows[i].heartbeat), Bool(host.heartbeat))
    assert_equal(seen, 1, "List and Get say the same of the host")
    return host^


def _root(mut rig: ApiRig, node: String) raises -> Tuple[Optional[UInt64], Int]:
    var host = _host(rig, node)
    return (host.trusted_root_age_secs, host.trusted_root_reason.number())


def _said_root(age: Optional[UInt64], reason: Int) -> HeartbeatRequest:
    var message = _message()
    message.trusted_root_age_secs = age
    message.trusted_root_reason = TrustedRootReason(reason)
    return message^


# -- the trusted root --------------------------------------------------------------------------


def test_hosts_answer_the_trusted_root_the_last_grpc_heartbeat_said() raises:
    """Proves: what each gRPC heartbeat says of the host's trusted root is what `Hosts.Get` and `Hosts.List` answer until the next one (a stale root of 91 days, one that needs no attention, a missing one with no age, an unparseable one), and a heartbeat of a daemon that predates the fields is unknown with no age, not a root that needs no attention."""
    var rig = _rig()
    var who = _updater("s1", "storage")
    _ = _send(rig, who, _said_root(Optional[UInt64](STALE_AGE), TrustedRootReason.TRUSTED_ROOT_REASON_STALE))
    var stale = _root(rig, "s1")
    assert_equal(stale[0].value(), STALE_AGE)
    assert_equal(stale[1], TrustedRootReason.TRUSTED_ROOT_REASON_STALE)

    _ = _send(rig, who, _said_root(Optional[UInt64](60), TrustedRootReason.TRUSTED_ROOT_REASON_NONE))
    var fine = _root(rig, "s1")
    assert_equal(fine[0].value(), UInt64(60))
    assert_equal(fine[1], TrustedRootReason.TRUSTED_ROOT_REASON_NONE)

    _ = _send(rig, who, _said_root(Optional[UInt64](), TrustedRootReason.TRUSTED_ROOT_REASON_MISSING))
    var missing = _root(rig, "s1")
    assert_false(Bool(missing[0]))
    assert_equal(missing[1], TrustedRootReason.TRUSTED_ROOT_REASON_MISSING)

    _ = _send(rig, who, _said_root(Optional[UInt64](5), TrustedRootReason.TRUSTED_ROOT_REASON_UNPARSEABLE))
    var unparseable = _root(rig, "s1")
    assert_equal(unparseable[0].value(), UInt64(5))
    assert_equal(unparseable[1], TrustedRootReason.TRUSTED_ROOT_REASON_UNPARSEABLE)

    # A daemon that predates the fields: nothing said is unknown.
    _ = _send(rig, who, _message())
    var unknown = _root(rig, "s1")
    assert_false(Bool(unknown[0]))
    assert_equal(unknown[1], TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED)


def test_the_json_route_and_an_unknown_reason_leave_the_trusted_root_unknown() raises:
    """Proves: a heartbeat on the JSON route, which carries no trusted root, leaves the host's root unknown though its gRPC heartbeat before said stale, and a reason of a value the coordinator does not know is unknown, with the age it came with."""
    var rig = _rig()
    var who = _updater("s1", "storage")
    _ = _send(rig, who, _said_root(Optional[UInt64](STALE_AGE), TrustedRootReason.TRUSTED_ROOT_REASON_STALE))
    assert_equal(_root(rig, "s1")[1], TrustedRootReason.TRUSTED_ROOT_REASON_STALE)

    var json = String('{"platform":"linux-x86_64","version":"1.0","health":"healthy","services":[]}')
    var request = rig.request("POST", "/v1/heartbeat", Surface(Surface.HEARTBEAT), json, peer=who.copy())
    assert_equal(heartbeat_answer(rig.api, request^).status, 200)
    var after_json = _root(rig, "s1")
    assert_false(Bool(after_json[0]))
    assert_equal(after_json[1], TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED)

    _ = _send(rig, who, _said_root(Optional[UInt64](9), 99))
    var later = _root(rig, "s1")
    assert_equal(later[0].value(), UInt64(9))
    assert_equal(later[1], TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED)


# -- the operator keys -------------------------------------------------------------------------


def _blob(fill: Int) -> String:
    """The base64 of an ssh-ed25519 public key blob whose 32 key bytes are `fill`."""
    var bytes = List[UInt8]()
    var kind = String("ssh-ed25519")
    bytes.append(0)
    bytes.append(0)
    bytes.append(0)
    bytes.append(UInt8(len(kind.as_bytes())))
    for b in kind.as_bytes():
        bytes.append(b)
    bytes.append(0)
    bytes.append(0)
    bytes.append(0)
    bytes.append(32)
    for _ in range(32):
        bytes.append(UInt8(fill))
    return base64_encode(Span(bytes))


def _key(fill: Int, comment: String) -> String:
    return "ssh-ed25519 " + _blob(fill) + " " + comment


def _group_text(name: String, keys: List[String]) -> String:
    var listed = String()
    for i in range(len(keys)):
        if i > 0:
            listed += ", "
        listed += String('"', keys[i], '"')
    return String("[host-groups.", name, "]\nkeys = [", listed, "]\n")


def _keys_of(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def _joined(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        out += items[i] + "\n"
    return out^


def _holding(digest: String) -> OperatorKeysReport:
    return OperatorKeysReport(digest.copy(), Optional[OperatorKeysRefusal](), String())


def _keys_message(report: Optional[OperatorKeysReport], with_feature: Bool = True) -> HeartbeatRequest:
    var message = _message()
    if with_feature:
        message.features.append(String(FEATURE))
    message.operator_keys = report.copy()
    return message^


def test_a_grpc_heartbeat_is_answered_the_keys_of_its_group_until_the_daemon_reports_them() raises:
    """Proves: a heartbeat that announces `operator-keys-v1` is answered its group's keys and their digest until a heartbeat reports that digest in force (and again when it reports none), after the file changes and is re-read the next one is answered the new keys, a host of a group the file does not list is answered the empty set, a heartbeat that does not announce the feature is answered none, and so is the same daemon over the JSON route."""
    var rig = _rig()
    var scratch = Scratch()
    var first = _keys_of(_key(1, "ops laptop"), _key(2, "ci"))
    var path = scratch.write("operator-keys.toml", _group_text("daemon", first))
    rig.api.keys = OperatorKeys.from_file(path)
    var d1 = _updater("d1", "daemon")

    var said = _send(rig, d1, _keys_message(Optional[OperatorKeysReport]())).operator_keys.value().copy()
    assert_equal(said.digest, keys_digest(first))
    assert_equal(len(said.keys), 2)
    assert_equal(said.keys[0], first[0])
    assert_equal(said.keys[1], first[1])
    assert_false(Bool(_send(rig, d1, _keys_message(Optional[OperatorKeysReport](_holding(said.digest)))).operator_keys))
    var again = _send(rig, d1, _keys_message(Optional[OperatorKeysReport](_holding(String())))).operator_keys.copy()
    assert_equal(again.value().digest, said.digest, "a daemon that started again holds none")

    var second = _keys_of(_key(3, "ops laptop"))
    _ = scratch.write("operator-keys.toml", _group_text("daemon", second))
    assert_equal(rig.api.keys.reload(), Reload.APPLIED)
    var newer = _send(rig, d1, _keys_message(Optional[OperatorKeysReport](_holding(said.digest)))).operator_keys.value().copy()
    assert_equal(len(newer.keys), 1)
    assert_equal(newer.keys[0], second[0])
    assert_false(
        Bool(_send(rig, d1, _keys_message(Optional[OperatorKeysReport](_holding(newer.digest)))).operator_keys)
    )

    var empty = _send(rig, _updater("d2", "daemon"), _keys_message(Optional[OperatorKeysReport]())).operator_keys.value().copy()
    assert_equal(len(empty.keys), 0)
    assert_equal(empty.digest, keys_digest(List[String]()))

    var plain = _send(rig, _updater("s1", "storage"), _keys_message(Optional[OperatorKeysReport](), False))
    assert_false(Bool(plain.operator_keys))

    var json = String(
        '{"platform":"linux-x86_64","version":"2.0","health":"healthy",'
        '"agent_features":["heartbeat-v2","operator-keys-v1"]}'
    )
    var request = rig.request("POST", "/v1/heartbeat", Surface(Surface.HEARTBEAT), json, peer=_updater("d1", "daemon"))
    var answered = heartbeat_answer(rig.api, request^)
    assert_equal(answered.status, 200)
    assert_false("operator_keys" in answered.text())
    scratch.finish()


def test_a_coordinator_without_a_file_sends_no_keys() raises:
    """Proves: a coordinator started without an operator keys file answers a daemon that announces the feature no keys, whatever its group."""
    var rig = _rig()
    var response = _send(rig, _updater("d1", "daemon"), _keys_message(Optional[OperatorKeysReport]()))
    assert_false(Bool(response.operator_keys))


def _shown_keys(mut rig: ApiRig, node: String) raises -> Optional[OperatorKeysReport]:
    return _host(rig, node).heartbeat.value().operator_keys.copy()


def test_hosts_answer_the_last_operator_keys_report_a_grpc_heartbeat_carried() raises:
    """Proves: the report a gRPC heartbeat carries is what `Hosts.Get` and `Hosts.List` answer in the host's heartbeat, field for field (digest, refusal, failure), a later one replaces it, one that carries none shows the empty report, one that breaks a rule leaves the last shown, a daemon that no longer announces the feature shows none, and a host that announces it over the JSON route, which carries no report, shows none."""
    var rig = _rig()
    var who = _updater("s1", "storage")
    var refused = OperatorKeysReport(
        String("a" * 64),
        Optional[OperatorKeysRefusal](
            OperatorKeysRefusal(String("b" * 64), String("no single local administrator account"))
        ),
        String("Remote Login did not start"),
    )
    _ = _send(rig, who, _keys_message(Optional[OperatorKeysReport](refused.copy())))
    var shown = _shown_keys(rig, "s1").value().copy()
    assert_equal(shown.digest, refused.digest)
    assert_equal(shown.refused.value().digest, refused.refused.value().digest)
    assert_equal(shown.refused.value().reason, "no single local administrator account")
    assert_equal(shown.failed, "Remote Login did not start")

    _ = _send(rig, who, _keys_message(Optional[OperatorKeysReport](_holding(String("zz")))))
    assert_equal(_shown_keys(rig, "s1").value().digest, refused.digest, "a report that breaks a rule leaves the last shown")

    _ = _send(rig, who, _keys_message(Optional[OperatorKeysReport](_holding(String("c" * 64)))))
    assert_equal(_shown_keys(rig, "s1").value().digest, String("c" * 64))

    _ = _send(rig, who, _keys_message(Optional[OperatorKeysReport]()))
    var empty = _shown_keys(rig, "s1").value().copy()
    assert_equal(empty.digest, "")
    assert_false(Bool(empty.refused))
    assert_equal(empty.failed, "")

    _ = _send(rig, who, _keys_message(Optional[OperatorKeysReport](_holding(String("c" * 64))), False))
    assert_false(Bool(_shown_keys(rig, "s1")))

    # A daemon that announces the feature over the JSON route carries no report there.
    var json = String(
        '{"platform":"linux-x86_64","version":"1.0","health":"healthy",'
        '"agent_features":["heartbeat-v2","operator-keys-v1"]}'
    )
    var request = rig.request("POST", "/v1/heartbeat", Surface(Surface.HEARTBEAT), json, peer=_updater("d1", "daemon"))
    assert_equal(heartbeat_answer(rig.api, request^).status, 200)
    assert_false(Bool(_shown_keys(rig, "d1")))


# -- the detail and the halt a host reports ----------------------------------------------------


def _halted(detail: Optional[String]) -> HeartbeatRequest:
    var message = _message()
    message.services[0].last_update = Optional[UpdateResult](
        UpdateResult(
            String("2.0"),
            Outcome(Outcome.OUTCOME_FAILED),
            FailurePhase(FailurePhase.FAILURE_PHASE_HALT),
            FailureClass(FailureClass.FAILURE_CLASS_UNSPECIFIED),
            String("state_invalid"),
            None,
            None,
            None,
            False,
            detail.copy(),
            List[String](),
        )
    )
    return message^


def _shown_detail(mut rig: ApiRig) raises -> Optional[String]:
    """What `Hosts.Get` of `s1` says of the detail of kbf's last update, the beat's and the service's view being one."""
    var host = _host(rig, "s1")
    var beat_detail = host.heartbeat.value().services[0].last_update.value().detail.copy()
    var seen = False
    for i in range(len(host.services)):
        if host.services[i].service == "kbf":
            seen = True
            var last = host.services[i].last_update.value().copy()
            assert_equal(last.reason, "state_invalid")
            assert_equal(Bool(beat_detail), Bool(last.detail), "the beat and kbf's view say the same")
            if beat_detail:
                assert_equal(beat_detail.value(), last.detail.value())
    assert_true(seen, "kbf of the host")
    return beat_detail^


def test_a_halts_detail_reaches_hosts_get() raises:
    """Proves: the detail of a halting verdict reaches `Hosts.Get` whole in the beat and in kbf's last update, and a detail of 512 bytes is shown cut to 253 bytes of text and the cut mark."""
    var rig = _rig()
    var who = _updater("s1", "storage")
    _ = _send(rig, who, _halted(Optional[String](String(SAID))))
    assert_equal(_shown_detail(rig).value(), String(SAID))

    var long = String("x" * 255) + "é" + String("y" * 255)
    _ = _send(rig, who, _halted(Optional[String](long)))
    assert_equal(_shown_detail(rig).value(), String("x" * 253) + "…")


def _verifying(deferrals: Optional[StepDeferrals]) -> HeartbeatRequest:
    var message = _message()
    message.services[0].updating = Optional[String]("2.0")
    message.services[0].step = Optional[StepRun](StepRun(String("verify"), UInt32(5), deferrals.copy()))
    return message^


def test_a_deferring_verify_reaches_hosts_get() raises:
    """Proves: the deferrals of a running `verify` (count, reason, detail, since) reach `Hosts.Get` in the beat's step, and a heartbeat without them shows none."""
    var rig = _rig()
    var who = _updater("s1", "storage")
    var deferrals = StepDeferrals(
        UInt32(4), Optional[String]("provider_busy"), Optional[String](String(SAID)), Optional[UInt64](1790000000)
    )
    _ = _send(rig, who, _verifying(Optional[StepDeferrals](deferrals.copy())))
    var step = _host(rig, "s1").heartbeat.value().services[0].step.value().copy()
    assert_equal(step.name, "verify")
    assert_equal(step.attempt, UInt32(5))
    assert_equal(step.deferrals.value().count, UInt32(4))
    assert_equal(step.deferrals.value().reason.value(), "provider_busy")
    assert_equal(step.deferrals.value().detail.value(), String(SAID))
    assert_equal(step.deferrals.value().since_unix.value(), UInt64(1790000000))

    _ = _send(rig, who, _verifying(Optional[StepDeferrals]()))
    var without = _host(rig, "s1").heartbeat.value().services[0].step.value().copy()
    assert_false(Bool(without.deferrals))


def test_the_hosts_beat_shows_the_halt_it_holds() raises:
    """Proves: a service entry's local halt (reason, generation, age) sent over gRPC is the halt `Hosts.Get` shows in the host's beat, a halt with no reason or age shows both absent, and a beat with none shows none."""
    var rig = _rig()
    var who = _updater("s1", "storage")
    var held = _message()
    held.services[0].local_halt = Optional[LocalHalt](
        LocalHalt(Optional[String]("disk_tainted"), UInt64(15), Optional[UInt64](604800))
    )
    _ = _send(rig, who, held^)
    var shown = _host(rig, "s1").heartbeat.value().services[0].local_halt.value().copy()
    assert_equal(shown.reason.value(), "disk_tainted")
    assert_equal(shown.generation, UInt64(15))
    assert_equal(shown.age_secs.value(), UInt64(604800))

    var bare = _message()
    bare.services[0].local_halt = Optional[LocalHalt](LocalHalt(Optional[String](), UInt64(0), Optional[UInt64]()))
    _ = _send(rig, who, bare^)
    var empty = _host(rig, "s1").heartbeat.value().services[0].local_halt.value().copy()
    assert_false(Bool(empty.reason))
    assert_equal(empty.generation, UInt64(0))
    assert_false(Bool(empty.age_secs))

    _ = _send(rig, who, _message())
    assert_false(Bool(_host(rig, "s1").heartbeat.value().services[0].local_halt))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
