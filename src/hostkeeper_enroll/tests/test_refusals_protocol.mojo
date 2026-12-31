# =============================================================================
# test_refusals_protocol.mojo -- what the enroller does when the coordinator
# breaks the protocol or refuses, with the world of the tests (a coordinator in
# memory, a pki directory in a scratch directory, a wall clock the test sets).
# =============================================================================
#
# The protocol half of crates/hostkeeper-enroll/tests/enroll/refusals.rs, and the
# two certificate refusals that the other half (test_refusals_cert.mojo, at the
# level of `check`) leaves to the enroller: a refused certificate is never
# stored, and the key that asked for it is kept. The coordinator is
# `fakes_coordinator.FakeCoordinator`; what it issues is an `IssueSpec`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join, lstat

from hostkeeper_enroll.enroller_types import EnrollError, Outcome, ProtocolError
from hostkeeper_enroll.fakes import World
from hostkeeper_enroll.fakes_coordinator import HOST, IssueSpec, T0, WEEK
from hostkeeper_enroll.verify import Refusal
from hostkeeper_enroll.wire import (
    NONCE_MAX,
    NONCE_MIN,
    PollAnswer,
    Reason,
    RequestId,
)


def _bytes_of(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


def _first_error(world: World) raises -> EnrollError:
    """The error of the first step of a new enroller of `world`; an error when the step succeeded."""
    var enroller = world.open()
    var caught = Optional[EnrollError]()
    try:
        _ = enroller.run_once()
    except e:
        caught = Optional[EnrollError](e^)
    if not caught:
        raise Error("the step succeeded")
    return caught.take()


def _posted(world: World) raises:
    """A new enroller of `world` posts its request and is dropped at the end of the call, which releases the lock."""
    var enroller = world.open()
    assert_equal(enroller.run_once().kind, Outcome.PENDING)


def _exists(path: String) raises -> Bool:
    return Bool(lstat(path))


def _expect_first_refusal(world: World, kind: Int, text: String) raises:
    """The first step posts, the coordinator approves, and the second step refuses the certificate with `kind` and
    `text`, after which nothing is stored and the pending key is kept."""
    var enroller = world.open()
    assert_equal(enroller.run_once().kind, Outcome.PENDING)
    world.coordinator.approve(String(HOST))
    var caught = Optional[EnrollError]()
    try:
        _ = enroller.run_once()
    except e:
        caught = Optional[EnrollError](e^)
    assert_true(Bool(caught))
    assert_equal(caught.value().kind, EnrollError.REFUSED)
    assert_equal(caught.value().refusal.value().kind, kind)
    assert_equal(String(caught.value()), "the issued certificate was refused: " + text)
    assert_false(Bool(world.current()))
    assert_true(_exists(join(join(world.pki(), "pending"), "key")))


# Proves a certificate issued without a host id, and one whose signature is not an ECDSA signature, are refused by the
# enroller with the refusal's text, that nothing is stored, and that the pending key is kept for the next request. Catches
# a refused certificate stored as current, and a key thrown away with the certificate that was refused.
def test_a_refused_certificate_is_not_stored_and_its_key_is_kept() raises:
    var world = World.new("refused_not_stored")
    var spec = IssueSpec()
    spec.host_id = Optional[String]("")
    world.coordinator.set_issue(Optional[IssueSpec](spec^))
    _expect_first_refusal(world, Refusal.NO_HOST_ID, "the coordinator named no valid host id")

    var tampered_world = World.new("refused_signature")
    var tampered = IssueSpec()
    tampered.tamper = IssueSpec.SIGNATURE_AS_SET
    tampered_world.coordinator.set_issue(Optional[IssueSpec](tampered^))
    _expect_first_refusal(tampered_world, Refusal.NOT_SIGNED_BY_CA, "the certificate is not signed by the pinned CA")


# Proves a renewal that comes back for another host is refused with both ids, that the text names both, and that the
# current generation is still the first. Catches a renewal or a return that hands the host another host's id.
def test_a_renewal_for_another_host_is_refused() raises:
    var world = World.new("other_host")
    var enroller = world.enrolled()
    var spec = IssueSpec()
    spec.host_id = Optional[String]("web-9")
    world.coordinator.set_issue(Optional[IssueSpec](spec^))
    world.set_now(T0 + WEEK // 2)
    var caught = Optional[EnrollError]()
    try:
        _ = enroller.run_once()
    except e:
        caught = Optional[EnrollError](e^)
    assert_true(Bool(caught))
    assert_equal(caught.value().kind, EnrollError.REFUSED)
    assert_equal(caught.value().refusal.value().kind, Refusal.OTHER_HOST)
    assert_equal(
        String(caught.value()),
        "the issued certificate was refused: the certificate is for host web-9, not for this host, web-1",
    )
    var current = world.current()
    assert_true(Bool(current))
    assert_equal(current.value(), "gen-1")


# Proves a refused renewal and a failed one leave the current generation alone, and that the same renewal is asked again
# once the coordinator allows it. Catches a refused or failed renewal changing the current generation, or being retried
# as something else than the same renewal.
def test_a_refused_renewal_leaves_the_current_generation() raises:
    var world = World.new("renew_refused")
    var enroller = world.enrolled()
    world.coordinator.set_renew_refusal(Reason.new(String("host_excluded")))
    world.set_now(T0 + WEEK // 2)
    var refused = Optional[EnrollError]()
    try:
        _ = enroller.run_once()
    except e:
        refused = Optional[EnrollError](e^)
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, EnrollError.RENEW_REFUSED)
    assert_equal(refused.value().reason.value().as_str(), "host_excluded")
    assert_equal(String(refused.value()), "renewal refused: host_excluded")

    world.coordinator.set_down(Optional[String]("connection refused"))
    var failed = Optional[EnrollError]()
    try:
        _ = enroller.run_once()
    except e:
        failed = Optional[EnrollError](e^)
    assert_true(Bool(failed))
    assert_equal(String(failed.value()), "the coordinator could not be reached: connection refused")
    assert_equal(world.current().value().copy(), "gen-1")

    world.coordinator.set_down(Optional[String]())
    world.coordinator.set_renew_refusal(Optional[Reason]())
    assert_equal(enroller.run_once().kind, Outcome.RENEWED)
    assert_equal(len(world.coordinator.renews()), 2)


# Proves an Enroll answered for another request is refused as a protocol break naming both ids, and that the coordinator
# is not polled. Catches an answer for another request being taken for this one.
def test_an_answer_for_another_request_is_refused() raises:
    var world = World.new("other_request")
    var spki = _bytes_of("another key")
    var other = RequestId.of_spki(Span(spki))
    world.coordinator.set_answer_id(Optional[RequestId](other))
    var refused = _first_error(world)
    assert_equal(refused.kind, EnrollError.PROTOCOL)
    var protocol = refused.protocol.value().copy()
    assert_equal(protocol.kind, ProtocolError.OTHER_REQUEST)
    assert_true(protocol.answered == other)
    assert_equal(
        String(refused),
        "the coordinator broke the enrollment protocol: it answered for request "
        + other.as_str()
        + ", not "
        + protocol.sent.as_str(),
    )
    assert_equal(len(world.coordinator.polls()), 0)


# Proves a request denied after it was posted is read as denied by the next enroller on its first poll and not polled
# again. Catches a denial taken as pending, which would poll for ever.
def test_a_request_denied_at_enroll_is_not_polled() raises:
    var world = World.new("denied_at_enroll")
    _posted(world)
    world.coordinator.deny(String("duplicate_claim"))
    var refused = _first_error(world)
    assert_equal(refused.kind, EnrollError.DENIED)
    assert_equal(refused.reason.value().as_str(), "duplicate_claim")
    assert_equal(String(refused), "enrollment denied: duplicate_claim")
    assert_equal(len(world.coordinator.polls()), 2)


# Proves an unsigned poll answered with no nonce, a nonce outside 16 to 64 bytes and a signed poll answered with a nonce
# again are each refused as their own protocol break, and that the two edge lengths are accepted. Catches an unsigned
# poll that gets no nonce, a nonce outside the bounds, and a signed poll answered with a nonce again, each taken as an
# answer.
def test_a_poll_without_a_proper_nonce_is_refused() raises:
    var world = World.new("no_challenge")
    world.coordinator.set_unsigned_answer(Optional[PollAnswer](PollAnswer.pending()))
    var refused = _first_error(world)
    assert_equal(refused.kind, EnrollError.PROTOCOL)
    assert_equal(refused.protocol.value().kind, ProtocolError.NO_CHALLENGE)
    assert_equal(
        String(refused),
        "the coordinator broke the enrollment protocol: it answered an unsigned poll without a nonce",
    )

    var lengths = List[Int]()
    lengths.append(NONCE_MIN - 1)
    lengths.append(NONCE_MIN)
    lengths.append(NONCE_MAX)
    lengths.append(NONCE_MAX + 1)
    for i in range(len(lengths)):
        var length = lengths[i]
        var accepted = length == NONCE_MIN or length == NONCE_MAX
        var sized = World.new("nonce_" + String(length))
        sized.coordinator.set_nonce_len(length)
        var enroller = sized.open()
        var caught = Optional[EnrollError]()
        var outcome = Optional[Outcome]()
        try:
            outcome = Optional[Outcome](enroller.run_once())
        except e:
            caught = Optional[EnrollError](e^)
        if accepted:
            assert_true(Bool(outcome))
            assert_equal(outcome.value().kind, Outcome.PENDING)
        else:
            assert_true(Bool(caught))
            assert_equal(caught.value().protocol.value().kind, ProtocolError.NONCE_LENGTH)
            assert_equal(
                String(caught.value()),
                "the coordinator broke the enrollment protocol: its nonce has "
                + String(length)
                + " bytes, not 16 to 64",
            )

    var again_world = World.new("challenge_again")
    again_world.coordinator.set_signed_answer(Optional[PollAnswer](PollAnswer.challenge(List[UInt8](length=32, fill=1))))
    var again = _first_error(again_world)
    assert_equal(again.kind, EnrollError.PROTOCOL)
    assert_equal(again.protocol.value().kind, ProtocolError.CHALLENGE_AGAIN)
    assert_equal(
        String(again),
        "the coordinator broke the enrollment protocol: it answered a signed poll with another nonce",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
