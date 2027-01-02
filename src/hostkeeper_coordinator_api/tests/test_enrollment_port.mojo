# =============================================================================
# test_enrollment_port.mojo -- the port of the coordinator's real enrollment (`EnrollmentPort`) as the `Enrolling` this package asks of
# it: the calls of a host, the identity of a certificate it issued, the deny rows, the marks of a heartbeat, the hosts it lists, and
# the three agent calls that reach it through `agent_call`.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/tests/:
#
#   agent.rs      enroll_poll_and_renew_are_the_enrollments_own_answers   -> the same name
#                 renew_without_a_certificate_of_the_enrollment_ca_is_forbidden -> the same name
#                 an_enroll_carrying_a_mac_nonce_waits_for_an_operator     -> the same name
#   heartbeat.rs  a_denied_host_is_refused_denied_and_a_retiring_one_is_heard_for_its_final_report -> the same name
#                 (the slot it also frees is the fleet's: `release_if_final`, tested at its own level and, through `final_report`,
#                  by `test_heartbeat_route`; the Rust test's `body never read` flag is the refusal before the decode, below)
#   bmc.rs        a_heartbeats_bmc_is_kept_with_the_hosts_enrollment       -> the same name (the report the heartbeat carries, kept by
#                 `Enrolling.note_bmc`, which the port gives the enrollment's `note_bmc`)
#
# and what the Rust tests of crates/hostkeeper-coordinator/src/enrollment/tests/heartbeat.rs say of the coordinator's use of the
# enrollment: `an_enrolled_certificate_names_its_host...`, `two_live_daemons_on_one_id_are_duplicate` (the marks), over the port.
# New: copies of a port share one enrollment (decision 8).
#
# The enrollment under test is the enrollment package's own rig (`hostkeeper_coordinator_enrollment.testing.Rig` over `MemoryRecords`,
# the fixture CA, a settable clock): the records are a handle, so the test keeps a copy of them and reads and writes the deny rows
# and the approvals beside the port.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import CertificateTemplate, P256PrivateKey, certificate_self_sign
from proto_codec import decode_proto, encode_proto

from hostkeeper_coordinator_enrollment.identity import Admission
from hostkeeper_coordinator_enrollment.ops import MemoryOps
from hostkeeper_coordinator_enrollment.random import FixedRandom
from hostkeeper_coordinator_enrollment.rpc import Method
from hostkeeper_coordinator_enrollment.testing import AuditedLine, Rig, audited, enroll_request, mac_request, signed_poll
from hostkeeper_coordinator_fleet.clock import Time
from hostkeeper_coordinator_groups.testing import UNIX
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_decide.testing import KBF_ENTRY
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import Role, ServiceName
from hostkeeper_enrollment.store_approve import Decision, approve as store_approve
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.rows import RunningReport, ServiceReport
from hostkeeper_enrollment.store_reject import deny
from hostkeeper_enrollment.store_running import note_bmc as store_note_bmc, note_running as store_note_running
from hostkeeper_enrollment_store.store import RunningBmc
from hostkeeper_enrollment.testing import HostKey, NOW, SettableClock, decision, host_id
from hostkeeper_oidc.testing import FakeKeys, SettableClock as CiClock, SpentInMemory
from hostkeeper_proto.agent import (
    AgentInfo,
    BmcReport,
    CommitState,
    EnrollResponse,
    EnrollState,
    FullDiskAccess,
    Health,
    HeartbeatRequest,
    Platform,
    PollRequest,
    PollResponse,
    PollState,
    RenewRequest,
    RenewResponse,
    ServiceBeat,
    TrustedRootReason,
)
from hostkeeper_wire.names import HostId

from hostkeeper_coordinator_api.agent import agent_call
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrollment_port import EnrollmentPort
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import (
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_OK,
    GRPC_PERMISSION_DENIED,
    GrpcAnswer,
)
from hostkeeper_coordinator_api.testing import RigSetup, built_with
from hostkeeper_coordinator_api.types import Peer

