# =============================================================================
# test_beat_json.mojo -- the heartbeat's size-measuring JSON and the words of the heartbeat.
# =============================================================================
#
# The port of the heartbeat-JSON test of crates/hostkeeper-link/tests/heartbeat/types.rs
# (`the_heartbeat_json_has_the_wire_names`), of the tests of features.rs that need no loop
# (the announced names, the names read back, the optional features within the wire's
# limit, a halt shown as one only with `halt-v1`) and of the limit test of wire.rs
# (`the_wire_service_limit_equals_the_proto_limit`). The Rust tests of the same files that
# run the loop (`force_rollback_v1_is_announced_only_after_a_reply_advertised_it`, the
# deferral shapes of `features_announced_are_the_eleven_names_and_a_behaviour_needs_the_reply_to_advertise_it`
# and `a_force_rollback_goes_to_the_executor_and_its_verdict_is_not_forced`) are in the loop's
# test files.
#
# The JSON the Rust builds as a `serde_json::Value` is compact text here with the keys in
# byte order, which is what `Value::to_string` writes, so each expectation is the text.
# Tests with no Rust counterpart hold the optional keys of the JSON, the reports `at` a time
# and the equality of a heartbeat, which `fit` and the loop's tests rely on.
# =============================================================================

from hostkeeper_config import ServiceName, Version
from hostkeeper_hook import Class, Phase
from hostkeeper_proto.host_health import ServiceRestarts
from hostkeeper_wire.wire import MAX_HEARTBEAT_BYTES as WIRE_MAX_HEARTBEAT_BYTES
from hostkeeper_wire.wire_report import MAX_FEATURES, MAX_SERVICES
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_link.beat import (
    AGENT_NAME,
    DROP_ORDER,
    Heartbeat,
    LocalHalt,
    MAX_HEARTBEAT_BYTES,
    MAX_SERVICES_PER_HEARTBEAT,
    Observed,
    OptionalFact,
    Platform,
    Renewal,
    RootReason,
    ServiceFacts,
    TrustedRootFacts,
    VerifyDeferrals,
)
from hostkeeper_link.names import OrderId, PackageDigest, Reason
from hostkeeper_link.order import DeferredReport, OrderRef, OrderResult, Outcome
from hostkeeper_link.ports import Drift, HeldHalt, RecordedDeferrals
from hostkeeper_link.repositories import RepositoriesReport, RepositoryRefusal
from hostkeeper_link.words import ANNOUNCED, FACTS, FORCE_ROLLBACK, Feature, Features, Health, Liveness, REPOSITORIES


def _service(name: String) raises -> ServiceName:
    return ServiceName.parse(name)


def _version(text: String) raises -> Version:
    return Version.parse(text)


def _reason(text: String) raises -> Reason:
    return Reason.new(text)


def _verdict(id: String, order_try: UInt64, to: String, outcome: Outcome) raises -> OrderResult:
    return OrderResult(OrderRef(OrderId.new(id), order_try), _version(to), outcome)


def _beat(var services: List[ServiceFacts]) raises -> Heartbeat:
    return Heartbeat(Platform.DARWIN_ARM64, _version("0.9.0"), List[Feature](), services^, 0)


def _facts(name: String) raises -> ServiceFacts:
    return ServiceFacts(_service(name), _version("1.0"), Health.HEALTHY)


def _list_of(var one: ServiceFacts) -> List[ServiceFacts]:
    var out = List[ServiceFacts]()
    out.append(one^)
    return out^


