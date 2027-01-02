# =============================================================================
# test_agent_ssh.mojo -- the SSH facts of a heartbeat over gRPC (agent.mojo): the access it is answered, the report it carries, what Hosts.Get and Hosts.List show
# of it, where it was heard from, and the host that retires.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/tests/ssh_heartbeat.rs:
#   a_grpc_heartbeat_is_answered_the_access_until_the_daemon_reports_it -> the same name,
#   hosts_answer_the_last_ssh_report_a_grpc_heartbeat_carried -> the same name (over the host groups' fake enrollment; the JSON route that carries no report is
#   its last case).
# And of ssh.rs the heartbeat half of the book: the address a heartbeat came from and the host keys it reports reach the tunnels' book
# (`a_heartbeat_tells_the_book_where_the_host_was_heard_from`), and of service_enrollment.rs the forgetting of a retired host's report
# (`a_retired_hosts_ssh_report_is_forgotten`).
#
# Not ported, with the reason: grpc/tests/ssh_offer.rs (a_daemon_from_its_first_heartbeat_reaches_ssh_v1_and_applies_the_access,
# a_coordinator_without_an_ssh_ca_offers_no_ssh_v1, ssh_v1_is_offered_unnamed_only_with_a_ca_and_while_advertised) runs a real sshd daemon of the farm; the
# offer of the feature is `offering` of the fleet (hostkeeper_coordinator_fleet test_features) and its use with an SSH CA is the first test of this file.
#
# Differences from the Rust: the peer's address is the `Peer.address` text the listener gives (`ip` or `ip:port`), which the book reads as an address.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import CertificateTemplate, P256PrivateKey, certificate_self_sign
from proto_codec import decode_proto, encode_proto

from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName
from hostkeeper_wire.names import HostId
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_ssh.ssh_ledger import Issue, Ledger, Revocation
from hostkeeper_decide.testing import KBF_ENTRY
from hostkeeper_proto.agent import (
    AgentInfo,
    CommitState,
    FullDiskAccess,
    Health,
    HeartbeatRequest,
    HeartbeatResponse,
    Platform,
    ServiceBeat,
    SshReport,
    TrustedRootReason,
)
from hostkeeper_proto.operator import GetHostRequest, GetHostResponse, ListHostsRequest, ListHostsResponse
from hostkeeper_proto.ssh import HostKeysRequest, HostKeysResponse, PinHostKeysRequest

from hostkeeper_coordinator_api.agent import agent_call
from hostkeeper_coordinator_api.grpc_status import GRPC_FAILED_PRECONDITION, GRPC_OK, GRPC_PERMISSION_DENIED
from hostkeeper_coordinator_api.heartbeat_route import heartbeat_answer
from hostkeeper_coordinator_api.operator_hosts import hosts_call
from hostkeeper_coordinator_api.operator_ssh import ssh_call
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup
from hostkeeper_coordinator_api.testing_attach import SshWorld, attach_ssh
from hostkeeper_coordinator_api.types import ApiRequest, Header, Peer, Surface

comptime HEARTBEAT = "/hostkeeper.agent.v1.Coordinator/Heartbeat"
comptime FEATURE: StaticString = "ssh-v1"
comptime FP_A: StaticString = "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"


def _der(host: String) raises -> List[UInt8]:
    """The DER of the certificate of the farm's updater `host` whose host role is `web`."""
    var template = CertificateTemplate(UInt64(1), Int64(1_700_000_000), Int64(1_800_000_000), String("test"))
    template.uri_names.append("urn:kbf:role:updater")
    template.uri_names.append("urn:kbf:host-role:web")
    template.dns_names.append(host.copy())
    template.client_auth = True
    return certificate_self_sign(template, P256PrivateKey.generate())


def _peer(host: String, address: Optional[String] = Optional[String]()) raises -> Peer:
    return Peer(Optional[List[UInt8]](_der(host)), address.copy())


