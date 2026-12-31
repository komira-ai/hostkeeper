# =============================================================================
# test_proto_map_reply.mojo -- the protobuf response as the loop's reply: the
# features, the halts, the acks and the order, each on fixed inputs.
# =============================================================================
#
# The port of the response-side tests of crates/hostkeeper-link/src/
# proto_map_tests.rs (the request-side ones are in test_proto_map_heartbeat.mojo).
# The generated Mojo messages have no equality, so an entry the order carries
# is compared by the bytes the codec writes for it.
#
# Not ported: the maintain order, which the first Mojo daemon does not run (it
# reads as an order of a verb the daemon does not run, the first test of the
# dropped orders).
# =============================================================================

from proto_codec import encode_proto
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import ServiceName, Version
from hostkeeper_proto.agent import (
    Abort,
    ClearHalt,
    ClearRecord,
    Force,
    ForceRollback,
    HeartbeatResponse,
    Install,
    Order as PbOrder,
    Uninstall,
    Update as PbUpdate,
    VerdictAck,
)
from hostkeeper_proto.release import Blob, Location, Target as PbTarget

from hostkeeper_link.names import OrderId, PackageDigest
from hostkeeper_link.order import Order, Target, Verb
from hostkeeper_link.proto_map import NOT_READ, NOT_RUN, reply


# =============================================================================
# What the tests build.
# =============================================================================


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _digest() -> String:
    return _repeat("0a", 32)


def _index_digest() -> String:
    """An index digest unlike the package digest."""
    return _repeat("cd", 32)


def _empty() -> HeartbeatResponse:
    """A response with nothing in it."""
    return HeartbeatResponse(
        None,  # order
        List[String](),
        Dict[String, UInt64](),
        List[VerdictAck](),
        None,  # repositories
        None,  # facts
        None,  # operator_keys
        None,  # prerequisites
        None,  # ssh
        List[String](),
    )


def _order(verb_no: Int) -> PbOrder:
    """The order `o-1`, try 2, with no verb set but the number the verb has: 1 update, 2 install, 3
    force_rollback, 4 force, 5 uninstall, 6 abort, 7 clear_halt, 8 clear_record."""
    return PbOrder(String("o-1"), UInt64(2), verb_no, None, None, None, None, None, None, None, None, None)


def _terms(service: String, version: String, digest: String) -> PbUpdate:
    return PbUpdate(service.copy(), version.copy(), digest.copy(), String(""), None)


def _update_order(var update: PbUpdate) -> HeartbeatResponse:
    var order = _order(1)
    order.update = Optional[PbUpdate](update^)
    var response = _empty()
    response.order = Optional[PbOrder](order^)
    return response^


def _force_of(index: String, picked: Optional[PbTarget]) -> Force:
    return Force(String("web"), String("2.0"), _digest(), UInt64(5), index.copy(), picked.copy())


def _install_of(index: String, picked: Optional[PbTarget]) -> Install:
    return Install(String("web"), String("2.0"), _digest(), index.copy(), picked.copy())


def _force_order(var force: Force) -> HeartbeatResponse:
    var order = _order(4)
    order.force = Optional[Force](force^)
    var response = _empty()
    response.order = Optional[PbOrder](order^)
    return response^


def _install_order(var install: Install) -> HeartbeatResponse:
    var order = _order(2)
    order.install = Optional[Install](install^)
    var response = _empty()
    response.order = Optional[PbOrder](order^)
    return response^


def _service_order(verb_no: Int, service: String) -> HeartbeatResponse:
    """The order `o-1` of the verb of `verb_no` (5 uninstall, 6 abort, 8 clear_record) on `service`."""
    var order = _order(verb_no)
    if verb_no == 5:
        order.uninstall = Optional[Uninstall](Uninstall(service.copy()))
    elif verb_no == 6:
        order.abort_ = Optional[Abort](Abort(service.copy()))
    else:
        order.clear_record = Optional[ClearRecord](ClearRecord(service.copy()))
    var response = _empty()
    response.order = Optional[PbOrder](order^)
    return response^


def _target(index: Optional[PackageDigest]) raises -> Target:
    """The target of the update of `web` to 2.0 of the tests."""
    return Target(
        ServiceName.parse("web"),
        Version.parse("2.0"),
        PackageDigest.new(_digest()),
        index.copy(),
        None,
    )


def _entry() -> PbTarget:
    """An entry with every field of the release message set, for the tests of the entry an order carries."""
    var locations = List[Location]()
    locations.append(Location(String("lan"), String("releases/web/2-0/web-archive")))
    var attested = List[Location]()
    attested.append(Location(String("github"), String("web/web-archive-sigstore")))
    return PbTarget(
        String("hostkeeper-archive"),
        locations^,
        _digest(),
        UInt64(4096),
        Optional[Blob](Blob(_index_digest(), UInt64(512), attested^)),
        None,  # manifest
        None,  # repository
        None,  # package_version
    )