# Proves each word of the heartbeat is spelled as the wire spells it, and the JSON the bound is measured on has the wire's
# keys and nests a verdict, a deferral and the observer's detail as the wire does; with a trusted root it adds its age when
# there is one and its reason, `none` for a root that needs no attention. Catches a word of the heartbeat spelled other than
# the wire spells it, a key of the heartbeat's JSON renamed, and a trusted root that is not counted.
def test_the_heartbeat_json_has_the_wire_names() raises:
    assert_equal(String(Platform.LINUX_X86_64.as_str()), "linux-x86_64")
    assert_equal(String(Platform.LINUX_ARM64.as_str()), "linux-arm64")
    assert_equal(String(Platform.DARWIN_ARM64.as_str()), "darwin-arm64")
    assert_equal(String(Health.HEALTHY.as_str()), "healthy")
    assert_equal(String(Health.UNHEALTHY.as_str()), "unhealthy")
    assert_equal(String(Health.ABSENT.as_str()), "absent")
    assert_equal(String(Liveness.RUNNING.as_str()), "running")
    assert_equal(String(Liveness.STOPPED.as_str()), "stopped")
    assert_equal(String(Liveness.TRANSITIONING.as_str()), "transitioning")
    assert_equal(String(Liveness.ABSENT.as_str()), "absent")
    assert_equal(String(Liveness.UNOBSERVED.as_str()), "unobserved")
    assert_equal(String(Liveness.UNMONITORED.as_str()), "unmonitored")
    assert_equal(String(Outcome.succeeded().as_str()), "succeeded")
    assert_equal(String(Outcome.failed().as_str()), "failed")
    assert_equal(String(Outcome.deferred(1).as_str()), "deferred")
    assert_equal(String(AGENT_NAME), "hostkeeper")

    var result = _verdict("o-1", 3, "2.0", Outcome.failed())
    result.phase = Optional[Phase](Phase.GATE_RELEASE)
    result.class_ = Optional[Class](Class.RELEASE)
    result.reason = Optional[Reason](_reason("probe_failed"))
    result.detail = Optional[String]("verify said no")
    var facts = ServiceFacts(
        _service("x"),
        _version("1.0"),
        Health.ABSENT,
        updating=Optional[Version](_version("2.0")),
        last_update=Optional[OrderResult](result^),
        deferred=Optional[DeferredReport](DeferredReport(_version("2.0"), _reason("drain_bound"), 5)),
        health_detail=Optional[String]("refused"),
        observed=Optional[Observed](Observed(Liveness.TRANSITIONING)),
        record_try=Optional[UInt64](3),
    )
    var features = List[Feature]()
    features.append(Feature.DEFERRED_V1)
    var beat = Heartbeat(Platform.DARWIN_ARM64, _version("0.9.0"), features^, _list_of(facts^), 0)
    var head = String('{"agent":{"name":"hostkeeper","version":"0.9.0"},"agent_features":["deferred-v1"],')
    head += '"platform":"darwin-arm64","sent_unix":0,"services":[{"deferred":{"reason":"drain_bound",'
    head += '"retry_after_secs":5,"target":"2.0"},"health":"absent","health_detail":"refused","installer":null,'
    head += '"last_update":{"class":"release","detail":"verify said no","forced":false,"order_id":"o-1","order_try":3,'
    head += '"outcome":"failed","phase":"gate_release","reason":"probe_failed","retry_after_secs":null,"target":"2.0"},'
    head += '"name":"x","observed":{"liveness":"transitioning","version":null},"record_try":3,"updating":"2.0",'
    head += '"version":"1.0"}]'
    assert_equal(beat.to_json(), head + "}")
    assert_equal(beat.encoded_len(), (head + "}").byte_length())

    # The trusted root counts toward the bound: its age when there is one, and its reason, `none` for a root that needs no
    # attention.
    var with_root = beat.copy()
    with_root.trusted_root = Optional[TrustedRootFacts](TrustedRootFacts(Optional[UInt64](7), None))
    assert_equal(with_root.to_json(), head + ',"trusted_root_age_secs":7,"trusted_root_reason":"none"}')
    var reasons = List[RootReason]()
    reasons.append(RootReason.STALE)
    reasons.append(RootReason.MISSING)
    reasons.append(RootReason.UNPARSEABLE)
    var words = List[String]()
    words.append("stale")
    words.append("missing")
    words.append("unparseable")
    for i in range(len(reasons)):
        assert_equal(String(reasons[i].as_str()), words[i])
        with_root.trusted_root = Optional[TrustedRootFacts](TrustedRootFacts(None, Optional[RootReason](reasons[i])))
        assert_equal(with_root.to_json(), head + ',"trusted_root_reason":"' + words[i] + '"}')
    var deferred = _verdict("o-1", 1, "2.0", Outcome.deferred(9))
    assert_true('"retry_after_secs":9' in deferred.to_json())


