# =============================================================================
# test_loop_features.mojo -- the client certificate the loop reads at every
# heartbeat, and the features a heartbeat announces and a reply advertises.
# =============================================================================
#
# The port of crates/hostkeeper-link/tests/heartbeat/certs.rs and features.rs.
# Not ported: the optional features of the sinks not ported (operator keys, ssh,
# prerequisites, maintenance, host health, private repository), and with them
# the world that keeps operator keys of the Rust test of the optional features:
# the same test holds the two optional features the first Mojo daemon has
# (repositories and facts). The executor of a world is a list of `SinkRule`s,
# where Rust gives a closure (see fakes_ports).
# =============================================================================

from hostkeeper_hook import Phase
from hostkeeper_wire.wire_report import MAX_FEATURES
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join

from hostkeeper_link.beat import ServiceFacts
from hostkeeper_link.fakes import identity
from hostkeeper_link.fakes_dispatch import FakePorts, Rig, World
from hostkeeper_link.fakes_ports import (
    FakeSink,
    SinkRule,
    forced,
    recorded,
    reply_of,
    reply_with,
    reply_without_order,
    service,
    update,
    verdict_of,
    version,
    reason,
)
from hostkeeper_link.heartbeater import DEFAULT_HEARTBEAT_SECS, Heartbeater, LoopFlagError, LoopFlags
from hostkeeper_link.order import DeferredReport, Order, Outcome, Reply, Verb
from hostkeeper_link.ports import BeatOutcome, CertState, ClientIdentity
from hostkeeper_link.words import ANNOUNCED, FORCE_ROLLBACK, Feature, Features


def _beat(mut heartbeater: Heartbeater[FakePorts]):
    _ = heartbeater.beat_once()


def _only_service(rig: Rig, beat: Int) -> ServiceFacts:
    return rig.world.link.beats()[beat].services[0].copy()


# Proves a daemon with no certificate says once what it waits for and makes no call, and that the first call after a pair
# appears is the next heartbeat; a change of what it waits for, or a pair that goes away again, is said once more. Catches a
# daemon that logs at every period, calls with an empty pair, or keeps waiting once the pair is there.
def test_no_certificate_says_once_that_it_is_not_enrolled_and_makes_no_call() raises:
    var rig = Rig.new(test_tmpdir(), "certs_none")
    rig.install([recorded("x", "1.0")])
    var current = join(join(rig.state(), "pki"), "current")
    rig.world.certs.set(CertState.not_enrolled(current))
    var heartbeater = rig.heartbeater()
    for _ in range(5):
        assert_true(heartbeater.beat_once() == BeatOutcome.not_enrolled())
    assert_equal(len(rig.world.link.calls()), 0)
    var waiting = "not enrolled: waiting for " + current
    var first: List[String] = [waiting]
    assert_true(rig.world.log.lines() == first)

    rig.world.certs.set(CertState.enrolled(identity("a")))
    assert_true(heartbeater.beat_once() == BeatOutcome.sent())
    assert_true(rig.world.link.calls()[0].identity == identity("a"))

    var other = join(join(rig.state(), "pki"), "gen-2")
    rig.world.certs.set(CertState.not_enrolled(current))
    _beat(heartbeater)
    rig.world.certs.set(CertState.not_enrolled(other))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_equal(len(rig.world.link.calls()), 1)
    var expected: List[String] = [waiting, waiting, "not enrolled: waiting for " + other]
    assert_true(rig.world.log.lines() == expected)


# Proves each call is made with the pair the source gives at that heartbeat. Catches a loop that keeps the pair it read first.
def test_each_call_uses_the_pair_the_source_gives_at_that_heartbeat() raises:
    var rig = Rig.new(test_tmpdir(), "certs_pair")
    var heartbeater = rig.heartbeater()
    _beat(heartbeater)
    rig.world.certs.set(CertState.enrolled(identity("b")))
    _beat(heartbeater)
    var calls = rig.world.link.calls()
    assert_equal(len(calls), 2)
    assert_true(calls[0].identity == identity("a"))
    assert_true(calls[1].identity == identity("b"))


# Proves a client identity writes its certificate's length and never its key. Catches a private key that shows in a log line
# or an error message through its text.
def test_a_client_identity_never_shows_its_key() raises:
    var pair = ClientIdentity(List[UInt8]("-----CERT-----".as_bytes()), List[UInt8]("secret key bytes".as_bytes()))
    assert_equal(String(pair), "ClientIdentity { certificate: 14 bytes, key: redacted }")
    assert_true(pair.certificate() == List[UInt8]("-----CERT-----".as_bytes()))
    assert_true(pair.key() == List[UInt8]("secret key bytes".as_bytes()))


