# =============================================================================
# test_wire_map.mojo -- the loop's heartbeat as the frozen JSON route's wire
# carries it, and that route's answer as the loop's reply.
# =============================================================================
#
# The port of the mapping tests of crates/hostkeeper-link/tests/heartbeat/wire.rs
# and link.rs and of the JSON-route tests of the Rust proto_map and local-halt
# test modules. The Rust tests send each heartbeat through the real link and its
# TLS; here the mapping is held on its own (`heartbeat()` of `wire_map` gives
# the wire's heartbeat and `write()` the bytes the link sends), and the link's
# TLS, its request head, its refusal of a body over the bound and its log of an
# update that is not run are held in test_mtls_link.mojo.
#
# The recorded heartbeats are the files of the coordinator's recorded sequences
# (the test's `test_data`, as recorded/sequences/).
# =============================================================================

from json import parse_json_value
from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import ServiceName, Version
from hostkeeper_hook import Class, Phase
from hostkeeper_wire.answer import Answer
from hostkeeper_wire.heartbeat_read import read_heartbeat
from hostkeeper_wire.wire import (
    Agent,
    HEARTBEAT_PATH,
    Heartbeat as WireHeartbeat,
    MAX_HEARTBEAT_BYTES as WIRE_MAX_HEARTBEAT_BYTES,
    ServiceBeat as WireServiceBeat,
    UpdateResult as WireUpdateResult,
)
from hostkeeper_wire.wire_report import MAX_SERVICES, OrderId as WireOrderId

from hostkeeper_link.beat import (
    ANNOUNCED,
    Heartbeat,
    LocalHalt,
    Observed,
    Platform,
    Renewal,
    ServiceFacts,
)
from hostkeeper_link.names import OrderId, Reason
from hostkeeper_link.order import (
    DeferredReport,
    OrderRef,
    OrderResult,
    Outcome,
    Verb,
)
from hostkeeper_link.ports import Drift, MAX_HEARTBEAT_BYTES, MAX_SERVICES_PER_HEARTBEAT, Unsendable
from hostkeeper_link.words import Health, Liveness
from hostkeeper_link.wire_map import (
    NOT_READ,
    NO_SERVICE,
    NO_TERMS,
    heartbeat,
    refusal_line,
    reply,
)

comptime SEQUENCES = "recorded/sequences/"
"""The recorded sequences, one JSON file each."""
comptime ANNOUNCED_JSON = (
    '["deferred-v1","halt-v1","heartbeat-v2","forced-v1","order-v1","verdict-acks-v1","grpc-v1",'
    '"install-v1","abort-v1","clear-record-v1","target-v1"]'
)


# =============================================================================
# What the tests build.
# =============================================================================


def _service(text: String) raises -> ServiceName:
    return ServiceName.parse(text)


def _version(text: String) raises -> Version:
    return Version.parse(text)


def _reason(text: String) raises -> Reason:
    return Reason.new(text)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _digest() -> String:
    return _repeat("0a", 32)


def _facts(name: String, at: String) raises -> ServiceFacts:
    """A service at `at`, healthy, with nothing else to say but what the observer saw."""
    var facts = ServiceFacts(_service(name), _version(at), Health.HEALTHY)
    facts.observed = Optional[Observed](Observed(Liveness.RUNNING, Optional[Version](_version(at))))
    return facts^


def _beat(platform: Platform, agent: String, var services: List[ServiceFacts]) raises -> Heartbeat:
    return Heartbeat(platform, _version(agent), ANNOUNCED(), services^, UInt64(0))


def _one(var facts: ServiceFacts, agent: String = "0.9.0") raises -> Heartbeat:
    var services = List[ServiceFacts]()
    services.append(facts^)
    return _beat(Platform.LINUX_X86_64, agent, services^)


def _result(id: String, order_try: UInt64, target: String, outcome: Outcome) raises -> OrderResult:
    """A verdict of `outcome` for the order `id`, try `order_try`, to `target`."""
    return OrderResult(OrderRef(OrderId.new(id), order_try), _version(target), outcome)