def _rig() raises -> ApiRig:
    """A rig of the legacy service `kbf`, past its quiet start, with an SSH CA and tunnels and the hosts `node-07`, `node-08` and `nuc` enrolled."""
    var setup = RigSetup()
    setup.services_text = String(KBF_ENTRY)
    setup.legacy = Optional[String]("kbf")
    setup.role_prefix = String("urn:kbf:role:")
    setup.host_role_prefix = String("urn:kbf:host-role:")
    var rig = ApiRig(setup^)
    rig.at(2000)
    return rig^


def _service() -> ServiceBeat:
    return ServiceBeat(
        String("kbf"),
        String("1.0"),
        Health(Health.HEALTH_HEALTHY),
        None,
        Optional[String](),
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


def _heartbeat(report: Optional[SshReport], announces: Bool = True) -> HeartbeatRequest:
    """A heartbeat of a daemon that runs kbf 1.0, announces `ssh-v1` (unless not) and carries `report`."""
    var features = List[String]()
    if announces:
        features.append(String(FEATURE))
    var services = List[ServiceBeat]()
    services.append(_service())
    var request = HeartbeatRequest(
        Platform(Platform.PLATFORM_LINUX_X86_64),
        Optional[AgentInfo](),
        features^,
        services^,
        None,
        None,
        None,
        None,
        TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED),
        List[String](),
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
    request.ssh = report.copy()
    return request^


def _applied(generation: UInt64) -> SshReport:
    """A report that says it applied `generation`."""
    var fingerprints = List[String]()
    fingerprints.append(String(FP_A))
    return SshReport(generation, String("applied"), fingerprints^, String("keyword"))


def _beat(mut rig: ApiRig, peer: Peer, request: HeartbeatRequest) raises -> HeartbeatResponse:
    var answer = agent_call(rig.api, HEARTBEAT, peer, Span(encode_proto(request)))
    assert_equal(answer.status.code, GRPC_OK, answer.status.message)
    return decode_proto[HeartbeatResponse](answer.body.copy())


# Proves: a heartbeat over gRPC that announces `ssh-v1` is answered the host's access (its principal, the fleet's keys, the password setting) until a later
# heartbeat reports its generation; a report of an older generation does not hold it; after a revocation of the host's certificate the next heartbeat is answered
# the access again, with the serial; a heartbeat that does not announce the feature is answered none.
# Catches: an access that never reaches the answer (no host would ever trust the CA), one that is sent for ever, and a revocation no host is told.
def test_a_grpc_heartbeat_is_answered_the_access_until_the_daemon_reports_it() raises:
    """Proves: the access, the same access for an older generation, none for the current one, the revoked serial after a revocation, none without the feature."""
    var rig = _rig()
    var world = attach_ssh(rig, "agent-ssh-access")
    var who = _peer("node-07")
    var first = _beat(rig, who, _heartbeat(Optional[SshReport]())).ssh.value().copy()
    assert_true(first.enabled)
    assert_equal(first.principal, "hk-host-node-07")
    assert_equal(len(first.ca_public_keys), 2)
    assert_equal(first.password_auth, "keep")
    var older = _beat(rig, who, _heartbeat(Optional[SshReport](_applied(0)))).ssh.copy()
    assert_true(Bool(older), "an older generation does not hold it")
    assert_equal(older.value().generation, first.generation)
    assert_false(Bool(_beat(rig, who, _heartbeat(Optional[SshReport](_applied(first.generation)))).ssh))
    var issued = world.ledger.issue(Issue(String("operator"), Optional[String](), String("node-07"), String("SHA256:x"), 3600, String("")))
    _ = world.ledger.revoke(String("operator"), Revocation.of_serial(issued.serial))
    var second = _beat(rig, who, _heartbeat(Optional[SshReport](_applied(first.generation)))).ssh.value().copy()
    assert_equal(len(second.revoked_serials), 1)
    assert_equal(second.revoked_serials[0], issued.serial)
    assert_false(Bool(_beat(rig, who, _heartbeat(Optional[SshReport](), False)).ssh))


# Proves: a coordinator that holds no SSH CA answers no access, whatever the daemon announces.
# Catches: an access promised by a coordinator that cannot sign.
def test_a_coordinator_without_a_ca_answers_no_access() raises:
    """Proves: no `ssh` in the answer."""
    var rig = _rig()
    rig.hosts.hosts.enroll("node-07", "node", "")
    assert_false(Bool(_beat(rig, _peer("node-07"), _heartbeat(Optional[SshReport]())).ssh))


# Proves: the answer of a gRPC heartbeat that announces `ssh-v1` offers it while the coordinator's `Api` holds an SSH signing and does not when it holds none,
# and a coordinator that lost its signing stops offering it.
# Catches: an offer that is not tied to the signing the `Api` holds (a coordinator without a CA offering a feature it cannot serve, or one with a CA never offering it).
def test_the_offer_of_ssh_v1_follows_the_signing_the_api_holds() raises:
    """Proves: a daemon that announces features but not `ssh-v1` is offered it with a signing, not without, and not after the signing is dropped."""
    var rig = _rig()
    rig.hosts.hosts.enroll("node-07", "node", "")
    var who = _peer("node-07")
    assert_false(_offers_ssh(_beat(rig, who, _unnamed())))
    var world = attach_ssh(rig, "agent-ssh-offer")
    assert_true(_offers_ssh(_beat(rig, who, _unnamed())))
    rig.api.ssh = None
    assert_false(_offers_ssh(_beat(rig, who, _unnamed())))
    _ = world^


def _unnamed() -> HeartbeatRequest:
    """A heartbeat that announces a feature other than `ssh-v1`."""
    var request = _heartbeat(Optional[SshReport](), False)
    request.features.append(String("heartbeat-v2"))
    return request^


def _offers_ssh(response: HeartbeatResponse) -> Bool:
    for i in range(len(response.features)):
        if response.features[i] == String(FEATURE):
            return True
    return False


def _shown(mut rig: ApiRig, node: String) raises -> Optional[SshReport]:
    """What `Hosts.Get` and `Hosts.List` answer of `node`'s SSH report; both must say the same."""
    var got = hosts_call(rig.api, "Get", caller(), Span(encode_proto(GetHostRequest(node.copy()))))
    assert_equal(got.status.code, GRPC_OK)
    var host = decode_proto[GetHostResponse](got.body.copy()).host.value().copy()
    var one = host.heartbeat.value().ssh.copy()
    var listed = hosts_call(rig.api, "List", caller(), Span(encode_proto(ListHostsRequest(UInt32(0), String()))))
    assert_equal(listed.status.code, GRPC_OK)
    var hosts = decode_proto[ListHostsResponse](listed.body.copy()).hosts.copy()
    var seen = 0
    for i in range(len(hosts)):
        if hosts[i].node_id == node:
            seen += 1
            var ssh = hosts[i].heartbeat.value().ssh.copy()
            assert_equal(Bool(ssh), Bool(one), "List and Get say the same")
            if ssh:
                assert_equal(ssh.value().applied_generation, one.value().applied_generation)
    assert_equal(seen, 1)
    return one^


# Proves: the report a gRPC heartbeat carries is what Hosts.Get and Hosts.List answer in the host's heartbeat, field for field; a later heartbeat replaces it, one
# that breaks a rule leaves the last shown, a heartbeat of a daemon that no longer announces the feature shows none, and a host that announces it over the JSON
# route, which carries no report, shows none.
# Catches: a field lost between the heartbeat handler and the operator's answer, a bad report shown, and a report kept for a host after its daemon stopped
# announcing the feature.
def test_hosts_answer_the_last_ssh_report_a_grpc_heartbeat_carried() raises:
    """Proves: 7 shown, a bad 8 leaves 7, 9 replaces it, none without the feature, none for a JSON-route host."""
    var rig = _rig()
    rig.hosts.hosts.enroll("s1", "storage", "")
    rig.hosts.hosts.enroll("s2", "storage", "")
    var who = _peer("s1")
    _ = _beat(rig, who, _heartbeat(Optional[SshReport](_applied(7))))
    var shown = _shown(rig, "s1").value().copy()
    assert_equal(shown.applied_generation, 7)
    assert_equal(shown.state, "applied")
    assert_equal(shown.detail, "keyword")
    assert_equal(len(shown.host_key_fingerprints), 1)
    var bad = _applied(8)
    bad.state = String("x") * 33
    _ = _beat(rig, who, _heartbeat(Optional[SshReport](bad^)))
    assert_equal(_shown(rig, "s1").value().applied_generation, 7)
    _ = _beat(rig, who, _heartbeat(Optional[SshReport](_applied(9))))
    assert_equal(_shown(rig, "s1").value().applied_generation, 9)
    _ = _beat(rig, who, _heartbeat(Optional[SshReport](_applied(9)), False))
    assert_false(Bool(_shown(rig, "s1")))
    var json = '{"platform":"linux-x86_64","version":"1.0","health":"healthy","agent_features":["heartbeat-v2","ssh-v1"]}'
    var headers = List[Header]()
    headers.append(Header("content-type", "application/json"))
    var request = ApiRequest("POST", "/v1/heartbeat", Surface(Surface.HEARTBEAT), List[UInt8](json.as_bytes()), headers^, "", _peer("s2"))
    assert_equal(heartbeat_answer(rig.api, request^).status, 200)
    assert_false(Bool(_shown(rig, "s2")))


# Proves: the address a heartbeat came from and the host keys it reports reach the book of the tunnels: a host that reported a set can have it pinned, and one whose
# heartbeat carried no address (a transport that names none) cannot; the address text the listener gives (`ip:port`) is read by the book
# (`canonical_address` of hostkeeper_coordinator_ssh, whose test reads each spelling).
# Catches: a tunnel that dials an address no heartbeat gave, and a pin of keys the host never reported.
def test_a_heartbeat_tells_the_book_where_the_host_was_heard_from() raises:
    """Proves: `not_reported` without an address, `pinned` with one."""
    var rig = _rig()
    var world = attach_ssh(rig, "agent-ssh-book")
    var operator = Caller.of_operator(Operator.named(TokenName.parse("operator")))
    var pin = PinHostKeysRequest(String("node-07"), _fingerprints())
    _ = _beat(rig, _peer("node-07"), _heartbeat(Optional[SshReport](_applied(1))))
    var refused = ssh_call(rig.api, "PinHostKeys", operator, Span(encode_proto(pin)))
    assert_equal(refused.status.code, GRPC_FAILED_PRECONDITION)
    assert_equal(refused.status.message, "not_reported")
    _ = _beat(rig, _peer("node-07", Optional[String]("192.0.2.7:50000")), _heartbeat(Optional[SshReport](_applied(1))))
    var pinned = ssh_call(rig.api, "PinHostKeys", operator, Span(encode_proto(pin)))
    assert_equal(pinned.status.code, GRPC_OK)
    assert_equal(decode_proto[HostKeysResponse](pinned.body.copy()).state, "pinned")
    _ = world^


def _fingerprints() -> List[String]:
    var out = List[String]()
    out.append(String(FP_A))
    return out^


# Proves: the report of a host that retires is forgotten with the host: the final heartbeat of a denied host whose update record is final releases it, and the SSH
# report it had is gone; a host that retires is heard for its final report only (no access is answered, no report noted).
# Catches: a report of a host that no longer exists, shown for ever in the operator's view.
def test_a_retired_hosts_ssh_report_is_forgotten() raises:
    """Proves: the report is kept after a heartbeat, and gone after the final report of a denied host."""
    var rig = _rig()
    rig.hosts.hosts.enroll("s1", "storage", "")
    var who = _peer("s1")
    _ = _beat(rig, who, _heartbeat(Optional[SshReport](_applied(7))))
    var id = HostId.parse("s1")
    assert_true(Bool(rig.api.ssh_reports.report_of(id)))
    _ = rig.hosts.hosts.deny_host("s1")
    var retiring = agent_call(rig.api, HEARTBEAT, who, Span(encode_proto(_heartbeat(Optional[SshReport](_applied(8))))))
    assert_equal(retiring.status.code, GRPC_PERMISSION_DENIED)
    assert_false(Bool(rig.api.ssh_reports.report_of(id)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