# Proves the announced list is the eleven names in their order, within the wire's bound, and that a behaviour the last reply
# did not advertise is not used: with none advertised a deferral is reported as a failure before the commit point with no
# deferral report, a halt generation is not kept and a forced order is not run; once `deferred-v1` is advertised the deferral
# is reported as one; once it is no longer advertised the old shape is back. Catches a different list or order of names, a list
# the wire's reader would drop for being too long, and a loop that uses a feature its last reply did not advertise.
def test_features_announced_are_the_eleven_names_and_a_behaviour_needs_the_reply_to_advertise_it() raises:
    var names: List[String] = []
    for feature in ANNOUNCED():
        names.append(String(feature.as_str()))
    var expected_names: List[String] = [
        "deferred-v1",
        "halt-v1",
        "heartbeat-v2",
        "forced-v1",
        "order-v1",
        "verdict-acks-v1",
        "grpc-v1",
        "install-v1",
        "abort-v1",
        "clear-record-v1",
        "target-v1",
    ]
    assert_true(names == expected_names)
    assert_true(len(ANNOUNCED()) <= MAX_FEATURES)

    var world = World.with_orders(FakeSink.answering(SinkRule(Outcome.deferred(600)).because("drain_bound")))
    var rig = Rig.with_world(test_tmpdir(), "features_advertised", world^)
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var order = update("o-1", 1, "x", "2.0")

    # Beat 0: the coordinator advertises nothing and orders an update, which is deferred.
    rig.world.link.answer(reply_with(order))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    # Beat 1: the old shapes. The reply holds a halt generation and a forced order.
    var second = Reply()
    second.order = Optional[Order](forced("o-2", 1, "x", "2.0"))
    second.halt_generations.append((service("x"), UInt64(3)))
    rig.world.link.answer(second^)
    _beat(heartbeater)
    var old = _only_service(rig, 1)
    assert_true(old.last_update)
    var shown = old.last_update.value().copy()
    assert_true(shown.outcome == Outcome.failed())
    assert_true(shown.phase.value() == Phase.BEFORE_COMMIT)
    assert_false(old.deferred)
    assert_equal(len(rig.world.halts.heard_calls()), 0)
    assert_equal(rig.world.dispatch.pending(), 0)
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == order)

    # Beat 2's reply advertises `deferred-v1`: beat 3 reports the deferral as one.
    rig.world.link.answer(reply_without_order(Feature.DEFERRED_V1))
    _beat(heartbeater)
    _beat(heartbeater)
    var new = _only_service(rig, 3)
    assert_true(new.last_update.value().outcome == Outcome.deferred(600))
    assert_true(new.deferred.value() == DeferredReport(version("2.0"), reason("drain_bound"), 600))

    # Beat 3's reply advertises nothing again: beat 4 is in the old shape.
    _beat(heartbeater)
    var again = _only_service(rig, 4)
    assert_false(again.deferred)
    assert_true(again.last_update.value().outcome == Outcome.failed())
    for beat in rig.world.link.beats():
        assert_true(beat.features == ANNOUNCED())
    var lines: List[String] = [
        "order o-2 try 1 of x is not run: it is forced and the coordinator does not advertise forced-v1"
    ]
    assert_true(rig.world.log.lines() == lines)


# Proves a feature reads back from its name and a name the daemon does not know is no feature. Catches a feature read from a
# name it does not have, or an unknown name read as a feature.
def test_feature_names_read_back_and_an_unknown_name_is_no_feature() raises:
    for feature in ANNOUNCED():
        var read = Feature.parse(String(feature.as_str()))
        assert_true(read)
        assert_true(read.value() == feature)
    assert_false(Feature.parse("deferred-v2"))
    assert_false(Feature.parse(""))


def _in_announced(feature: Feature) -> Bool:
    for known in ANNOUNCED():
        if known == feature:
            return True
    return False


# Proves the optional features of the first Mojo daemon read back from their names, are not in the announced list, fit the
# wire's bound together with it, and are announced after it in the order repositories, facts by a host that has both. Catches
# a feature a daemon may announce that is not read from its name, announced lists longer than the wire's reader keeps, and a
# sink that is announced when the host has none.
def test_the_optional_features_read_back_and_fit_the_wire_limit() raises:
    var optional: List[Feature] = [Feature.REPOSITORIES_V1, Feature.FACTS_V1]
    for feature in optional:
        var read = Feature.parse(String(feature.as_str()))
        assert_true(read and read.value() == feature)
        assert_false(_in_announced(feature))
    assert_true(len(ANNOUNCED()) + 5 <= MAX_FEATURES)

    var plain = Rig.new(test_tmpdir(), "features_plain")
    var _hb1_plain = plain.heartbeater()
    _beat(_hb1_plain)
    assert_true(plain.world.link.beats()[0].features == ANNOUNCED())

    var keeping = Rig.with_world(test_tmpdir(), "features_keeping", World().managing_repositories().keeping_facts())
    var _hb2_keeping = keeping.heartbeater()
    _beat(_hb2_keeping)
    var features = ANNOUNCED()
    features.append(Feature.REPOSITORIES_V1)
    features.append(Feature.FACTS_V1)
    assert_true(keeping.world.link.beats()[0].features == features)


