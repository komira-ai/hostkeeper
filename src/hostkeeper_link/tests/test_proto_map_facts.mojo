# =============================================================================
# test_proto_map_facts.mojo -- the facts a heartbeat carries and a response
# pushes, through the conversions of `proto_map`, the JSON facts and the bound
# of the heartbeat: the deferrals of a running verify, the halt the host holds
# of a service, the facts of `facts-v1`, the repository set and a service's
# restarts.
# =============================================================================
#
# The port of crates/hostkeeper-link/src/proto_map_deferring_tests.rs,
# proto_map_local_halt_tests.rs (the JSON route's own test of the halt is in
# test_wire_map.mojo) and proto_map_facts_tests.rs. The tests of the Remote
# Login probe, the ssh report and access, and the Full Disk Access state are
# not ported with the reports the first Mojo daemon does not announce (README,
# "Not ported"). `the_restarts_of_a_service_go_out_as_its_field` is new: the
# restarts of a service are the one kept path of the health reports.
# =============================================================================

from json import parse_json_value
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import ServiceName, Version
from hostkeeper_proto.agent import (
    HeartbeatRequest,
    HeartbeatResponse,
    HostFacts,
    RepositorySet,
    VerdictAck,
)
from hostkeeper_proto.host_health import ServiceRestarts
from hostkeeper_proto.release import Repository

from hostkeeper_link.beat import (
    ANNOUNCED,
    Heartbeat,
    LocalHalt,
    OptionalFact,
    Platform,
    ServiceFacts,
    VerifyDeferrals,
    fit,
)
from hostkeeper_link.names import Reason
from hostkeeper_link.ports import HeldHalt, MAX_HEARTBEAT_BYTES, RecordedDeferrals
from hostkeeper_link.proto_map import heartbeat, reply
from hostkeeper_link.words import Health


# =============================================================================
# What the tests build.
# =============================================================================


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _reason(text: String) raises -> Reason:
    return Reason.new(text)


def _facts(name: String, at: String) raises -> ServiceFacts:
    return ServiceFacts(ServiceName.parse(name), Version.parse(at), Health.HEALTHY)


def _beat(var services: List[ServiceFacts]) raises -> Heartbeat:
    return Heartbeat(Platform.LINUX_X86_64, Version.parse("0.9.0"), ANNOUNCED(), services^, UInt64(0))


def _one(var facts: ServiceFacts) raises -> Heartbeat:
    var services = List[ServiceFacts]()
    services.append(facts^)
    return _beat(services^)


def _sent(beat: Heartbeat) raises -> HeartbeatRequest:
    return heartbeat(beat)


def _empty() -> HeartbeatResponse:
    """A response with nothing in it."""
    return HeartbeatResponse(
        None,
        List[String](),
        Dict[String, UInt64](),
        List[VerdictAck](),
        None,
        None,
        None,
        None,
        None,
        List[String](),
    )


def _deferring(reason: Optional[String], detail: Optional[String]) raises -> VerifyDeferrals:
    var held = Optional[Reason]()
    if reason:
        held = Optional[Reason](_reason(reason.value()))
    return VerifyDeferrals(UInt32(4), UInt32(3), held^, detail.copy(), Optional[UInt64](UInt64(1790000000)))


def _deferring_facts(deferring: Optional[VerifyDeferrals]) raises -> ServiceFacts:
    var facts = ServiceFacts(ServiceName.parse("tierstore"), Version.parse("0.3.211"), Health.HEALTHY)
    facts.updating = Optional[Version](Version.parse("0.3.212"))
    facts.deferring = deferring.copy()
    return facts^


def _halt(reason: Optional[String]) raises -> LocalHalt:
    var held = Optional[Reason]()
    if reason:
        held = Optional[Reason](_reason(reason.value()))
    return LocalHalt(UInt64(15), held^, Optional[UInt64](UInt64(600)))


def _halt_facts(halt: Optional[LocalHalt]) raises -> ServiceFacts:
    var facts = _facts("web", "1.0")
    facts.local_halt = halt.copy()
    return facts^


# =============================================================================
# The deferrals of a running verify.
# =============================================================================