def _body(beat: Heartbeat) raises -> String:
    """The bytes the JSON route sends for `beat`."""
    return heartbeat(beat).write()


def _refused(beat: Heartbeat) -> Optional[Unsendable]:
    """What `heartbeat()` refuses `beat` for, none when it maps."""
    try:
        _ = heartbeat(beat)
    except e:
        return Optional[Unsendable](e^)
    return Optional[Unsendable]()


def _recorded_body(file: String, step: Int) raises -> String:
    """The body of the step `step` of the recorded sequence `file`."""
    var document = parse_json_value(Path(String(SEQUENCES) + file).read_text())
    return document.get("steps").element_at(step).get("body").as_string()


def _answer(text: String) raises -> Answer:
    return Answer.parse_json(text)


# =============================================================================
# Out.
# =============================================================================


# Proves the wire's service limit is the loop's and the wire's byte bound is the loop's: 16 services and 16384 bytes. Catches a
# limit changed on one side alone.
def test_the_wire_service_limit_equals_the_proto_limit() raises:
    assert_equal(MAX_SERVICES, 16)
    assert_equal(MAX_SERVICES_PER_HEARTBEAT, MAX_SERVICES)
    assert_equal(WIRE_MAX_HEARTBEAT_BYTES, MAX_HEARTBEAT_BYTES)
    assert_equal(String(HEARTBEAT_PATH), "/v1/heartbeat")


# Proves, for the facts of the recorded heartbeat of kbf's agent that lists a service (sequence 11), that the bytes of the heartbeat
# are the recorded ones with only the additive `agent_features`, `agent` and `sent_unix` after them; and that the recorded heartbeat
# of a service with a halted verdict (sequence 10) reads as the same wire heartbeat as the mapped one without those and the order's
# id and try. Catches a drift of the wire shape.
def test_heartbeat_bytes_equal_the_recorded_kbf_shape_for_the_same_facts() raises:
    var recorded = _recorded_body("11-service-order-only-to-an-updater-that-sent-services.json", 3)
    var agent = String("0.0.19+g123456abcdef-1")
    var body = _body(_one(_facts("other", "1.0"), agent))
    assert_true(recorded.endswith("}]}"))
    var expected = String(recorded[byte=0 : recorded.byte_length() - 1])
    expected += ',"agent_features":' + String(ANNOUNCED_JSON)
    expected += ',"agent":{"name":"hostkeeper","version":"' + agent + '"},"sent_unix":0}'
    assert_equal(body, expected)

    var halted_recorded = _recorded_body("10-halt-generations-of-two-services.json", 8)
    var halted = _result("o-1", 1, "3.0", Outcome.failed())
    halted.phase = Optional[Phase](Phase.HALT)
    halted.reason = Optional[Reason](_reason("disk_tainted"))
    halted.detail = Optional[String]("not on the wire")
    var other = _facts("other", "1.0")
    other.last_update = Optional[OrderResult](halted^)
    var ours = heartbeat(_one(other^, "2.0"))
    assert_equal(len(ours.agent_features), 11)
    assert_equal(ours.agent.value().name.as_str(), "hostkeeper")
    assert_equal(ours.sent_unix.value(), UInt64(0))
    ours.agent_features = List[String]()
    ours.agent = Optional[Agent]()
    # kbf's agent said no time of its own; `sent_unix` is additive, as `agent` is.
    ours.sent_unix = Optional[UInt64]()
    # kbf's agent named no order; the order id and try are additive, as `agent` is.
    var stripped = List[WireServiceBeat]()
    for i in range(len(ours.services.value())):
        var entry = ours.services.value()[i].copy()
        if entry.last_update:
            var last = entry.last_update.value().copy()
            assert_equal(last.order_id.value().as_str(), "o-1")
            assert_equal(last.order_try.value(), UInt64(1))
            last.order_id = Optional[WireOrderId]()
            last.order_try = Optional[UInt64]()
            entry.last_update = Optional[WireUpdateResult](last^)
        stripped.append(entry^)
    ours.services = Optional[List[WireServiceBeat]](stripped^)
    assert_true(ours == WireHeartbeat.parse_json(halted_recorded))