# Proves a halt is shown as one only to a coordinator that advertised `halt-v1`, and that a phase other than the halt is
# not changed. Catches a halt shown to a coordinator that did not advertise `halt-v1` (kbf's coordinator reads it as a plain
# failure), or hidden from one that did.
def test_a_halt_is_shown_as_one_only_with_halt_v1() raises:
    var halted = verdict_of(update("o-1", 1, "x", "2.0"), Outcome.failed())
    halted.phase = Optional[Phase](Phase.HALT)
    assert_false(halted.shaped(Features()).phase)
    assert_true(halted.shaped(Features.of([Feature.HALT_V1])).phase.value() == Phase.HALT)
    var failed = halted.copy()
    failed.phase = Optional[Phase](Phase.AFTER_COMMIT)
    assert_true(failed.shaped(Features()) == failed)
    var succeeded = verdict_of(update("o-1", 1, "x", "2.0"), Outcome.succeeded())
    assert_true(succeeded.shaped(Features()) == succeeded)


# Proves `force-rollback-v1` is named only after a reply advertised it: the first heartbeat names exactly the announced
# list; after a reply that advertises the feature the next names it too; after a reply that no longer advertises it, the
# announced list again. Catches the feature named to a coordinator that did not advertise it (a coordinator of an older
# release drops a list of more than 16 names whole), or not named once one did.
def test_force_rollback_v1_is_announced_only_after_a_reply_advertised_it() raises:
    var rig = Rig.new(test_tmpdir(), "features_force_rollback")
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(reply_without_order(Feature.FORCE_ROLLBACK_V1))
    _beat(heartbeater)
    _beat(heartbeater)
    _beat(heartbeater)
    var with_it = ANNOUNCED()
    with_it.append(FORCE_ROLLBACK)
    var beats = rig.world.link.beats()
    assert_equal(len(beats), 3)
    assert_true(beats[0].features == ANNOUNCED())
    assert_true(beats[1].features == with_it)
    assert_true(beats[2].features == ANNOUNCED())
    var read = Feature.parse("force-rollback-v1")
    assert_true(read and read.value() == FORCE_ROLLBACK)
    assert_false(_in_announced(FORCE_ROLLBACK))


# Proves a `force_rollback` goes to the executor as it came and its verdict is reported in the next heartbeat as an update's
# is, with its id, try and target, not forced. Catches a `force_rollback` the loop does not hand to the executor, or reports as
# a forced order.
def test_a_force_rollback_goes_to_the_executor_and_its_verdict_is_not_forced() raises:
    var rig = Rig.new(test_tmpdir(), "features_force_rollback_order")
    rig.install([recorded("x", "2.0")])
    var heartbeater = rig.heartbeater()
    var base = update("o-1", 1, "x", "1.0")
    var order = Order(base.id.copy(), 1, Verb.force_rollback(base.target().value().copy()))
    rig.world.link.answer(reply_with(order, Feature.FORCE_ROLLBACK_V1))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    _beat(heartbeater)
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == order)
    var shown = _only_service(rig, 1).last_update.value().copy()
    assert_true(shown == verdict_of(order, Outcome.succeeded()))
    assert_false(shown.forced)


def _refused(text: String) raises -> String:
    try:
        _ = LoopFlags.parse_secs(text)
    except e:
        return String(e)
    raise Error("--heartbeat-secs " + text + " was taken")


# Proves `--heartbeat-secs` is read as Rust reads a `NonZeroU64`: whole seconds, an optional `+`, leading zeros, up to
# `UInt64.max`; and that zero, an empty value, a sign alone, a minus, a fraction, a space and a value past `UInt64.max` are
# refused with the flag's text. Catches a parser that takes zero (a loop that never waits), wraps past the maximum, or refuses
# a value the Rust daemon accepts.
def test_heartbeat_secs_is_read_as_rust_reads_a_nonzero_u64() raises:
    assert_equal(LoopFlags().heartbeat_secs, DEFAULT_HEARTBEAT_SECS)
    assert_equal(LoopFlags.parse_secs("1").heartbeat_secs, UInt64(1))
    assert_equal(LoopFlags.parse_secs("30").heartbeat_secs, UInt64(30))
    assert_equal(LoopFlags.parse_secs("+15").heartbeat_secs, UInt64(15))
    assert_equal(LoopFlags.parse_secs("007").heartbeat_secs, UInt64(7))
    assert_equal(LoopFlags.parse_secs("18446744073709551615").heartbeat_secs, UInt64.max)
    assert_true(LoopFlags.parse_secs("5") == LoopFlags(5))
    assert_true(LoopFlags.parse_secs("5") != LoopFlags(6))
    assert_equal(_refused("0"), "--heartbeat-secs \"0\" is not a whole number of seconds, at least 1")
    for text in ["", "+", "00", "-5", "1.5", " 5", "5s", "18446744073709551616", "99999999999999999999"]:
        assert_equal(_refused(text), "--heartbeat-secs \"" + text + "\" is not a whole number of seconds, at least 1")
    assert_true(LoopFlagError("x") == LoopFlagError("x"))
    assert_true(LoopFlagError("x") != LoopFlagError("y"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