# Proves the gRPC service entry carries a deferring `verify` as its `step`: the step `verify`, its run, and the count, last reason,
# last detail and time of the first deferral; deferrals with no reason or detail carry none, and facts with none carry no step.
# Catches what a host waits for dropped on the gRPC route, or a missing reason sent as an empty string.
def test_the_grpc_service_carries_a_deferring_verify_as_its_step() raises:
    var services = List[ServiceFacts]()
    var named = _deferring(Optional[String]("provider_busy"), Optional[String]("read refused"))
    var unnamed = _deferring(Optional[String](), Optional[String]())
    services.append(_deferring_facts(Optional[VerifyDeferrals](named^)))
    services.append(_deferring_facts(Optional[VerifyDeferrals](unnamed^)))
    services.append(_deferring_facts(Optional[VerifyDeferrals]()))
    var sent = _sent(_beat(services^))
    var first = sent.services[0].step.value().copy()
    assert_equal(first.name, "verify")
    assert_equal(first.attempt, UInt32(4))
    var deferrals = first.deferrals.value().copy()
    assert_equal(deferrals.count, UInt32(3))
    assert_equal(deferrals.reason.value(), "provider_busy")
    assert_equal(deferrals.detail.value(), "read refused")
    assert_equal(deferrals.since_unix.value(), UInt64(1790000000))
    var bare = sent.services[1].step.value().copy().deferrals.value().copy()
    assert_equal(bare.count, UInt32(3))
    assert_false(Bool(bare.reason))
    assert_false(Bool(bare.detail))
    assert_false(Bool(sent.services[2].step))


# Proves the facts as JSON name a deferring `verify` as `step` only when there is one, with the wire's names. Catches a `step` key
# (or a null) on facts with no deferrals, which the bound would count.
def test_the_facts_as_json_name_the_step_only_when_deferring() raises:
    var named = parse_json_value(
        _deferring_facts(
            Optional[VerifyDeferrals](_deferring(Optional[String]("provider_busy"), Optional[String]("read refused")))
        ).to_json()
    )
    var step = named.get("step")
    assert_equal(step.get("name").as_string(), "verify")
    assert_equal(step.get("attempt").as_int64(), Int64(4))
    var deferrals = step.get("deferrals")
    assert_equal(deferrals.get("count").as_int64(), Int64(3))
    assert_equal(deferrals.get("reason").as_string(), "provider_busy")
    assert_equal(deferrals.get("detail").as_string(), "read refused")
    assert_equal(deferrals.get("since_unix").as_int64(), Int64(1790000000))
    assert_false(parse_json_value(_deferring_facts(Optional[VerifyDeferrals]()).to_json()).has("step"))


# Proves the time of the first deferral is the heartbeat's time less the age the record gives, 0 for an age greater than that time,
# and none for an age that cannot be measured. Catches a time that underflows, or one made up for a stamp of another boot.
def test_the_first_deferral_is_dated_from_its_age() raises:
    var recorded_at = List[Optional[UInt64]]()
    var wanted = List[Optional[UInt64]]()
    recorded_at.append(Optional[UInt64](UInt64(400)))
    wanted.append(Optional[UInt64](UInt64(600)))
    recorded_at.append(Optional[UInt64](UInt64(1500)))
    wanted.append(Optional[UInt64](UInt64(0)))
    recorded_at.append(Optional[UInt64]())
    wanted.append(Optional[UInt64]())
    for i in range(len(recorded_at)):
        var recorded = RecordedDeferrals(UInt32(2), UInt32(1), None, None, recorded_at[i].copy())
        var read = VerifyDeferrals.at(recorded^, UInt64(1000))
        assert_equal(Bool(read.since_unix), Bool(wanted[i]), "age " + String(i))
        if wanted[i]:
            assert_equal(read.since_unix.value(), wanted[i].value())
    var zero = VerifyDeferrals.at(
        RecordedDeferrals(UInt32(2), UInt32(1), None, None, Optional[UInt64](UInt64(0))), UInt64(1000)
    )
    assert_equal(zero.attempt, UInt32(2))
    assert_equal(zero.count, UInt32(1))


