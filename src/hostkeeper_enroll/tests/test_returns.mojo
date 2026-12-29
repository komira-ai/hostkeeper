# =============================================================================
# test_returns.mojo -- the paths that run over several steps or restarts: a host
# that returns after expiry more than once, an approval given while the daemon
# was down, a reply lost after the coordinator acted on the call, claims and
# image that change between restarts, and the bytes a poll signs.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/returns.rs, all 7 tests, under
# the Rust names.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_enrollment import P256Key
from hostkeeper_enroll.testcerts import T0, WEEK

from hostkeeper_enroll.enroller_types import EnrollError, Outcome
from hostkeeper_enroll.fakes import HOST, Op, World, failure, identity_of
from hostkeeper_enroll.fakes_coordinator import contract_poll_message
from hostkeeper_enroll.wire import HostId, POLL_CONTEXT, RequestId, poll_message


# Proves a host that returned once and then expired again in the same process posts again, and each return stores the next
# generation from the time of its own approval. Catches a request kept as posted after it was answered.
def test_a_host_returns_after_expiry_twice_in_one_process() raises:
    var world = World.new("two-returns")
    var enroller = world.enrolled()
    var rounds: List[UInt64] = [2, 3]
    var times: List[UInt64] = [T0 + WEEK + 1, T0 + 2 * WEEK + 2]
    for i in range(2):
        world.set_now(times[i])
        assert_true(enroller.run_once() == Outcome.pending(), "the round posts")
        world.coordinator.approve(String(HOST))
        var outcome = enroller.run_once()
        assert_equal(outcome.kind, Outcome.ENROLLED)
        var identity = identity_of(outcome)
        assert_equal(identity.generation, rounds[i])
        assert_equal(identity.not_before, times[i])
        assert_true(world.current_is("gen-" + String(rounds[i])))
    var enrolls = world.coordinator.enrolls()
    assert_equal(len(enrolls), 3)
    assert_true(enrolls[2].renewal_of == HostId.new(String(HOST)))
    assert_equal(len(world.coordinator.renews()), 0)


# Proves a return approved while the daemon was down is kept when the daemon starts again and reposts its request. Catches
# a return whose approval is lost when the daemon reposts.
def test_an_approval_of_a_return_given_while_the_daemon_was_down_is_kept() raises:
    var world = World.new("return-approved-while-down")
    var enroller = world.enrolled()
    world.set_now(T0 + WEEK + 1)
    assert_true(enroller.run_once() == Outcome.pending())
    _ = enroller^
    world.coordinator.approve(String(HOST))
    var again = world.open()
    var identity = identity_of(again.run_once())
    assert_equal(identity.generation, 2)
    assert_equal(len(world.coordinator.enrolls()), 3, "reposted once on restart")


# Proves an Enroll whose reply was lost, after the coordinator stored it, is posted again as the same request, and the
# coordinator holds one row. Catches a request posted as something else after a lost reply.
def test_a_lost_enroll_reply_is_posted_again_as_the_same_request() raises:
    var world = World.new("lost-enroll")
    world.coordinator.lose_reply(Optional[Op](Op.ENROLL))
    var enroller = world.open()
    var failed = failure(enroller)
    assert_equal(String(failed), "the coordinator could not be reached: the reply to Enroll was lost")
    assert_equal(len(world.coordinator.polls()), 0)
    assert_true(enroller.run_once() == Outcome.pending())
    var enrolls = world.coordinator.enrolls()
    assert_equal(len(enrolls), 2)
    assert_true(enrolls[0] == enrolls[1])
    assert_equal(len(world.coordinator.rows()), 1)


# Proves each step asks for a new nonce after a lost poll reply, so a nonce the coordinator spent is never signed again, and
# nothing is stored meanwhile. Catches a poll that reuses a nonce after a lost reply.
def test_a_lost_poll_reply_gets_a_fresh_challenge() raises:
    var world = World.new("lost-poll")
    var enroller = world.open()
    assert_true(enroller.run_once() == Outcome.pending())
    world.coordinator.approve(String(HOST))
    var ops: List[Op] = [Op.UNSIGNED_POLL, Op.SIGNED_POLL]
    for i in range(2):
        world.coordinator.lose_reply(Optional[Op](ops[i]))
        var failed = failure(enroller)
        assert_equal(
            String(failed),
            "the coordinator could not be reached: the reply to " + ops[i].name() + " was lost",
        )
        assert_false(Bool(world.current()))
    assert_equal(enroller.run_once().kind, Outcome.ENROLLED)
    var signed = List[List[UInt8]]()
    var polls = world.coordinator.polls()
    for i in range(len(polls)):
        if len(polls[i].signature) > 0:
            signed.append(polls[i].nonce.copy())
    assert_equal(len(signed), 3, "the first step, the lost reply and the last")
    assert_true(signed[0] != signed[1] and signed[1] != signed[2])
    assert_equal(len(world.coordinator.enrolls()), 1, "posted once")


