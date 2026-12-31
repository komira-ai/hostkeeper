# =============================================================================
# test_values_equal.mojo -- the equality of the values the loop and its tests compare.
# =============================================================================
#
# A value that stands for a fact of the wire (an acknowledgement, a trusted root's state, a drift, a pushed set of
# repositories, the outcome of a beat, a deferral held or not) is equal to another exactly when every part of it is.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import ServiceName, Version
from hostkeeper_config.ip import IpAddr
from hostkeeper_proto.release import Repository

from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.beat import Heartbeat, Platform, RootReason, ServiceFacts, TrustedRootFacts
from hostkeeper_link.book import same_deferral
from hostkeeper_link.deferral import Deferral
from hostkeeper_link.fakes import FakeLink, FakeLookup, error_of, identity, lookup_error_of
from hostkeeper_link.names import OrderId, Reason
from hostkeeper_link.order import Acknowledged, OrderRef, Reply
from hostkeeper_link.ports import BeatOutcome, Drift, LinkError
from hostkeeper_link.repositories import PushedSet
from hostkeeper_link.words import Feature


def _a_beat() raises -> Heartbeat:
    return Heartbeat(Platform.LINUX_X86_64, Version.parse("0.9.0"), List[Feature](), List[ServiceFacts](), 0)


def _ack(service: String, id: String, order_try: UInt64) raises -> Acknowledged:
    return Acknowledged(ServiceName.parse(service), OrderRef(OrderId.new(id), order_try))


def _repository(name: String) -> Repository:
    var suites: List[String] = ["stable"]
    var components: List[String] = ["main"]
    var fingerprints: List[String] = ["AB"]
    var keyring: List[UInt8] = [UInt8(1)]
    return Repository(
        name.copy(),
        String("apt"),
        String("https://repo.example.com/debian"),
        suites^,
        components^,
        fingerprints^,
        keyring^,
        String(""),
        String(""),
        List[UInt8](),
        String(""),
    )


def _set(generation: UInt64, digest: String, names: List[String]) -> PushedSet:
    var entries = List[Repository]()
    for i in range(len(names)):
        entries.append(_repository(names[i]))
    return PushedSet(generation, digest, entries^)


# Proves an acknowledgement is the service, the order id and the try together. Catches an acknowledgement of another try, order
# or service taken for this one.
def test_an_acknowledgement_is_equal_by_service_order_and_try() raises:
    assert_true(_ack("web", "o-1", 1) == _ack("web", "o-1", 1))
    assert_false(_ack("web", "o-1", 1) != _ack("web", "o-1", 1))
    assert_true(_ack("web", "o-1", 1) != _ack("web", "o-1", 2))
    assert_true(_ack("web", "o-1", 1) != _ack("web", "o-2", 1))
    assert_true(_ack("web", "o-1", 1) != _ack("db", "o-1", 1))


# Proves the state of the trusted root is its age and its reason together, each possibly none. Catches an age or a reason left
# out of the comparison.
def test_the_trusted_root_facts_are_equal_by_age_and_reason() raises:
    var aged = TrustedRootFacts(Optional[UInt64](7), None)
    assert_true(aged == TrustedRootFacts(Optional[UInt64](7), None))
    assert_false(aged == TrustedRootFacts(Optional[UInt64](8), None))
    assert_false(aged == TrustedRootFacts(None, None))
    var stale = TrustedRootFacts(None, Optional[RootReason](RootReason.STALE))
    assert_true(stale == TrustedRootFacts(None, Optional[RootReason](RootReason.STALE)))
    assert_false(stale == TrustedRootFacts(None, Optional[RootReason](RootReason.MISSING)))


# Proves a drift is the version found and the version recorded together. Catches a drift compared by one of them.
def test_a_drift_is_equal_by_found_and_recorded() raises:
    var drift = Drift(Optional[String]("2.0-1"), Optional[String]("1.0-1"))
    assert_true(drift == Drift(Optional[String]("2.0-1"), Optional[String]("1.0-1")))
    assert_false(drift == Drift(Optional[String]("2.0-1"), Optional[String]("1.1-1")))
    assert_false(drift == Drift(Optional[String]("2.1-1"), Optional[String]("1.0-1")))
    assert_false(drift == Drift(None, Optional[String]("1.0-1")))


# Proves a pushed set of repositories is equal when its generation, digest and every entry are. Catches a set with another
# generation, another digest, fewer entries or a changed entry taken for the same set.
def test_a_pushed_set_is_equal_by_generation_digest_and_entries() raises:
    var one: List[String] = ["komira"]
    var two: List[String] = ["komira", "extra"]
    var other: List[String] = ["other"]
    var set = _set(2, "ab", one)
    assert_true(set == _set(2, "ab", one))
    assert_false(set == _set(3, "ab", one))
    assert_false(set == _set(2, "cd", one))
    assert_false(set == _set(2, "ab", two))
    assert_false(set == _set(2, "ab", other))


# Proves the outcome of a beat is its kind and its error: the kinds differ, or the kind is the same and the errors differ. Catches
# a refused beat compared as a sent one, or two different errors compared as one.
def test_a_beat_outcome_is_equal_by_kind_and_error() raises:
    assert_true(BeatOutcome.sent() == BeatOutcome.sent())
    assert_false(BeatOutcome.sent() == BeatOutcome.not_enrolled())
    var refused = LinkError.transport(ErrorKind.CONNECTION_REFUSED)
    var reset = LinkError.transport(ErrorKind.CONNECTION_RESET)
    assert_true(BeatOutcome.not_sent(refused.copy()) == BeatOutcome.not_sent(refused.copy()))
    assert_false(BeatOutcome.not_sent(refused.copy()) == BeatOutcome.not_sent(reset^))
    assert_false(BeatOutcome.not_sent(refused^) == BeatOutcome.sent())


# Proves two deferrals held are the same when both are the same deferral or both are none, and are not when only one is. Catches a
# deferral held taken for none.
def test_deferrals_are_the_same_when_both_are_or_neither_is() raises:
    var a = Deferral.starting(Version.parse("2.0"), Reason.new("drain_bound"), 100, 60)
    var b = Deferral.starting(Version.parse("2.0"), Reason.new("drain_bound"), 100, 60)
    var c = Deferral.starting(Version.parse("3.0"), Reason.new("drain_bound"), 100, 60)
    assert_true(same_deferral(Optional[Deferral](a.copy()), Optional[Deferral](b^)))
    assert_true(same_deferral(Optional[Deferral](), Optional[Deferral]()))
    assert_false(same_deferral(Optional[Deferral](a.copy()), Optional[Deferral]()))
    assert_false(same_deferral(Optional[Deferral](), Optional[Deferral](a.copy())))
    assert_false(same_deferral(Optional[Deferral](a^), Optional[Deferral](c^)))


# Proves the helpers that tell what a link or a lookup raised say none when it answers. Catches a helper that reports an error
# of an answer.
def test_the_error_helpers_say_none_when_the_call_is_answered() raises:
    var link = FakeLink()
    link.answer(Reply())
    assert_false(Bool(error_of(link, identity("a"), _a_beat())))
    var lookup = FakeLookup.answering(IpAddr.v4(10, 0, 0, 1))
    assert_false(Bool(lookup_error_of(lookup, "coordinator.example.com", 443)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