# Proves the deferrals are an optional fact of their group: a heartbeat over its bound only for a deferring `verify` loses them with
# the deferral group, and keeps the service and its update. Catches a heartbeat not sent at all because of what a host waits for.
def test_a_heartbeat_over_its_bound_drops_the_deferrals_with_the_deferral() raises:
    var long = _repeat("x", MAX_HEARTBEAT_BYTES)
    var waiting = _deferring(Optional[String](), Optional[String](long^))
    var fitted = fit(_one(_deferring_facts(Optional[VerifyDeferrals](waiting^))))
    var dropped_deferral = False
    for i in range(len(fitted.dropped)):
        if fitted.dropped[i] == OptionalFact.DEFERRAL_DETAIL:
            dropped_deferral = True
    assert_true(dropped_deferral)
    var service = fitted.beat.services[0].copy()
    assert_false(Bool(service.deferring))
    assert_true(Bool(service.updating))


# =============================================================================
# The halt the host holds of a service.
# =============================================================================


# Proves the gRPC service entry carries the reason, generation and age of the halt the host holds, a halt with no reason carries
# none, and facts with no halt carry none. Catches a hold dropped on the gRPC route, or a missing reason sent as an empty string.
def test_the_grpc_service_carries_the_local_halt() raises:
    var services = List[ServiceFacts]()
    services.append(_halt_facts(Optional[LocalHalt](_halt(Optional[String]("disk_tainted")))))
    services.append(_halt_facts(Optional[LocalHalt](_halt(Optional[String]()))))
    services.append(_halt_facts(Optional[LocalHalt]()))
    var sent = _sent(_beat(services^))
    var carried = sent.services[0].local_halt.value().copy()
    assert_equal(carried.reason.value(), "disk_tainted")
    assert_equal(carried.generation, UInt64(15))
    assert_equal(carried.age_secs.value(), UInt64(600))
    var bare = sent.services[1].local_halt.value().copy()
    assert_false(Bool(bare.reason))
    assert_equal(bare.generation, UInt64(15))
    assert_false(Bool(sent.services[2].local_halt))


# Proves the facts as JSON name the halt only when the host holds one, with the wire's names. Catches a `local_halt` key (or a null)
# on facts that hold no halt.
def test_the_facts_as_json_name_the_local_halt_only_when_held() raises:
    var held = parse_json_value(_halt_facts(Optional[LocalHalt](_halt(Optional[String]("disk_tainted")))).to_json())
    var halt = held.get("local_halt")
    assert_equal(halt.get("reason").as_string(), "disk_tainted")
    assert_equal(halt.get("generation").as_int64(), Int64(15))
    assert_equal(halt.get("age_secs").as_int64(), Int64(600))
    var bare = LocalHalt(UInt64(15))
    var unnamed = parse_json_value(_halt_facts(Optional[LocalHalt](bare^)).to_json()).get("local_halt")
    assert_true(unnamed.get("reason").is_null())
    assert_equal(unnamed.get("generation").as_int64(), Int64(15))
    assert_true(unnamed.get("age_secs").is_null())
    assert_false(parse_json_value(_halt_facts(Optional[LocalHalt]()).to_json()).has("local_halt"))


# Proves the age of a halt is the seconds since the write, 0 for a write stamped after now, and none for a write time that is
# unknown. Catches an age that underflows on a future stamp.
def test_the_age_of_a_halt_is_taken_from_its_write_time() raises:
    var written = List[Optional[UInt64]]()
    var wanted = List[Optional[UInt64]]()
    written.append(Optional[UInt64](UInt64(400)))
    wanted.append(Optional[UInt64](UInt64(600)))
    written.append(Optional[UInt64](UInt64(1500)))
    wanted.append(Optional[UInt64](UInt64(0)))
    written.append(Optional[UInt64]())
    wanted.append(Optional[UInt64]())
    for i in range(len(written)):
        var age = LocalHalt.at(HeldHalt(UInt64(4), None, written[i].copy()), UInt64(1000)).age_secs
        assert_equal(Bool(age), Bool(wanted[i]), "write " + String(i))
        if wanted[i]:
            assert_equal(age.value(), wanted[i].value())


# =============================================================================
# The facts of `facts-v1`, the repository set and the restarts.
# =============================================================================


# Proves the generation the facts file holds goes out as `facts_generation`, 0 included, and a heartbeat with none leaves the field
# out. Catches a generation of 0 read as none, or a made-up one.
def test_the_facts_generation_goes_out_as_its_field() raises:
    var withit = _beat(List[ServiceFacts]())
    withit.facts_generation = Optional[UInt64](UInt64(12))
    assert_equal(_sent(withit).facts_generation.value(), UInt64(12))
    withit.facts_generation = Optional[UInt64](UInt64(0))
    assert_equal(_sent(withit).facts_generation.value(), UInt64(0))
    withit.facts_generation = Optional[UInt64]()
    assert_false(Bool(_sent(withit).facts_generation))