# Proves every platform, health, phase, class and outcome, a running update, a deferral, the try a step record holds (written only
# for a service whose record holds one) and the facts that stay home (the observer's detail, the health detail, the forced flag, the
# verdict's detail) map to the wire's own words. Catches a word of the loop mapped to another word of the wire, a fact the wire has
# no field for sent anyway, and a deferred verdict sent as an outcome.
def test_every_word_of_a_heartbeat_is_the_wires() raises:
    var services = List[ServiceFacts]()
    var succeeded = _facts("s-a", "1.0")
    succeeded.updating = Optional[Version](_version("2.0"))
    succeeded.health_detail = Optional[String]("stays home")
    var done = _result("o-1", 1, "1.0", Outcome.succeeded())
    done.forced = True
    done.detail = Optional[String]("stays home")
    succeeded.last_update = Optional[OrderResult](done^)
    succeeded.record_try = Optional[UInt64](1)
    services.append(succeeded^)

    var names = List[String]()
    var healths = List[Health]()
    var phases = List[Phase]()
    var classes = List[Optional[Class]]()
    names.append("s-b")
    healths.append(Health.UNHEALTHY)
    phases.append(Phase.BEFORE_COMMIT)
    classes.append(Optional[Class](Class.RELEASE))
    names.append("s-c")
    healths.append(Health.ABSENT)
    phases.append(Phase.GATE_RELEASE)
    classes.append(Optional[Class](Class.ENVIRONMENT))
    names.append("s-d")
    healths.append(Health.HEALTHY)
    phases.append(Phase.GATE_ENVIRONMENT)
    classes.append(Optional[Class]())
    names.append("s-e")
    healths.append(Health.HEALTHY)
    phases.append(Phase.AFTER_COMMIT)
    classes.append(Optional[Class]())
    names.append("s-f")
    healths.append(Health.HEALTHY)
    phases.append(Phase.HALT)
    classes.append(Optional[Class]())
    for i in range(len(names)):
        var failed = _result("o-1", 1, "2.0", Outcome.failed())
        failed.phase = Optional[Phase](phases[i])
        failed.class_ = classes[i].copy()
        failed.reason = Optional[Reason](_reason("probe_failed"))
        var entry = _facts(names[i], "1.0")
        entry.health = healths[i]
        entry.last_update = Optional[OrderResult](failed^)
        services.append(entry^)

    var deferred = _facts("s-g", "1.0")
    var later = _result("o-1", 1, "2.0", Outcome.deferred(UInt64(60)))
    later.reason = Optional[Reason](_reason("drain_bound"))
    deferred.last_update = Optional[OrderResult](later^)
    deferred.deferred = Optional[DeferredReport](
        DeferredReport(_version("2.0"), _reason("drain_bound"), UInt64(60))
    )
    services.append(deferred^)

    var beat = _beat(Platform.DARWIN_ARM64, "0.9.0", services^)
    var failed_entry = String('"last_update":{"target":"2.0","outcome":"failed","phase":"')
    var expected = String('{"platform":"darwin-arm64","version":"0.9.0","health":"healthy","last_update":null,')
    expected += '"updating":null,"services":['
    expected += '{"name":"s-a","version":"1.0","health":"healthy","last_update":{"target":"1.0",'
    expected += '"outcome":"succeeded","order_id":"o-1","order_try":1},"updating":"2.0","record_try":1},'
    expected += '{"name":"s-b","version":"1.0","health":"unhealthy",' + failed_entry + 'before_commit",'
    expected += '"class":"release","reason":"probe_failed","order_id":"o-1","order_try":1},"updating":null},'
    expected += '{"name":"s-c","version":"1.0","health":"absent",' + failed_entry + 'gate_release",'
    expected += '"class":"environment","reason":"probe_failed","order_id":"o-1","order_try":1},"updating":null},'
    expected += '{"name":"s-d","version":"1.0","health":"healthy",' + failed_entry + 'gate_environment",'
    expected += '"reason":"probe_failed","order_id":"o-1","order_try":1},"updating":null},'
    expected += '{"name":"s-e","version":"1.0","health":"healthy",' + failed_entry + 'after_commit",'
    expected += '"reason":"probe_failed","order_id":"o-1","order_try":1},"updating":null},'
    expected += '{"name":"s-f","version":"1.0","health":"healthy",' + failed_entry + 'halt",'
    expected += '"reason":"probe_failed","order_id":"o-1","order_try":1},"updating":null},'
    expected += '{"name":"s-g","version":"1.0","health":"healthy","last_update":null,"updating":null,'
    expected += '"deferred":{"target":"2.0","reason":"drain_bound","retry_after_secs":60}}],'
    expected += '"agent_features":' + String(ANNOUNCED_JSON)
    expected += ',"agent":{"name":"hostkeeper","version":"0.9.0"},"sent_unix":0}'
    var mapped = heartbeat(beat)
    assert_equal(mapped.write(), expected)
    assert_true(WireHeartbeat.parse_json(expected) == mapped)
    var body = mapped.write()
    assert_false("stays home" in body)
    assert_false('"forced"' in body)
    assert_false("liveness" in body)

    var platforms = List[Platform]()
    var words = List[String]()
    platforms.append(Platform.LINUX_X86_64)
    words.append("linux-x86_64")
    platforms.append(Platform.LINUX_ARM64)
    words.append("linux-arm64")
    for i in range(len(platforms)):
        var text = _body(_beat(platforms[i], "0.9.0", List[ServiceFacts]()))
        assert_true(('"platform":"' + words[i] + '"') in text)
        assert_true('"services":[]' in text)