def _is(left: Optional[Order], id: String, order_try: UInt64) -> Bool:
    """Whether `left` is an order of this id and try."""
    if not left:
        return False
    return left.value().id.as_str() == id and left.value().order_try == order_try


# =============================================================================
# Tests.
# =============================================================================


# Proves a response with nothing in it is the loop's default reply, and nothing is dropped. Catches a default made up of something:
# an order, a feature, a halt or an ack out of nothing.
def test_an_empty_response_is_the_default_reply() raises:
    var mapped = reply(_empty())
    assert_false(Bool(mapped.reply.order))
    assert_equal(len(mapped.reply.features), 0)
    assert_equal(len(mapped.reply.halt_generations), 0)
    assert_equal(len(mapped.reply.acknowledged), 0)
    assert_false(Bool(mapped.reply.repositories))
    assert_false(Bool(mapped.reply.facts))
    assert_equal(len(mapped.reply.health_written), 0)
    assert_false(Bool(mapped.dropped))


# Proves the features the daemon knows are kept in the coordinator's order and the ones it does not are dropped, and that the halt
# generations of the services the daemon could run come in the order of the names, a name outside the grammar naming none. Catches a
# feature kept that the daemon cannot use, an order of the halts that depends on the response's, or a halt of a name outside the
# grammar.
def test_a_response_keeps_the_known_features_and_the_halts_of_valid_names_in_order() raises:
    var response = _empty()
    response.features.append("halt-v1")
    response.features.append("future-v9")
    response.features.append("grpc-v1")
    response.halt_generations["web"] = UInt64(2)
    response.halt_generations["a/b"] = UInt64(9)
    response.halt_generations["api"] = UInt64(1)
    response.halt_generations[""] = UInt64(4)
    var mapped = reply(response^)
    assert_equal(len(mapped.reply.features), 2)
    assert_equal(mapped.reply.features[0].as_str(), "halt-v1")
    assert_equal(mapped.reply.features[1].as_str(), "grpc-v1")
    assert_equal(len(mapped.reply.halt_generations), 2)
    assert_equal(mapped.reply.halt_generations[0][0].as_str(), "api")
    assert_equal(mapped.reply.halt_generations[0][1], UInt64(1))
    assert_equal(mapped.reply.halt_generations[1][0].as_str(), "web")
    assert_equal(mapped.reply.halt_generations[1][1], UInt64(2))
    assert_equal(len(mapped.reply.acknowledged), 0)


# Proves an ack of a readable service and order id is the loop's, in the response's order, and one whose service name or order id
# the daemon's grammars refuse is dropped. Catches an ack kept that the daemon cannot name, or one lost.
def test_acks_are_kept_when_readable_and_dropped_otherwise() raises:
    var response = _empty()
    response.acks.append(VerdictAck(String("web"), String("o-1"), UInt64(2)))
    response.acks.append(VerdictAck(String("a/b"), String("o-1"), UInt64(1)))
    response.acks.append(VerdictAck(String("api"), String(".hidden"), UInt64(1)))
    response.acks.append(VerdictAck(String("api"), String("force-3"), UInt64(1)))
    var mapped = reply(response^)
    assert_equal(len(mapped.reply.acknowledged), 2)
    var first = mapped.reply.acknowledged[0].copy()
    assert_equal(first.service.as_str(), "web")
    assert_equal(first.order.id.as_str(), "o-1")
    assert_equal(first.order.order_try, UInt64(2))
    var second = mapped.reply.acknowledged[1].copy()
    assert_equal(second.service.as_str(), "api")
    assert_equal(second.order.id.as_str(), "force-3")
    assert_equal(second.order.order_try, UInt64(1))