comptime Port = EnrollmentPort[MemoryRecords, SettableClock, MemoryOps, FixedRandom]
comptime EnrolledApi = Api[Fake, Port, FakeKeys, SpentInMemory, CiClock]
comptime ENROLL = "/hostkeeper.agent.v1.Coordinator/Enroll"
comptime POLL = "/hostkeeper.agent.v1.Coordinator/Poll"
comptime RENEW = "/hostkeeper.agent.v1.Coordinator/Renew"
comptime HEARTBEAT = "/hostkeeper.agent.v1.Coordinator/Heartbeat"


struct _World(Movable):
    """An `Api` over a real enrollment, and the records, the clock and the audit the enrollment keeps, held beside it."""

    var api: EnrolledApi
    var records: MemoryRecords
    var clock: SettableClock
    var ops: MemoryOps

    def __init__(out self, var api: EnrolledApi, var records: MemoryRecords, var clock: SettableClock, var ops: MemoryOps):
        self.api = api^
        self.records = records^
        self.clock = clock^
        self.ops = ops^

    def store(self) -> EnrollmentStore[MemoryRecords]:
        """A store over the records the enrollment keeps."""
        return EnrollmentStore[MemoryRecords](self.records.copy())


def _world_over(var rig: Rig[MemoryRecords], var records: MemoryRecords) raises -> _World:
    var ops = rig.ops.copy()
    var clock = rig.clock.copy()
    var setup = RigSetup()
    setup.services_text = String(KBF_ENTRY)
    setup.legacy = Optional[String]("kbf")
    setup.role_prefix = String("urn:kbf:role:")
    setup.host_role_prefix = String("urn:kbf:host-role:")
    var fake = Fake()
    var time = Time.manual(UNIX)
    time.advance_secs(1000)
    var unix = UnixClock.fixed(UNIX + 1000)
    var api = built_with(fake, time, unix, Port(rig.enrollment_copy()), CiClock(setup.ci_now), setup)
    var world = _World(api^, records^, clock^, ops^)
    return world^


def _world() raises -> _World:
    """An `Api` over an enrollment with no host."""
    var records = MemoryRecords()
    var rig = Rig[MemoryRecords].over(records.copy(), NOW)
    return _world_over(rig^, records^)


def _enrolled_as(mut rig: Rig[MemoryRecords], key: HostKey, machine: String, host: String, role: String) raises -> List[UInt8]:
    """`key` enrolled from `machine`, approved as `host` in the role `role` (the Rust tests' `enrolled` approves `storage`, one of
    kbf's roles, so the fleet counts the host; `web` is no role of kbf) and its certificate taken by a poll: the certificate, DER."""
    _ = rig.enrollment.enroll(enroll_request(key, machine))
    var approved = Decision(
        host_id=host_id(host),
        role=Role(_checked=role.copy()),
        services=List[ServiceName](),
        replace=False,
        host_group=Optional[String](),
    )
    _ = store_approve(rig.enrollment.store, key.key_hash(), key.key_hash(), approved^, rig.clock.now_unix())
    var id = key.key_hash()
    var challenge = rig.enrollment.poll(PollRequest(id.to_hex(), List[UInt8](), List[UInt8]()))
    var issued = rig.enrollment.poll(signed_poll(key, id, Span(challenge.nonce)))
    if issued.state.number() != PollState.POLL_STATE_ISSUED:
        raise Error("the request was not issued")
    return issued.certificate_der.copy()


def _world_with_host(
    key: HostKey, machine: String, host: String, mut certificate: List[UInt8], role: String = String("web")
) raises -> _World:
    """An `Api` over an enrollment that approved `host` for `key` and issued it its certificate (written to `certificate`)."""
    var records = MemoryRecords()
    var rig = Rig[MemoryRecords].over(records.copy(), NOW)
    certificate = _enrolled_as(rig, key, machine, host, role)
    return _world_over(rig^, records^)


def _peer_of(der: List[UInt8]) -> Peer:
    return Peer(Optional[List[UInt8]](der.copy()), Optional[String]())


def _updater(name: String, host_role: String) raises -> List[UInt8]:
    var template = CertificateTemplate(UInt64(1), Int64(1_700_000_000), Int64(1_800_000_000), String("test"))
    template.uri_names.append("urn:kbf:role:updater")
    template.uri_names.append("urn:kbf:host-role:" + host_role)
    template.dns_names.append(name)
    template.client_auth = True
    return certificate_self_sign(template, P256PrivateKey.generate())