def _largest(ids: List[Int], reasons: List[Int]) raises -> Heartbeat:
    """The heartbeat of 16 services with every fact at the longest the wire's grammars allow, but for each service's
    order id and deferral reason, of `ids[n]` and `reasons[n]` bytes."""
    var longest = _repeat("1", 128)
    var services = List[ServiceFacts]()
    for n in range(16):
        var name = ((String("0") + String(n)) if n < 10 else String(n)) + _repeat("a", 62)
        var done = _result(_repeat("o", ids[n]), UInt64.max, longest, Outcome.succeeded())
        done.phase = Optional[Phase](Phase.GATE_ENVIRONMENT)
        done.class_ = Optional[Class](Class.ENVIRONMENT)
        done.reason = Optional[Reason](_reason(_repeat("r", 64)))
        var facts = ServiceFacts(_service(name), _version(longest), Health.UNHEALTHY)
        facts.updating = Optional[Version](_version(longest))
        facts.last_update = Optional[OrderResult](done^)
        facts.deferred = Optional[DeferredReport](
            DeferredReport(_version(longest), _reason(_repeat("r", reasons[n])), UInt64.max)
        )
        services.append(facts^)
    return _beat(Platform.LINUX_X86_64, longest, services^)


def _all(count: Int, value: Int) -> List[Int]:
    var out = List[Int]()
    for _ in range(count):
        out.append(value)
    return out^


def _shorten(mut lengths: List[Int], mut excess: Int):
    """Takes up to `excess` bytes from the slots of `lengths`, each keeping one."""
    for slot in range(len(lengths)):
        var cut = excess if excess < lengths[slot] - 1 else lengths[slot] - 1
        lengths[slot] -= cut
        excess -= cut


def _grow(mut lengths: List[Int]):
    """Adds one byte to the first slot below 64."""
    for slot in range(len(lengths)):
        if lengths[slot] < 64:
            lengths[slot] += 1
            return


