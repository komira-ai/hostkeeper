# =============================================================================
# test_agent_wires_1.mojo -- the host prerequisites over gRPC: the set a heartbeat is answered, and the report that `Hosts.Get` and
# `Hosts.List` show of it. The continuation of test_agent_wires.mojo (which has the trusted root, the operator keys, the halt).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/tests/prerequisites.rs, the same names:
#   a_grpc_heartbeat_is_answered_the_set_of_its_group_until_the_daemon_reports_it
#   a_coordinator_without_a_file_sends_no_set
#   hosts_answer_the_last_prerequisites_report_a_grpc_heartbeat_carried
# Not ported: alerts_hold_a_failed_prerequisite_while_the_last_report_says_failed (`Alerts.List` is step H12's).
#
# The hosts are the fake enrollment's (host group from the certificate's host role). The prerequisites file is the one the groups'
# tests write (`testing_prerequisites`), held by the `Api` as `api.prerequisites`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import CertificateTemplate, P256PrivateKey, certificate_self_sign
from proto_codec import decode_proto, encode_proto

from hostkeeper_coordinator_groups.prerequisites import HostPrerequisites, Reload
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_prerequisites import (
    EMPTY_DIGEST,
    XCODE,
    Scratch,
    announcing,
    group,
    holding,
    names,
    refusing,
    said,
    same_report,
)
from hostkeeper_decide.testing import KBF_ENTRY
from hostkeeper_proto.agent import (
    CommitState,
    Health,
    HeartbeatRequest,
    HeartbeatResponse,
    PrerequisitesReport,
    ServiceBeat,
)
from hostkeeper_proto.operator import GetHostRequest, GetHostResponse, ListHostsRequest, ListHostsResponse

from hostkeeper_coordinator_api.agent import agent_call
from hostkeeper_coordinator_api.grpc_status import GRPC_OK
from hostkeeper_coordinator_api.heartbeat_route import heartbeat_answer
from hostkeeper_coordinator_api.operator_hosts import hosts_call
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup
from hostkeeper_coordinator_api.types import Peer, Surface

comptime HEARTBEAT = "/hostkeeper.agent.v1.Coordinator/Heartbeat"


def _updater(name: String, host_role: String) raises -> Peer:
    var template = CertificateTemplate(UInt64(1), Int64(1_700_000_000), Int64(1_800_000_000), String("test"))
    template.uri_names.append("urn:kbf:role:updater")
    template.uri_names.append("urn:kbf:host-role:" + host_role)
    template.dns_names.append(name)
    template.client_auth = True
    return Peer(Optional[List[UInt8]](certificate_self_sign(template, P256PrivateKey.generate())), Optional[String]())


def _rig() raises -> ApiRig:
    var setup = RigSetup()
    setup.services_text = String(KBF_ENTRY)
    setup.legacy = Optional[String]("kbf")
    setup.role_prefix = String("urn:kbf:role:")
    setup.host_role_prefix = String("urn:kbf:host-role:")
    var rig = ApiRig(setup^)
    rig.hosts.hosts.enroll("s1", "storage", "daemon")
    rig.hosts.hosts.enroll("s2", "storage", "daemon")
    rig.at(2000)
    return rig^