# Proves the optional facts of a service and of a heartbeat have their keys when they are set and none when they are not: the
# drift, the local halt, the health reason, the health body, the restarts and the deferring step of a service; the
# certificate's end and error, the installers, the repositories report and the facts generation of a heartbeat. Catches an
# optional fact that is not counted toward the bound, or a key written for a fact that is none.
def test_the_optional_facts_have_their_keys_only_when_they_are_set() raises:
    var plain = _facts("web")
    var plain_json = plain.to_json()
    assert_false('"drift"' in plain_json or '"local_halt"' in plain_json or '"health_reason"' in plain_json)
    assert_false('"health_body"' in plain_json or '"restarts"' in plain_json or '"step"' in plain_json)

    var full = _facts("web")
    full.drift = Optional[Drift](Drift(Optional[String]("2.0"), None))
    full.local_halt = Optional[LocalHalt](LocalHalt(4, Optional[Reason](_reason("operator")), Optional[UInt64](9)))
    full.health_reason = Optional[String]("not_ready")
    full.health_body = Optional[String]("down")
    full.restarts = Optional[ServiceRestarts](ServiceRestarts(2, 1, "failed", Optional[Int32](Int32(137))))
    full.deferring = Optional[VerifyDeferrals](
        VerifyDeferrals(2, 3, Optional[Reason](_reason("busy")), Optional[String]("later"), Optional[UInt64](100))
    )
    var text = full.to_json()
    assert_true('"drift":{"found":"2.0","recorded":null}' in text)
    assert_true('"local_halt":{"age_secs":9,"generation":4,"reason":"operator"}' in text)
    assert_true('"health_reason":"not_ready"' in text)
    assert_true('"health_body":"down"' in text)
    assert_true('"restarts":{"count":2,"exit_status":137,"last_result":"failed","recent":1}' in text)
    assert_true(
        '"step":{"attempt":2,"deferrals":{"count":3,"detail":"later","reason":"busy","since_unix":100},"name":"verify"}'
        in text
    )
    var no_exit = _facts("web")
    no_exit.restarts = Optional[ServiceRestarts](ServiceRestarts(0, 0, "", None))
    assert_true('"restarts":{"count":0,"exit_status":null,"last_result":"","recent":0}' in no_exit.to_json())
    var no_reason = _facts("web")
    no_reason.local_halt = Optional[LocalHalt](LocalHalt(1))
    assert_true('"local_halt":{"age_secs":null,"generation":1,"reason":null}' in no_reason.to_json())
    var bare_step = _facts("web")
    bare_step.deferring = Optional[VerifyDeferrals](VerifyDeferrals(1, 1))
    assert_true(
        '"step":{"attempt":1,"deferrals":{"count":1,"detail":null,"reason":null,"since_unix":null},"name":"verify"}'
        in bare_step.to_json()
    )

    var beat = _beat(List[ServiceFacts]())
    var base = beat.to_json()
    assert_equal(
        base,
        '{"agent":{"name":"hostkeeper","version":"0.9.0"},"agent_features":[],"platform":"darwin-arm64","sent_unix":0,'
        '"services":[]}',
    )
    beat.renewal = Renewal(Optional[UInt64](1700), Optional[String]("no route"))
    beat.installers.append("apt")
    beat.installers.append("tarball")
    beat.facts_generation = Optional[UInt64](7)
    beat.repositories = Optional[RepositoriesReport](RepositoriesReport(3, "d", None))
    var json = beat.to_json()
    assert_true('"cert_not_after_unix":1700' in json)
    assert_true('"last_renew_error":"no route"' in json)
    assert_true('"installers":["apt","tarball"]' in json)
    assert_true('"facts_generation":7' in json)
    assert_true('"repositories":{"digest":"d","generation":3,"refused":null}' in json)
    beat.repositories = Optional[RepositoriesReport](
        RepositoriesReport(2, "e", Optional[RepositoryRefusal](RepositoryRefusal(5, "f", "no")))
    )
    assert_true(
        '"repositories":{"digest":"e","generation":2,"refused":{"digest":"f","generation":5,"reason":"no"}}'
        in beat.to_json()
    )