# Proves the largest heartbeat the wire's grammars allow is over 16 KiB; that one shortened to exactly 16 KiB is written whole and
# the coordinator's reader keeps every service of it; and that one byte more is over the bound again. The refusal of a body over the
# bound, by its length and with nothing dialed, is the link's (test_mtls_link.mojo). Catches a heartbeat over the bound the
# coordinator reads, or one at it lost.
def test_a_heartbeat_over_the_bound_the_coordinator_reads_is_refused_and_one_at_it_is_sent() raises:
    var ids = _all(16, 64)
    var reasons = _all(16, 64)
    var length = _body(_largest(ids, reasons)).byte_length()
    assert_true(length > MAX_HEARTBEAT_BYTES)
    # Each byte taken from an order id or a reason is a byte of the JSON.
    var excess = length - MAX_HEARTBEAT_BYTES
    _shorten(ids, excess)
    _shorten(reasons, excess)
    assert_equal(excess, 0)

    var at_bound = _body(_largest(ids, reasons))
    assert_equal(at_bound.byte_length(), MAX_HEARTBEAT_BYTES)
    var bytes = List[UInt8]()
    bytes.extend(Span(at_bound.as_bytes()))
    var read = read_heartbeat(bytes, Optional[String]())
    assert_false(Bool(read.services_dropped))
    assert_false(Bool(read.extras_dropped))
    assert_equal(len(read.beat.services.value()), 16)

    if ids[15] < 64:
        _grow(ids)
    else:
        _grow(reasons)
    assert_equal(_body(_largest(ids, reasons)).byte_length(), MAX_HEARTBEAT_BYTES + 1)


# Proves a service name or a version outside the wire's grammars, wherever it is (the agent, a service, its update, its verdict, its
# deferral), is refused by name: the version `v2` for each version, the name `Web_1` for the name. Catches a heartbeat sent without
# a fact the wire cannot carry, or a refusal that does not name it.
def test_a_heartbeat_the_json_route_cannot_carry_is_refused_by_name() raises:
    var named = _refused(_one(_facts("Web_1", "1.0"), "1.0"))
    assert_true(named.value() == Unsendable.service_name("Web_1"))

    var running = _facts("web", "1.0")
    running.updating = Optional[Version](_version("v2"))
    var verdict_of = _facts("web", "1.0")
    verdict_of.last_update = Optional[OrderResult](_result("o-1", 1, "v2", Outcome.failed()))
    var deferral = _facts("web", "1.0")
    deferral.deferred = Optional[DeferredReport](
        DeferredReport(_version("v2"), _reason("drain_bound"), UInt64(1))
    )
    var bad = List[Heartbeat]()
    bad.append(_beat(Platform.LINUX_X86_64, "v2", List[ServiceFacts]()))
    bad.append(_one(_facts("web", "v2"), "1.0"))
    bad.append(_one(running^, "1.0"))
    bad.append(_one(verdict_of^, "1.0"))
    bad.append(_one(deferral^, "1.0"))
    for i in range(len(bad)):
        var refused = _refused(bad[i])
        assert_true(Bool(refused), "heartbeat " + String(i) + " is mapped")
        assert_true(refused.value() == Unsendable.version("v2"))
    assert_false(Bool(_refused(_one(_facts("web", "1.0"), "1.0"))))


# Proves a heartbeat says `sent_unix` always, and `cert_not_after_unix` and `last_renew_error` only when the enrollment loop gave
# them, and the coordinator's reader reads back what was sent. Catches the host's clock or certificate left off the JSON route, sent
# under other names, or sent when there is nothing to say.
def test_the_host_clock_and_certificate_go_out_on_the_json_route() raises:
    var full = _beat(Platform.LINUX_X86_64, "0.9.0", List[ServiceFacts]())
    full.sent_unix = UInt64(2000000123)
    full.renewal = Renewal(
        Optional[UInt64](UInt64(2000600000)), Optional[String]("renewal refused: host_excluded")
    )
    var body = _body(full)
    assert_true('"sent_unix":2000000123' in body)
    assert_true('"cert_not_after_unix":2000600000' in body)
    assert_true('"last_renew_error":"renewal refused: host_excluded"' in body)
    var read = WireHeartbeat.parse_json(body)
    assert_equal(read.sent_unix.value(), UInt64(2000000123))
    assert_equal(read.cert_not_after_unix.value(), UInt64(2000600000))
    assert_equal(read.last_renew_error.value(), "renewal refused: host_excluded")

    var none = _body(_beat(Platform.LINUX_X86_64, "0.9.0", List[ServiceFacts]()))
    assert_true('"sent_unix":0' in none)
    assert_false("cert_not_after_unix" in none)
    assert_false("last_renew_error" in none)