# Proves an `update` order is the loop's update order with its id, try and terms, a `force` order is the loop's forced one, an
# `install` its install with the same terms, and an `uninstall`, an `abort` and a `clear_record` the loop's of the service they
# name. Catches a verb read as another, or an order whose id, try or terms are lost.
def test_every_verb_the_loop_runs_is_its_order() raises:
    var target = _target(Optional[PackageDigest]())
    var updated = reply(_update_order(_terms("web", "2.0", _digest())))
    assert_true(_is(updated.reply.order, "o-1", UInt64(2)))
    assert_true(updated.reply.order.value().verb == Verb.update(target.copy()))
    assert_false(Bool(updated.dropped))

    var forced = reply(_force_order(_force_of("", None)))
    assert_true(_is(forced.reply.order, "o-1", UInt64(2)))
    assert_true(forced.reply.order.value().verb == Verb.force(target.copy()))
    assert_false(Bool(forced.dropped))

    var installed = reply(_install_order(_install_of("", None)))
    assert_true(_is(installed.reply.order, "o-1", UInt64(2)))
    assert_true(installed.reply.order.value().verb == Verb.install(target.copy()))
    assert_false(Bool(installed.dropped))

    var web = ServiceName.parse("web")
    var uninstalled = reply(_service_order(5, "web"))
    assert_true(_is(uninstalled.reply.order, "o-1", UInt64(2)))
    assert_true(uninstalled.reply.order.value().verb == Verb.uninstall(web.copy()))
    assert_false(Bool(uninstalled.dropped))
    var aborted = reply(_service_order(6, "web"))
    assert_true(_is(aborted.reply.order, "o-1", UInt64(2)))
    assert_true(aborted.reply.order.value().verb == Verb.abort(web.copy()))
    assert_false(Bool(aborted.dropped))
    var cleared = reply(_service_order(8, "web"))
    assert_true(_is(cleared.reply.order, "o-1", UInt64(2)))
    assert_true(cleared.reply.order.value().verb == Verb.clear_record(web.copy()))
    assert_false(Bool(cleared.dropped))


# Proves an `update`, a `force` and an `install` that carry an index digest give the loop an order whose target holds it beside the
# package digest, and one that carries none (an older coordinator) gives a target with no index digest. Catches an index digest
# dropped, put in the package digest's place, or made up when the order names none.
def test_an_index_digest_of_an_order_is_kept_and_an_empty_one_is_none() raises:
    var wanted = PackageDigest.new(_index_digest())
    var carried = List[HeartbeatResponse]()
    carried.append(_update_order(PbUpdate(String("web"), String("2.0"), _digest(), _index_digest(), None)))
    carried.append(_force_order(_force_of(_index_digest(), None)))
    carried.append(_install_order(_install_of(_index_digest(), None)))
    for i in range(len(carried)):
        var mapped = reply(carried[i])
        assert_false(Bool(mapped.dropped))
        var target = mapped.reply.order.value().target().value().copy()
        assert_true(target.index_digest.value() == wanted)
        assert_equal(target.digest.as_str(), _digest())
    var none = reply(_update_order(_terms("web", "2.0", _digest())))
    assert_false(Bool(none.reply.order.value().target().value().index_digest))


# Proves an index digest that is not 64 lower-case hex digits makes the order unreadable, as a bad package digest does: not given to
# the loop, and dropped naming why. Catches a bad index digest run, or kept as none.
def test_a_malformed_index_digest_drops_the_order() raises:
    var bad = List[String]()
    bad.append("not-a-digest")
    bad.append(_index_digest().upper())
    bad.append(_repeat("cd", 31))
    for i in range(len(bad)):
        var verbs = List[HeartbeatResponse]()
        verbs.append(_update_order(PbUpdate(String("web"), String("2.0"), _digest(), bad[i].copy(), None)))
        verbs.append(_install_order(_install_of(bad[i], None)))
        for j in range(len(verbs)):
            var mapped = reply(verbs[j])
            assert_false(Bool(mapped.reply.order), bad[i])
            assert_equal(mapped.dropped.value().why, String(NOT_READ))


# Proves a `force_rollback` is the loop's order of that verb with its id, try and every term, and one with no index digest and no
# entry gives a target with neither. Catches a `force_rollback` dropped as a verb the loop does not run, or read as an `update`
# (which the daemon refuses below the running version).
def test_a_force_rollback_is_the_loops_order_with_its_terms() raises:
    var bare_order = _order(3)
    bare_order.force_rollback = Optional[ForceRollback](
        ForceRollback(String("web"), String("1.0"), _digest(), String(""), None)
    )
    var bare_response = _empty()
    bare_response.order = Optional[PbOrder](bare_order^)
    var bare = reply(bare_response^)
    assert_false(Bool(bare.dropped))
    var plain = Target(
        ServiceName.parse("web"), Version.parse("1.0"), PackageDigest.new(_digest()), None, None
    )
    assert_true(bare.reply.order.value().verb == Verb.force_rollback(plain^))

    var full_order = _order(3)
    full_order.force_rollback = Optional[ForceRollback](
        ForceRollback(String("web"), String("1.0"), _digest(), _index_digest(), Optional[PbTarget](_entry()))
    )
    var full_response = _empty()
    full_response.order = Optional[PbOrder](full_order^)
    var full = reply(full_response^)
    assert_false(Bool(full.dropped))
    assert_true(_is(full.reply.order, "o-1", UInt64(2)))
    var target = full.reply.order.value().target().value().copy()
    assert_equal(target.version.as_str(), "1.0")
    assert_equal(target.index_digest.value().as_str(), _index_digest())
    assert_equal(encode_proto(target.entry.value().as_target()), encode_proto(_entry()))
    assert_true(full.reply.order.value().verb == Verb.force_rollback(target^))