def _kbf() -> ServiceBeat:
    """The one service the Rust test heartbeats list (`svc("kbf", "1.0")`): the legacy service that stands for the top level."""
    return ServiceBeat(
        String("kbf"),
        String("1.0"),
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


def _send(mut rig: ApiRig, peer: Peer, var message: HeartbeatRequest) raises -> HeartbeatResponse:
    message.services.append(_kbf())
    var bytes = encode_proto(message)
    var answer = agent_call(rig.api, String(HEARTBEAT), peer, Span(bytes))
    assert_equal(answer.status.code, GRPC_OK)
    assert_equal(answer.status.message, "")
    return decode_proto[HeartbeatResponse](answer.body.copy())


def _shown(mut rig: ApiRig, node: String) raises -> Optional[PrerequisitesReport]:
    """What `Hosts.Get` of `node` answers of its prerequisites report; `Hosts.List` must say the same."""
    var get = encode_proto(GetHostRequest(node))
    var answer = hosts_call(rig.api, String("Get"), caller(), Span(get))
    assert_equal(answer.status.code, GRPC_OK)
    var got = decode_proto[GetHostResponse](answer.body.copy()).host.value().heartbeat.value().prerequisites.copy()
    var list = encode_proto(ListHostsRequest(UInt32(0), String()))
    var listed = hosts_call(rig.api, String("List"), caller(), Span(list))
    var rows = decode_proto[ListHostsResponse](listed.body.copy()).hosts.copy()
    var seen = 0
    for i in range(len(rows)):
        if rows[i].node_id == node:
            seen += 1
            var row = rows[i].heartbeat.value().prerequisites.copy()
            assert_equal(Bool(row), Bool(got))
            if Bool(row) and Bool(got):
                assert_true(same_report(row.value(), got.value()))
    assert_equal(seen, 1, "List and Get say the same of the host")
    return got^


def test_a_grpc_heartbeat_is_answered_the_set_of_its_group_until_the_daemon_reports_it() raises:
    """Proves: a heartbeat that announces the feature is answered its group's set and digest until a heartbeat reports that digest in force (and again when it holds none), a reloaded file's new set (here the empty one) is answered next, a host of a group the file does not list is answered the empty set, a heartbeat that does not announce the feature is answered none, and so is the same daemon over the JSON route."""
    var rig = _rig()
    var scratch = Scratch()
    var path = scratch.write("host-prerequisites.toml", group("daemon", names(XCODE)))
    rig.api.prerequisites = HostPrerequisites.from_file(path)
    var d1 = _updater("d1", "daemon")

    var first = _send(rig, d1, announcing(Optional[PrerequisitesReport]())).prerequisites.value().copy()
    assert_equal(len(first.names), 1)
    assert_equal(first.names[0], XCODE)
    assert_false(Bool(_send(rig, d1, announcing(Optional[PrerequisitesReport](holding(first.digest)))).prerequisites))
    var again = _send(rig, d1, announcing(Optional[PrerequisitesReport](holding(String())))).prerequisites.value().copy()
    assert_equal(again.digest, first.digest, "a daemon that started again holds none")

    _ = scratch.write("host-prerequisites.toml", group("daemon", List[String]()))
    assert_equal(rig.api.prerequisites.reload(), Reload.APPLIED)
    var newer = _send(rig, d1, announcing(Optional[PrerequisitesReport](holding(first.digest)))).prerequisites.value().copy()
    assert_equal(len(newer.names), 0)
    assert_equal(newer.digest, EMPTY_DIGEST)
    assert_false(
        Bool(_send(rig, d1, announcing(Optional[PrerequisitesReport](holding(newer.digest)))).prerequisites)
    )

    var web = _updater("d2", "web")
    var empty = _send(rig, web, announcing(Optional[PrerequisitesReport]())).prerequisites.value().copy()
    assert_equal(len(empty.names), 0)
    assert_equal(empty.digest, EMPTY_DIGEST)

    var features = names("heartbeat-v2")
    assert_false(Bool(_send(rig, _updater("d3", "daemon"), said(features, Optional[PrerequisitesReport]())).prerequisites))

    var json = String(
        '{"platform":"linux-x86_64","version":"2.0","health":"healthy",'
        '"agent_features":["heartbeat-v2","prerequisites-v1"]}'
    )
    var request = rig.request("POST", "/v1/heartbeat", Surface(Surface.HEARTBEAT), json, peer=_updater("d4", "daemon"))
    var answered = heartbeat_answer(rig.api, request^)
    assert_equal(answered.status, 200)
    assert_false('"prerequisites":' in answered.text(), answered.text())
    scratch.finish()


def test_a_coordinator_without_a_file_sends_no_set() raises:
    """Proves: a coordinator started without a host prerequisites file answers a daemon that announces the feature no set, whatever its host group."""
    var rig = _rig()
    var response = _send(rig, _updater("d1", "daemon"), announcing(Optional[PrerequisitesReport]()))
    assert_false(Bool(response.prerequisites))


def test_hosts_answer_the_last_prerequisites_report_a_grpc_heartbeat_carried() raises:
    """Proves: the report a gRPC heartbeat carries (a refusal included) is what `Hosts.Get` and `Hosts.List` answer, field for field, a report that breaks a rule leaves the last shown, a later one replaces it, one that carries none shows the empty report, one from a daemon that no longer announces the feature shows none, and a host announcing it over the JSON route shows none."""
    var rig = _rig()
    var who = _updater("s1", "daemon")
    var refused = refusing(String("a" * 64), String("b" * 64), "prerequisite 2 is prerequisite 1 again")
    _ = _send(rig, who, announcing(Optional[PrerequisitesReport](refused.copy())))
    assert_true(same_report(_shown(rig, "s1").value(), refused))

    _ = _send(rig, who, announcing(Optional[PrerequisitesReport](holding(String("zz")))))
    assert_true(same_report(_shown(rig, "s1").value(), refused), "a report that breaks a rule leaves the last shown")

    var c = holding(String("c" * 64))
    _ = _send(rig, who, announcing(Optional[PrerequisitesReport](c.copy())))
    assert_true(same_report(_shown(rig, "s1").value(), c))

    _ = _send(rig, who, announcing(Optional[PrerequisitesReport]()))
    assert_true(same_report(_shown(rig, "s1").value(), holding(String())))

    _ = _send(rig, who, said(names("heartbeat-v2"), Optional[PrerequisitesReport](c.copy())))
    assert_false(Bool(_shown(rig, "s1")))

    var json = String(
        '{"platform":"linux-x86_64","version":"1.0","health":"healthy",'
        '"agent_features":["heartbeat-v2","prerequisites-v1"]}'
    )
    var request = rig.request("POST", "/v1/heartbeat", Surface(Surface.HEARTBEAT), json, peer=_updater("s2", "daemon"))
    assert_equal(heartbeat_answer(rig.api, request^).status, 200)
    assert_false(Bool(_shown(rig, "s2")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