# Proves a deferring report and a local halt at a time are measured back from it: the first deferral is dated `age` before
# now (at the epoch when the age is more than now, none when the age cannot be measured), and a hold written in the future is
# 0 seconds old, one with no write time has no age. Catches an age that wraps below zero, or a hold dated from the wrong end.
def test_a_report_at_a_time_is_measured_back_from_it() raises:
    var recorded = RecordedDeferrals(2, 3, Optional[Reason](_reason("busy")), Optional[String]("x"), Optional[UInt64](40))
    var deferring = VerifyDeferrals.at(recorded.copy(), 1000)
    assert_equal(deferring.since_unix.value(), UInt64(960))
    assert_equal(deferring.attempt, UInt32(2))
    assert_equal(deferring.count, UInt32(3))
    assert_equal(deferring.reason.value().as_str(), "busy")
    assert_equal(deferring.detail.value(), "x")
    assert_equal(VerifyDeferrals.at(recorded.copy(), 10).since_unix.value(), UInt64(0))
    assert_false(Bool(VerifyDeferrals.at(RecordedDeferrals(1, 1), 10).since_unix))

    var held = HeldHalt(3, Optional[Reason](_reason("operator")), Optional[UInt64](900))
    var halt = LocalHalt.at(held, 1000)
    assert_equal(halt.age_secs.value(), UInt64(100))
    assert_equal(halt.generation, UInt64(3))
    assert_equal(halt.reason.value().as_str(), "operator")
    assert_equal(LocalHalt.at(HeldHalt(3, None, Optional[UInt64](2000)), 1000).age_secs.value(), UInt64(0))
    assert_false(Bool(LocalHalt.at(HeldHalt(0), 1000).age_secs))


# Proves a heartbeat is equal to its copy and differs from it in any one fact, and that the facts compare by every field.
# Catches a heartbeat compared without one of its facts, so a changed fact reads as the heartbeat already sent.
def test_a_heartbeat_equals_its_copy_and_differs_in_any_fact() raises:
    var beat = _beat(_list_of(_facts("web")))
    assert_true(beat == beat.copy())
    var other = beat.copy()
    other.sent_unix = 1
    assert_true(beat != other)
    other = beat.copy()
    other.platform = Platform.LINUX_ARM64
    assert_true(beat != other)
    other = beat.copy()
    other.features.append(Feature.GRPC_V1)
    assert_true(beat != other)
    other = beat.copy()
    other.installers.append("apt")
    assert_true(beat != other)
    other = beat.copy()
    other.facts_generation = Optional[UInt64](1)
    assert_true(beat != other)
    other = beat.copy()
    other.repositories = Optional[RepositoriesReport](RepositoriesReport())
    assert_true(beat != other)
    other = beat.copy()
    other.trusted_root = Optional[TrustedRootFacts](TrustedRootFacts())
    assert_true(beat != other)
    other = beat.copy()
    other.renewal = Renewal(Optional[UInt64](1))
    assert_true(beat != other)
    other = beat.copy()
    other.agent_version = _version("1.0.0")
    assert_true(beat != other)
    other = beat.copy()
    other.services[0].health = Health.UNHEALTHY
    assert_true(beat != other)
    other = beat.copy()
    other.services[0].restarts = Optional[ServiceRestarts](ServiceRestarts(1, 1, "", None))
    assert_true(beat != other)
    other = beat.copy()
    other.services[0].restarts = Optional[ServiceRestarts](ServiceRestarts(1, 1, "", None))
    var same = other.copy()
    assert_true(other == same)
    same.services[0].restarts = Optional[ServiceRestarts](ServiceRestarts(1, 2, "", None))
    assert_true(other != same)
    assert_equal(String(beat), beat.to_json())


# Proves the names the daemon announces are the eleven of the Rust table in their order, within the wire's limit with every
# optional feature added; that the feature the loop adds are optional ones; and that the drop order lists the groups that
# exist. Catches an announced list that is not the eleven names (`install-v1`, `abort-v1`, `clear-record-v1` and `target-v1`
# last, the features of the orders the loop runs), or a list the wire's reader would drop for being too long.
def test_features_announced_are_the_eleven_names() raises:
    var names = List[String]()
    var announced = ANNOUNCED()
    for i in range(len(announced)):
        names.append(String(announced[i].as_str()))
    var expected = List[String]()
    expected.append("deferred-v1")
    expected.append("halt-v1")
    expected.append("heartbeat-v2")
    expected.append("forced-v1")
    expected.append("order-v1")
    expected.append("verdict-acks-v1")
    expected.append("grpc-v1")
    expected.append("install-v1")
    expected.append("abort-v1")
    expected.append("clear-record-v1")
    expected.append("target-v1")
    assert_true(names == expected)
    assert_true(len(announced) <= MAX_FEATURES)
    assert_true(len(announced) + 5 <= MAX_FEATURES)
    var order = DROP_ORDER()
    assert_equal(len(order), 5)
    assert_true(order[0] == OptionalFact.SERVICE_HEALTH_BODY and order[1] == OptionalFact.HEALTH_DETAIL)
    assert_true(order[2] == OptionalFact.DEFERRAL_DETAIL and order[3] == OptionalFact.OBSERVER_DETAIL)
    assert_true(order[4] == OptionalFact.UPDATE_LOG_TAIL)
    assert_equal(String(order[4]), "UpdateLogTail")
    assert_equal(String(OptionalFact.SERVICE_HEALTH_BODY), "ServiceHealthBody")
    assert_equal(String(OptionalFact.HEALTH_DETAIL), "HealthDetail")
    assert_equal(String(OptionalFact.DEFERRAL_DETAIL), "DeferralDetail")
    assert_equal(String(OptionalFact.OBSERVER_DETAIL), "ObserverDetail")