# Proves the JSON route sends no installers: a heartbeat that lists installers is the same body as one that lists none (the route is
# frozen; the installers go out on gRPC only). Catches the installers written into the JSON body the previous release's coordinator
# reads.
def test_the_json_body_carries_no_installers() raises:
    var plain = _one(_facts("other", "1.0"))
    var listed = plain.copy()
    listed.installers.append("hostkeeper-archive")
    assert_equal(_body(listed), _body(plain))
    assert_false("hostkeeper-archive" in _body(listed))


# Proves a service's drift is not in the body of the JSON route: the body of a heartbeat whose service has drift is the body of the
# same heartbeat without it. Catches the frozen JSON route given a field `drift`, which a coordinator of the release before would
# refuse or read as another fact.
def test_the_json_route_never_carries_a_drift() raises:
    var drifting = _facts("web", "1.0")
    drifting.drift = Optional[Drift](Drift(Optional[String]("2.0-1"), Optional[String]("1.0-1")))
    var withit = _body(_one(drifting^))
    var without = _body(_one(_facts("web", "1.0")))
    assert_equal(withit, without)
    assert_false("drift" in withit)


# Proves the frozen JSON route never carries a service's installer: its message has no field for it, and no key of that name appears
# in the body. Catches the installer leaking into the JSON route's body.
def test_the_json_route_never_carries_a_services_installer() raises:
    var tarball = _facts("web", "1.0")
    tarball.installer = Optional[String]("tarball")
    var body = _body(_one(tarball^))
    assert_false("installer" in body)
    assert_false("tarball" in body)


# Proves the JSON route sends no `local_halt`, on the heartbeat or on a service: the body of a heartbeat whose service holds a halt
# is the body of one that holds none. Catches the frozen JSON route given a field the release before would refuse or misread.
def test_the_json_route_sends_no_local_halt() raises:
    var held = _facts("web", "1.0")
    held.local_halt = Optional[LocalHalt](
        LocalHalt(UInt64(15), Optional[Reason](_reason("disk_tainted")), Optional[UInt64](UInt64(600)))
    )
    var withit = _body(_one(held^))
    var without = _body(_one(_facts("web", "1.0")))
    assert_equal(withit, without)
    assert_false("local_halt" in withit)


# =============================================================================
# In.
# =============================================================================


def _update(to: String) -> String:
    return (
        String('{"reply":"update","service":"web","version":"')
        + to
        + '","features":["deferred-v1","halt-v1","heartbeat-v2","forced-v1","order-v1","verdict-acks-v1",'
        + '"grpc-v1","install-v1","abort-v1","clear-record-v1","target-v1","unknown-v9"],'
        + '"halts":{"web":3,"-x":1}}'
    )


def _with_terms(service: String, version: String, id: String, order_try: Int) -> String:
    return (
        String('{"reply":"update","service":"')
        + service
        + '","version":"'
        + version
        + '","order_id":"'
        + id
        + '","order_try":'
        + String(order_try)
        + ',"package_digest":"'
        + _digest()
        + '"}'
    )


# Proves an update with no terms (a coordinator that sends none) is not given to the loop and comes back with why and the line the
# link logs; an update of the coordinator's legacy service names no service and says so; and the reply carries what the answer does
# carry: the features the daemon knows and the halt generations of the services it could run. The link logs the line once and again
# when it changes (test_mtls_link.mojo). Catches an update run without the terms every order must carry, or dropped without a word.
def test_an_update_without_its_terms_is_not_run_and_is_logged_once_per_change() raises:
    var mapped = reply(_answer(_update("2.0")))
    assert_true(Bool(mapped.update))
    assert_false(Bool(mapped.reply.order))
    assert_true(mapped.reply.features == ANNOUNCED())
    assert_equal(len(mapped.reply.halt_generations), 1)
    assert_equal(mapped.reply.halt_generations[0][0].as_str(), "web")
    assert_equal(mapped.reply.halt_generations[0][1], UInt64(3))
    assert_equal(
        refusal_line(mapped.update.value()),
        "error: the coordinator's update of web to 2.0 is not run: it carries no order id, try or package digest",
    )
    assert_equal(mapped.update.value().why, String(NO_TERMS))

    var changed = reply(_answer(_update("2.1")))
    assert_equal(
        refusal_line(changed.update.value()),
        "error: the coordinator's update of web to 2.1 is not run: it carries no order id, try or package digest",
    )
    assert_false(mapped.update.value() == changed.update.value())
    assert_true(mapped.update.value() == reply(_answer(_update("2.0"))).update.value())

    var nothing = reply(_answer('{"reply":"nothing","features":[],"halts":{}}'))
    assert_false(Bool(nothing.update))
    assert_equal(len(nothing.reply.features), 0)
    assert_equal(len(nothing.reply.halt_generations), 0)

    var legacy = reply(_answer('{"reply":"update","version":"3.0"}'))
    assert_equal(legacy.update.value().why, String(NO_SERVICE))
    assert_equal(
        refusal_line(legacy.update.value()),
        "error: the coordinator's update of the coordinator's legacy service to 3.0 is not run: it names no service",
    )