# Proves a lost Renew reply leaves the current generation and the renewal is retried. Catches a lost Renew reply changing
# the current generation, or the renewal not being retried.
def test_a_lost_renew_reply_leaves_the_current_generation() raises:
    var world = World.new("lost-renew")
    var enroller = world.enrolled()
    world.set_now(T0 + WEEK // 2)
    world.coordinator.lose_reply(Optional[Op](Op.RENEW))
    var failed = failure(enroller)
    assert_equal(failed.kind, EnrollError.TRANSPORT)
    assert_true(world.current_is("gen-1"))
    assert_equal(enroller.run_once().kind, Outcome.RENEWED)
    assert_equal(len(world.coordinator.renews()), 2)


# Proves a host whose interfaces or image changed between two starts posts the same request, with the claims and image it
# has now, and the approval of the first post stands. Catches a request whose identity depends on its claims or image.
def test_a_restart_with_changed_claims_and_image_is_the_same_request() raises:
    var world = World.new("changed-claims")
    var enroller = world.open()
    assert_true(enroller.run_once() == Outcome.pending())
    _ = enroller^
    world.coordinator.approve(String(HOST))
    var changed = world.claims.get()
    changed.network_addresses.append("02:00:00:00:00:09")
    changed.product_uuid = Optional[String]()
    world.claims.set(changed^)
    world.image = "image-2"

    var again = world.open()
    assert_equal(again.run_once().kind, Outcome.ENROLLED)
    var enrolls = world.coordinator.enrolls()
    assert_true(enrolls[0].csr_der == enrolls[1].csr_der)
    assert_true(enrolls[1].claims.network_addresses == ["02:00:00:00:00:01", "02:00:00:00:00:09"])
    assert_false(Bool(enrolls[1].claims.product_uuid))
    assert_equal(enrolls[0].image, "image-1")
    assert_equal(enrolls[1].image, "image-2")
    assert_equal(len(world.coordinator.rows()), 1)


# Proves the bytes a poll signs are the contract's: the context, a zero byte, the 64 hex digits of the request id, a zero
# byte, the nonce, and the signature does not verify under another request id. Catches a change to the bytes a poll signs,
# checked against the contract's literal bytes rather than the crate's own function.
def test_the_poll_signature_covers_the_contract_bytes() raises:
    var world = World.new("poll-bytes")
    var enroller = world.open()
    assert_true(enroller.run_once() == Outcome.pending())
    var signed = world.coordinator.polls()[1].copy()
    var id = signed.request_id.as_str()
    var parsed = RequestId.parse(id)
    assert_true(parsed.value() == signed.request_id)
    var literal = List[UInt8]()
    var context = "hostkeeper-enroll-poll-v1".as_bytes()
    for i in range(len(context)):
        literal.append(context[i])
    literal.append(0)
    var digits = id.as_bytes()
    for i in range(len(digits)):
        literal.append(digits[i])
    literal.append(0)
    literal.extend(Span(signed.nonce))
    assert_equal(POLL_CONTEXT, "hostkeeper-enroll-poll-v1")
    assert_true(poll_message(signed.request_id, Span(signed.nonce)) == literal)
    assert_true(contract_poll_message(signed.request_id, Span(signed.nonce)) == literal)
    var spki = world.coordinator.rows()[0].spki_der.copy()
    var key = P256Key.from_spki(Span(spki))
    assert_true(key.verify(Span(literal), Span(signed.signature)))
    # The signature covers the request id: under another id it does not verify.
    var other = RequestId.parse(String("0") * 64).value()
    var moved = poll_message(other, Span(signed.nonce))
    assert_false(key.verify(Span(moved), Span(signed.signature)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