# Proves a feature is read from its name and a name the daemon does not know is no feature, for every feature, announced or
# not. Catches a feature read from a name it does not have, or a name the daemon does not know read as a feature.
def test_feature_names_read_back_and_an_unknown_name_is_no_feature() raises:
    var announced = ANNOUNCED()
    for i in range(len(announced)):
        assert_true(Feature.parse(String(announced[i].as_str())).value() == announced[i])
    for value in range(20):
        var feature = Feature(value)
        assert_true(Feature.parse(String(feature.as_str())).value() == feature)
    assert_false(Bool(Feature.parse("deferred-v2")))
    assert_false(Bool(Feature.parse("")))


# Proves the features a daemon may announce besides `ANNOUNCED` are read from their names and are not announced always, and
# that with all of them the list is within what the wire's reader keeps. Catches a feature a daemon may announce that is not
# read from its name, or announced lists that together are longer than the wire's reader keeps.
def test_the_optional_features_read_back_and_fit_the_wire_limit() raises:
    var optional = List[Feature]()
    optional.append(Feature.REPOSITORIES_V1)
    optional.append(Feature.FACTS_V1)
    optional.append(Feature.PRIVATE_REPOSITORY_V1)
    optional.append(Feature.OPERATOR_KEYS_V1)
    optional.append(Feature.PREREQUISITES_V1)
    var announced = Features.of(ANNOUNCED())
    for i in range(len(optional)):
        assert_true(Feature.parse(String(optional[i].as_str())).value() == optional[i])
        assert_false(announced.has(optional[i]))
    assert_true(REPOSITORIES == Feature.REPOSITORIES_V1 and FACTS == Feature.FACTS_V1)
    assert_true(FORCE_ROLLBACK == Feature.FORCE_ROLLBACK_V1)
    assert_false(announced.has(FORCE_ROLLBACK))
    assert_true(len(ANNOUNCED()) + len(optional) <= MAX_FEATURES)
    assert_true(announced.has(Feature.GRPC_V1))
    assert_true(announced == Features.of(ANNOUNCED()))
    assert_true(announced != Features())
    assert_equal(len(announced.list()), 11)
    assert_equal(String(Feature.SSH_V1), "ssh-v1")


# Proves a halt is shown as one only to a coordinator that advertised `halt-v1`, and no phase other than the halt changes.
# Catches a halt shown to a coordinator that did not advertise `halt-v1` as a halt (which reads it as a plain
# failure), or hidden from one that did; and a phase other than the halt changed.
def test_a_halt_is_shown_as_one_only_with_halt_v1() raises:
    var halted = _verdict("o-1", 1, "2.0", Outcome.failed())
    halted.phase = Optional[Phase](Phase.HALT)
    assert_false(Bool(halted.shaped(Features()).phase))
    var advertised = List[Feature]()
    advertised.append(Feature.HALT_V1)
    assert_true(halted.shaped(Features.of(advertised)).phase.value() == Phase.HALT)
    var failed = halted.copy()
    failed.phase = Optional[Phase](Phase.AFTER_COMMIT)
    assert_true(failed.shaped(Features()) == failed)
    var succeeded = _verdict("o-1", 1, "2.0", Outcome.succeeded())
    assert_true(succeeded.shaped(Features()) == succeeded)


# Proves a limit changed on one side alone is caught: the wire's service limit is the protobuf's and the loop's, and the
# wire's byte bound is the loop's. Catches a limit changed on one side alone.
def test_the_wire_service_limit_equals_the_proto_limit() raises:
    assert_equal(MAX_SERVICES, 16)
    assert_equal(MAX_SERVICES_PER_HEARTBEAT, MAX_SERVICES)
    assert_equal(WIRE_MAX_HEARTBEAT_BYTES, MAX_HEARTBEAT_BYTES)
    assert_equal(MAX_HEARTBEAT_BYTES, 16 * 1024)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