# Proves an update with its terms is the loop's update order, under the answer's service, version, order id, try and package digest,
# with nothing returned beside it; and terms whose order id, version or service the daemon cannot read (the wire's grammars are
# wider there) are not run and come back with why. Catches an update with its terms not run, run under another id, try or digest, or
# run with a word the daemon's grammars refuse.
def test_an_update_with_its_terms_is_the_loops_update_order() raises:
    var mapped = reply(_answer(_with_terms("web", "2.0", "update-0a1b", 3)))
    assert_false(Bool(mapped.update))
    var order = mapped.reply.order.value().copy()
    assert_equal(order.id.as_str(), "update-0a1b")
    assert_equal(order.order_try, UInt64(3))
    var target = order.target().value().copy()
    assert_equal(target.service.as_str(), "web")
    assert_equal(target.version.as_str(), "2.0")
    assert_equal(target.digest.as_str(), _digest())
    assert_false(Bool(target.index_digest))
    assert_false(Bool(target.entry))
    assert_true(order.verb == Verb.update(target^))

    var names = List[String]()
    var versions = List[String]()
    var ids = List[String]()
    names.append("web")
    versions.append("2.0")
    ids.append(".hidden")
    names.append("web")
    versions.append("2.0~rc1")
    ids.append("update-1")
    names.append("-web")
    versions.append("2.0")
    ids.append("update-1")
    for i in range(len(names)):
        var refused = reply(_answer(_with_terms(names[i], versions[i], ids[i], 1)))
        assert_false(Bool(refused.reply.order), ids[i] + " " + versions[i] + " " + names[i])
        assert_equal(
            refusal_line(refused.update.value()),
            "error: the coordinator's update of "
            + names[i]
            + " to "
            + versions[i]
            + " is not run: "
            + String(NOT_READ),
        )


# Proves the `acks` of an answer are the loop's acknowledgements in the answer's order, and one whose service name or order id the
# daemon's grammars refuse (the wire's are wider) is left out, with nothing returned beside the reply. Catches an acknowledgement
# dropped from the reply, or one the daemon cannot read kept.
def test_the_acks_of_an_answer_are_the_loops_when_the_daemon_reads_them() raises:
    var text = String('{"reply":"nothing","acks":[')
    text += '{"service":"web","order_id":"update-1","order_try":2},'
    text += '{"service":"-web","order_id":"update-1","order_try":1},'
    text += '{"service":"api","order_id":".hidden","order_try":1},'
    text += '{"service":"api","order_id":"force-3","order_try":1}]}'
    var mapped = reply(_answer(text))
    assert_false(Bool(mapped.update))
    assert_equal(len(mapped.reply.acknowledged), 2)
    var first = mapped.reply.acknowledged[0].copy()
    assert_equal(first.service.as_str(), "web")
    assert_equal(first.order.id.as_str(), "update-1")
    assert_equal(first.order.order_try, UInt64(2))
    var second = mapped.reply.acknowledged[1].copy()
    assert_equal(second.service.as_str(), "api")
    assert_equal(second.order.id.as_str(), "force-3")
    assert_equal(second.order.order_try, UInt64(1))
    assert_false(Bool(mapped.reply.order))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