# Proves the facts of a response come in whole, as decoded, their labels by key, and a response with none has none. Catches facts
# checked or altered on the way, a label lost, or facts made up.
def test_a_response_keeps_its_facts_as_decoded() raises:
    var response = _empty()
    var labels = Dict[String, String]()
    labels["rack"] = "r12"
    labels["az"] = "b"
    response.facts = Optional[HostFacts](HostFacts(UInt64(6), String("web-04"), String("web"), labels^))
    var mapped = reply(response^)
    var facts = mapped.reply.facts.value().copy()
    assert_equal(facts.generation, UInt64(6))
    assert_equal(facts.host_id, "web-04")
    assert_equal(facts.host_group, "web")
    assert_equal(len(facts.labels), 2)
    assert_equal(facts.labels[0].key, "az")
    assert_equal(facts.labels[0].value, "b")
    assert_equal(facts.labels[1].key, "rack")
    assert_equal(facts.labels[1].value, "r12")
    assert_false(Bool(mapped.dropped))
    assert_false(Bool(reply(_empty()).reply.facts))


# Proves the set of a response comes in whole, as decoded, and a response with none has none. Catches a set checked or altered on
# the way, or an entry lost.
def test_a_response_keeps_its_repository_set_as_decoded() raises:
    var suites = List[String]()
    suites.append("stable")
    suites.append("testing")
    var components = List[String]()
    components.append("main")
    var fingerprints = List[String]()
    fingerprints.append(_repeat("AB", 20))
    var keyring = List[UInt8]()
    keyring.append(UInt8(0x99))
    keyring.append(UInt8(0))
    keyring.append(UInt8(1))
    keyring.append(UInt8(4))
    var entries = List[Repository]()
    entries.append(
        Repository(
            String("komira"),
            String("apt"),
            String("https://example.com/debian"),
            suites^,
            components^,
            fingerprints^,
            keyring^,
            String(""),
            String(""),
            List[UInt8](),
            String(""),
        )
    )
    var response = _empty()
    response.repositories = Optional[RepositorySet](RepositorySet(UInt64(9), _repeat("ef", 32), entries^))
    var mapped = reply(response^)
    var pushed = mapped.reply.repositories.value().copy()
    assert_equal(pushed.generation, UInt64(9))
    assert_equal(pushed.digest, _repeat("ef", 32))
    assert_equal(len(pushed.entries), 1)
    var entry = pushed.entries[0].copy()
    assert_equal(entry.name, "komira")
    assert_equal(entry.kind, "apt")
    assert_equal(entry.uri, "https://example.com/debian")
    assert_equal(len(entry.suites), 2)
    assert_equal(entry.suites[1], "testing")
    assert_equal(entry.components[0], "main")
    assert_equal(entry.fingerprints[0], _repeat("AB", 20))
    assert_equal(len(entry.keyring), 4)
    assert_equal(entry.keyring[0], UInt8(0x99))
    assert_false(Bool(mapped.dropped))
    assert_false(Bool(reply(_empty()).reply.repositories))


# Proves the restarts the observer reports for a service go out as `restarts` of its service entry, field for field, and a service
# with none sends none. Catches the restarts dropped on the way to the message, or sent for a service the observer reported none
# for.
def test_the_restarts_of_a_service_go_out_as_its_field() raises:
    var restarting = _facts("web", "1.0")
    restarting.restarts = Optional[ServiceRestarts](
        ServiceRestarts(UInt32(7), UInt32(2), String("exited"), Optional[Int32](Int32(3)))
    )
    var services = List[ServiceFacts]()
    services.append(restarting^)
    services.append(_facts("api", "1.0"))
    var sent = _sent(_beat(services^))
    var carried = sent.services[0].restarts.value().copy()
    assert_equal(carried.count, UInt32(7))
    assert_equal(carried.recent, UInt32(2))
    assert_equal(carried.last_result, "exited")
    assert_equal(carried.exit_status.value(), Int32(3))
    assert_false(Bool(sent.services[1].restarts))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