# Proves an order of a verb the daemon does not run (a halt clear, a maintain), and one with no verb, is not given to the loop and
# comes back with why and which. Catches an order run that the daemon has no verb for, or dropped without a word.
def test_an_order_of_another_verb_or_none_is_dropped_with_why() raises:
    var clear = _order(7)
    clear.clear_halt = Optional[ClearHalt](ClearHalt(String("web"), UInt64(2)))
    var halted = _empty()
    halted.order = Optional[PbOrder](clear^)
    var no_verb = _empty()
    no_verb.order = Optional[PbOrder](_order(0))
    var maintain = _empty()
    maintain.order = Optional[PbOrder](_order(9))
    var cases = List[HeartbeatResponse]()
    cases.append(halted^)
    cases.append(no_verb^)
    cases.append(maintain^)
    for i in range(len(cases)):
        var mapped = reply(cases[i])
        assert_false(Bool(mapped.reply.order))
        var dropped = mapped.dropped.value().copy()
        assert_equal(dropped.what, 'order "o-1"')
        assert_equal(dropped.why, String(NOT_RUN))


# Proves an order of any verb the loop runs with a word the daemon's grammars refuse (service, version, digest or order id) is not
# given to the loop and comes back naming the verb. Catches an order run with a word the daemon cannot read, or dropped under the
# wrong verb.
def test_an_order_with_an_unreadable_word_is_dropped_with_why() raises:
    var services = List[String]()
    var versions = List[String]()
    var digests = List[String]()
    services.append("a/b")
    versions.append("2.0")
    digests.append(_digest())
    services.append("web")
    versions.append("")
    digests.append(_digest())
    services.append("web")
    versions.append("2.0")
    digests.append("not-a-digest")
    for i in range(len(services)):
        var mapped = reply(_update_order(_terms(services[i], versions[i], digests[i])))
        assert_false(Bool(mapped.reply.order))
        var dropped = mapped.dropped.value().copy()
        assert_equal(dropped.what, 'update order "o-1"')
        assert_equal(dropped.why, String(NOT_READ))

    var forced = _force_order(_force_of("", None))
    forced.order.value().order_id = String(".hidden")
    var hidden = reply(forced^)
    assert_false(Bool(hidden.reply.order))
    assert_equal(hidden.dropped.value().what, 'force order ".hidden"')
    assert_equal(hidden.dropped.value().why, String(NOT_READ))

    var named = List[HeartbeatResponse]()
    var whats = List[String]()
    named.append(
        _install_order(Install(String("web"), String("2.0"), String("not-a-digest"), String(""), None))
    )
    whats.append('install order "o-1"')
    named.append(_service_order(5, "a/b"))
    whats.append('uninstall order "o-1"')
    named.append(_service_order(6, ""))
    whats.append('abort order "o-1"')
    named.append(_service_order(8, "../web"))
    whats.append('clear_record order "o-1"')
    for i in range(len(named)):
        var mapped = reply(named[i])
        assert_false(Bool(mapped.reply.order), whats[i])
        assert_equal(mapped.dropped.value().what, whats[i])
        assert_equal(mapped.dropped.value().why, String(NOT_READ))


# Proves the `target` entry of an `update`, a `force` and an `install` reaches the loop's order field for field, whatever the entry
# holds (the link judges nothing of it: an entry of no installer and no locations is carried too), and that an order with no
# `target` carries none. Catches an entry dropped, read from the wrong verb, altered on the way, or refused by the link instead of
# left to the daemon.
def test_the_entry_of_an_update_a_force_and_an_install_is_carried_unchanged() raises:
    var blank = PbTarget(String(""), List[Location](), String(""), UInt64(0), None, None, None, None)
    var picks = List[PbTarget]()
    picks.append(_entry())
    picks.append(blank^)
    for i in range(len(picks)):
        var picked = Optional[PbTarget](picks[i].copy())
        var update = PbUpdate(String("web"), String("2.0"), _digest(), String(""), picked.copy())
        var responses = List[HeartbeatResponse]()
        responses.append(_update_order(update^))
        responses.append(_force_order(_force_of("", picked.copy())))
        responses.append(_install_order(_install_of("", picked.copy())))
        for j in range(len(responses)):
            var mapped = reply(responses[j])
            assert_false(Bool(mapped.dropped))
            var target = mapped.reply.order.value().target().value().copy()
            assert_true(Bool(target.entry))
            assert_equal(encode_proto(target.entry.value().as_target()), encode_proto(picks[i]))
    var bare = reply(_update_order(_terms("web", "2.0", _digest())))
    assert_false(Bool(bare.reply.order.value().target().value().entry))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