def _call(mut world: _World, peer: Peer, path: String, message: List[UInt8]) -> GrpcAnswer:
    return agent_call(world.api, path, peer, Span(message))


def _heartbeat_message(running: String, updating: Optional[String] = Optional[String]()) -> HeartbeatRequest:
    """The heartbeat of a host that runs kbf `running` (and is updating to `updating`) and sends no agent."""
    var services = List[ServiceBeat]()
    services.append(
        ServiceBeat(
            String("kbf"),
            running.copy(),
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
            None,
            None,
            None,
            None,
            None,
            None,
        )
    )
    return HeartbeatRequest(
        Platform(Platform.PLATFORM_LINUX_X86_64),
        Optional[AgentInfo](),
        List[String](),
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


# -- the port as an `Enrolling` ----------------------------------------------------------------


def test_copies_of_a_port_share_one_enrollment() raises:
    """Proves: a request made through one copy of the port is the one a poll through another copy finds, so the copies an `Api` and its seams hold are one enrollment."""
    var world = _world()
    var other = world.api.enrolled.copy()
    var key = HostKey.new()
    var enrolled_answer = world.api.enrolled.call(
        Method(Method.ENROLL), Span(encode_proto(enroll_request(key, "machine-1"))), Optional[List[UInt8]]()
    )
    var reply = decode_proto[EnrollResponse](enrolled_answer.copy())
    assert_equal(reply.request_id, key.key_hash().to_hex())
    var polled = other.call(
        Method(Method.POLL),
        Span(encode_proto(PollRequest(key.key_hash().to_hex(), List[UInt8](), List[UInt8]()))),
        Optional[List[UInt8]](),
    )
    var challenge = decode_proto[PollResponse](polled.copy())
    assert_true(len(challenge.nonce) > 0, "the other copy found the request and gave a nonce")


def test_admit_names_the_host_of_a_certificate_the_enrollment_issued_and_no_farm_certificate() raises:
    """Proves: `admit` of a certificate the enrollment issued is ADMITTED with the host id and role it was approved as, and of an updater's certificate of the farm CA, a self-signed one or bytes that are no certificate is UNKNOWN."""
    var key = HostKey.new()
    var certificate = List[UInt8]()
    var world = _world_with_host(key, "machine-1", "s1", certificate)
    var admitted = world.api.enrolled.admit(Span(certificate))
    assert_equal(admitted.kind, Admission.ADMITTED)
    assert_equal(admitted.identity.value().host_id.as_str(), "s1")
    assert_equal(admitted.identity.value().role.as_str(), "web")
    assert_equal(world.api.enrolled.admit(Span(_updater("d1", "daemon"))).kind, Admission.UNKNOWN)
    assert_equal(world.api.enrolled.admit(Span(List[UInt8](String("not DER").as_bytes()))).kind, Admission.UNKNOWN)


def test_admission_follows_the_deny_rows_for_any_host() raises:
    """Proves: a host nobody denied is ADMITTED (the farm's updaters too), a denied host whose update may be in flight is DENIED and retiring, `retire_host` makes the denial final (DENIED, not retiring), and a host the store knows nothing of stays admitted."""
    var key = HostKey.new()
    var certificate = List[UInt8]()
    var world = _world_with_host(key, "machine-1", "s1", certificate)
    var s1 = HostId.parse("s1")
    assert_equal(world.api.enrolled.admission(s1).kind, Admission.ADMITTED)
    assert_equal(world.api.enrolled.admission(HostId.parse("d1")).kind, Admission.ADMITTED)
    var store = world.store()
    assert_true(deny(store, host_id("s1")))
    var denied = world.api.enrolled.admission(s1)
    assert_equal(denied.kind, Admission.DENIED)
    assert_true(denied.retiring)
    world.api.enrolled.retire_host(s1)
    var final = world.api.enrolled.admission(s1)
    assert_equal(final.kind, Admission.DENIED)
    assert_false(final.retiring)
    assert_true(store.is_denied(host_id("s1")))
    assert_false(store.is_retiring(host_id("s1")))
    assert_equal(world.api.enrolled.admission(HostId.parse("d1")).kind, Admission.ADMITTED)


def test_two_live_daemons_on_one_id_are_duplicate() raises:
    """Proves: a host whose heartbeat names its machine is no duplicate until another machine speaks for the same id, and then it is, through the port's marks."""
    var key = HostKey.new()
    var certificate = List[UInt8]()
    var world = _world_with_host(key, "machine-1", "s1", certificate)
    var s1 = HostId.parse("s1")
    world.api.enrolled.note_heartbeat(s1)
    world.api.enrolled.report_live(s1, "machine-1")
    assert_false(world.api.enrolled.is_duplicate(s1))
    world.api.enrolled.report_live(s1, "machine-9")
    assert_true(world.api.enrolled.is_duplicate(s1))
    assert_false(world.api.enrolled.is_duplicate(HostId.parse("d1")))


def test_the_port_lists_the_hosts_the_enrollment_approved() raises:
    """Proves: the `EnrolledHosts` side of the port lists the approved hosts with their role and host group, finds one by its node id, and says it has an enrollment."""
    var key = HostKey.new()
    var certificate = List[UInt8]()
    var world = _world_with_host(key, "machine-1", "s1", certificate)
    assert_true(world.api.enrolled.has_enrollment())
    var hosts = world.api.enrolled.enrolled_hosts()
    assert_equal(len(hosts), 1)
    assert_equal(hosts[0].node_id, "s1")
    assert_equal(hosts[0].role, "web")
    assert_equal(world.api.enrolled.enrolled_host("s1").value().node_id, "s1")
    assert_false(Bool(world.api.enrolled.enrolled_host("nobody")))


def test_the_port_lists_the_bmc_the_enrollment_kept_for_a_host() raises:
    """Proves: a host's kept BMC (address, MAC, when it was accepted) reaches the host groups' row of the host, and a host with none has none.
    Catches: the console's discovery reading no BMC because the port dropped the field."""
    var key = HostKey.new()
    var certificate = List[UInt8]()
    var world = _world_with_host(key, "machine-1", "s1", certificate)
    assert_false(Bool(world.api.enrolled.enrolled_host("s1").value().bmc))
    var store = world.store()
    var id = host_id("s1")
    store_note_running(store, id, RunningReport(String("hostkeeper"), String("0.2.0"), List[ServiceReport]()), NOW + 5)
    var report = Optional[RunningBmc](RunningBmc(String("127.0.0.7"), String("0c:c4:7a:00:00:01"), UInt64(0)))
    store_note_bmc(store, id, report, NOW + 9)
    var kept = world.api.enrolled.enrolled_host("s1").value().bmc.copy()
    assert_true(Bool(kept))
    assert_equal(kept.value().ip, "127.0.0.7")
    assert_equal(kept.value().mac, "0c:c4:7a:00:00:01")
    assert_equal(kept.value().at_unix, NOW + 9)


# -- the three calls through the agent adapter --------------------------------------------------


def test_enroll_poll_and_renew_are_the_enrollments_own_answers() raises:
    """Proves: a host enrolls, is polled for a nonce, signs it after approval and is issued its certificate, renews with that certificate, each answer being the enrollment's, and a bad CSR is INVALID_ARGUMENT `bad_csr` and a poll nobody asked for NOT_FOUND `unknown_request`, with no body."""
    var world = _world()
    var key = HostKey.new()
    var request_id = key.key_hash().to_hex()

    var asked = _call(world, Peer(), String(ENROLL), encode_proto(enroll_request(key, "machine-1")))
    assert_equal(asked.status.code, GRPC_OK)
    var enrolled_reply = decode_proto[EnrollResponse](asked.body.copy())
    assert_equal(enrolled_reply.request_id, request_id)
    assert_equal(enrolled_reply.state.number(), EnrollState.ENROLL_STATE_PENDING)

    var challenge_answer = _call(
        world, Peer(), String(POLL), encode_proto(PollRequest(request_id, List[UInt8](), List[UInt8]()))
    )
    var challenge = decode_proto[PollResponse](challenge_answer.body.copy())
    assert_equal(challenge.state.number(), PollState.POLL_STATE_UNSPECIFIED)
    assert_true(len(challenge.nonce) > 0, "a nonce to sign")

    var store = world.store()
    _ = store_approve(store, key.key_hash(), key.key_hash(), decision("s1", False), world.clock.now_unix())
    var signed = signed_poll(key, key.key_hash(), Span(challenge.nonce))
    var issued_answer = _call(world, Peer(), String(POLL), encode_proto(signed))
    assert_equal(issued_answer.status.code, GRPC_OK)
    var issued = decode_proto[PollResponse](issued_answer.body.copy())
    assert_equal(issued.state.number(), PollState.POLL_STATE_ISSUED)
    assert_equal(issued.host_id, "s1")
    assert_true(len(issued.certificate_der) > 0)
    assert_true(issued.ca_bundle_pem.startswith("-----BEGIN CERTIFICATE-----"))

    var renewal = RenewRequest(key.pending_csr())
    var renewed_answer = _call(world, _peer_of(issued.certificate_der), String(RENEW), encode_proto(renewal))
    assert_equal(renewed_answer.status.code, GRPC_OK)
    var renewed = decode_proto[RenewResponse](renewed_answer.body.copy())
    assert_true(len(renewed.certificate_der) > 0)
    assert_true(renewed.certificate_der != issued.certificate_der)
    assert_equal(renewed.ca_bundle_pem, issued.ca_bundle_pem)

    var bad = enroll_request(key, "machine-2")
    bad.csr_der = List[UInt8](String("not a CSR").as_bytes())
    var refused = _call(world, Peer(), String(ENROLL), encode_proto(bad))
    assert_equal(refused.status.code, GRPC_INVALID_ARGUMENT)
    assert_equal(refused.status.message, "bad_csr")
    assert_equal(len(refused.body), 0)
    var nobody = _call(world, Peer(), String(POLL), encode_proto(PollRequest(String(), List[UInt8](), List[UInt8]())))
    assert_equal(nobody.status.code, GRPC_NOT_FOUND)
    assert_equal(nobody.status.message, "unknown_request")
    assert_equal(len(nobody.body), 0)


def test_renew_without_a_certificate_of_the_enrollment_ca_is_forbidden() raises:
    """Proves: a Renew with no certificate, and one with an updater's certificate of the farm CA, are each PERMISSION_DENIED `forbidden` from the enrollment's own check."""
    var world = _world()
    var renewal = encode_proto(RenewRequest(HostKey.new().pending_csr()))
    var callers = List[Peer]()
    callers.append(Peer())
    callers.append(_peer_of(_updater("d1", "daemon")))
    for i in range(len(callers)):
        var answer = _call(world, callers[i], String(RENEW), renewal.copy())
        assert_equal(answer.status.code, GRPC_PERMISSION_DENIED)
        assert_equal(answer.status.message, "forbidden")
        assert_equal(len(answer.body), 0)


def test_an_enroll_carrying_a_mac_nonce_waits_for_an_operator() raises:
    """Proves: an Enroll that carries a `mac_nonce` is answered PENDING as any request that waits for an operator and audited only as `enroll_requested` by the coordinator, so no approval is made by nonce."""
    var world = _world()
    var key = HostKey.new()
    var before = len(world.ops.entries())
    var nonce = List[UInt8](length=32, fill=7)
    var request = mac_request(key, "machine-mac", "C02XK1ABJG5J", Span(nonce))
    var answer = _call(world, Peer(), String(ENROLL), encode_proto(request))
    assert_equal(answer.status.code, GRPC_OK)
    var reply = decode_proto[EnrollResponse](answer.body.copy())
    assert_equal(reply.request_id, key.key_hash().to_hex())
    assert_equal(reply.state.number(), EnrollState.ENROLL_STATE_PENDING)
    var entries = world.ops.entries()
    assert_equal(len(entries) - before, 1)
    assert_equal(entries[before].by, "coordinator")
    assert_equal(entries[before].action, "enroll_requested")
    assert_false(Bool(entries[before].node_id))


def test_a_denied_host_is_refused_denied_and_a_retiring_one_is_heard_for_its_final_report() raises:
    """Proves: an enrolled host is answered until it is denied; a denied host that was updating is refused PERMISSION_DENIED `denied` with its report heard (it stays retiring), its final report is refused `denied` and ends the retirement, and a later heartbeat is refused `denied` before it is decoded."""
    var key = HostKey.new()
    var certificate = List[UInt8]()
    var world = _world_with_host(key, "machine-1", "s1", certificate, String("storage"))
    var who = _peer_of(certificate)
    var store = world.store()
    var s1 = host_id("s1")
    var heartbeat = String(HEARTBEAT)

    var first = _call(world, who, heartbeat, encode_proto(_heartbeat_message("1.0")))
    assert_equal(first.status.code, GRPC_OK)
    assert_equal(first.status.message, "")
    var updating = _heartbeat_message("1.0", Optional[String]("2.0"))
    assert_equal(_call(world, who, heartbeat, encode_proto(updating)).status.code, GRPC_OK)

    assert_true(deny(store, s1))
    var retiring = _call(world, who, heartbeat, encode_proto(updating))
    assert_equal(retiring.status.code, GRPC_PERMISSION_DENIED)
    assert_equal(retiring.status.message, "denied")
    assert_equal(len(retiring.body), 0)
    assert_true(store.is_retiring(s1), "its update is not final")

    var done = _call(world, who, heartbeat, encode_proto(_heartbeat_message("2.0")))
    assert_equal(done.status.code, GRPC_PERMISSION_DENIED)
    assert_equal(done.status.message, "denied")
    assert_false(store.is_retiring(s1), "the final report ends the retirement")
    assert_true(store.is_denied(s1))

    # Refused before the message is decoded: the body is no protobuf, the refusal is still `denied`.
    var unreadable = List[UInt8]()
    unreadable.append(0xFF)
    unreadable.append(0xFF)
    var later = _call(world, who, heartbeat, unreadable^)
    assert_equal(later.status.code, GRPC_PERMISSION_DENIED)
    assert_equal(later.status.message, "denied")


def _carrying(ip: String, mac: String) -> HeartbeatRequest:
    """The heartbeat of a daemon that runs kbf 1.0 and reports its BMC at `ip` with `mac`."""
    var request = _heartbeat_message("1.0")
    request.bmc = Optional[BmcReport](BmcReport(ip.copy(), mac.copy()))
    return request^


def _kept_ip(world: _World) raises -> String:
    var bmc = world.api.enrolled.enrolled_host("s1").value().bmc.copy()
    return bmc.value().ip.copy() if bmc else String("none")


# Proves: the BMC a gRPC heartbeat reports is kept with the host's enrollment from the host's first heartbeat; a later heartbeat with none leaves it kept; one with
# another address replaces it; a report that breaks a rule is answered OK like any heartbeat, counted under `bmc`, and leaves the one kept before.
# Catches: a report lost between the heartbeat handler and the store, a first heartbeat's report read before what the host runs is recorded and so dropped, a
# report cleared by a heartbeat without one, a newer address that does not replace the older one, and a broken report kept or refusing the heartbeat.
def test_a_heartbeats_bmc_is_kept_with_the_hosts_enrollment() raises:
    """Proves: none, then 192.0.2.12, still it, then 192.0.2.40, and a broken report counted once and not kept."""
    var key = HostKey.new()
    var certificate = List[UInt8]()
    var world = _world_with_host(key, "machine-1", "s1", certificate, String("storage"))
    var who = _peer_of(certificate)
    var heartbeat = String(HEARTBEAT)
    var mac = String("0c:c4:7a:00:00:01")
    assert_equal(_kept_ip(world), "none")
    assert_equal(_call(world, who, heartbeat, encode_proto(_carrying("192.0.2.12", mac))).status.code, GRPC_OK)
    assert_equal(_kept_ip(world), "192.0.2.12")
    assert_equal(_call(world, who, heartbeat, encode_proto(_heartbeat_message("1.0"))).status.code, GRPC_OK)
    assert_equal(_kept_ip(world), "192.0.2.12")
    assert_equal(_call(world, who, heartbeat, encode_proto(_carrying("192.0.2.40", mac))).status.code, GRPC_OK)
    assert_equal(_kept_ip(world), "192.0.2.40")
    assert_equal(world.api.coordinator.core.extras_dropped("bmc"), UInt64(0))
    assert_equal(_call(world, who, heartbeat, encode_proto(_carrying("0.0.0.0", mac))).status.code, GRPC_OK)
    assert_equal(_kept_ip(world), "192.0.2.40")
    assert_equal(world.api.coordinator.core.extras_dropped("bmc"), UInt64(1))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
