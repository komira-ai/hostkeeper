# =============================================================================
# test_nonces.mojo -- the poll nonces: one use each, for their own request only, the newest few per request, none when there are no
# random bytes; and what an Enrollment does with them at a signed Poll.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/tests/nonces.rs, test by test:
#
#   a_nonce_is_taken_once_for_its_own_request_and_only_the_newest_are_kept  -> test_a_nonce_is_taken_once_for_its_own_request_and_only_the_newest_are_kept
#   no_random_bytes_give_no_nonce                                           -> test_no_random_bytes_give_no_nonce
#
# What differs from the Rust file, and why:
#
# - Rust `Nonces::new(random)` owns its random source and `give`/`take` are its methods; the Mojo `Nonces` keeps the nonces only,
#   the source is passed to `take` (the Rust `give`), and `accept` is the Rust `take`. The Rust test draws from the operating
#   system's source; the tests here draw from a scripted `FixedRandom`, so the nonces are known and every run is the same.
# - The poll-nonce cases of rpc.rs (:283, :367) are in test_rpc.mojo, where the whole Poll is answered; the tests below add what
#   the Rust file does not state about the nonces at a Poll: the nonce is spent whatever the answer, and the newest NONCES_PER_REQUEST
#   are the ones an Enrollment honours.
# - Beyond the Rust file: a nonce of another length, an empty one or none at all is never accepted, never spends a good nonce, and
#   a request's nonces do not touch another request's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_coordinator_enrollment.random import (
    FixedRandom,
    NONCES_PER_REQUEST,
    OsRandom,
    NONCE_BYTES,
    Nonces,
)
from hostkeeper_coordinator_enrollment.testing import Rig, enroll_request
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.testing import HostKey
from hostkeeper_proto.agent import CoordinatorRefusal, PollRequest

comptime TestRig = Rig[MemoryRecords]


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _scripted(count: Int) -> FixedRandom:
    """A source that gives `count` distinct nonces of NONCE_BYTES, then no more."""
    var random = FixedRandom()
    for n in range(count):
        var nonce = List[UInt8]()
        for i in range(NONCE_BYTES):
            nonce.append(UInt8((n * 37 + i * 5 + 1) % 251))
        random.next.append(nonce^)
    return random^


def _hash(text: String) -> KeyHash:
    return KeyHash.of_spki(Span(_bytes(text)))


def _unsigned(key: HostKey) raises -> PollRequest:
    return PollRequest(key.key_hash().to_hex(), List[UInt8](), List[UInt8]())


def _signed_by(key: HostKey, signer: HostKey, nonce: List[UInt8]) raises -> PollRequest:
    var id = key.key_hash()
    return PollRequest(id.to_hex(), nonce.copy(), signer.sign_poll(id, Span(nonce)))


def _bad_signature(mut rig: TestRig, request: PollRequest) raises -> Bool:
    """Whether the Poll is refused `bad_signature`; an answer or another refusal is False."""
    try:
        _ = rig.enrollment.poll(request)
    except e:
        return e == RpcError.refused(
            CoordinatorRefusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_SIGNATURE)
        )
    return False


# Proves: NONCES_PER_REQUEST + 1 nonces taken for one request are NONCE_BYTES long and distinct; the oldest was forgotten, another
# request cannot accept one of them, each of the rest is accepted once and not twice, every one of the newest is accepted, and once
# all are accepted none is left.
# Catches: a nonce accepted twice, accepted for another request, kept past the newest NONCES_PER_REQUEST, or a nonce that is not
# NONCE_BYTES bytes of what the source gave.
def test_a_nonce_is_taken_once_for_its_own_request_and_only_the_newest_are_kept() raises:
    var nonces = Nonces()
    var random = _scripted(NONCES_PER_REQUEST + 1)
    var mine = _hash("mine")
    var theirs = _hash("theirs")
    var given = List[List[UInt8]]()
    for _ in range(NONCES_PER_REQUEST + 1):
        var nonce = nonces.take(random, mine)
        assert_true(Bool(nonce))
        given.append(nonce.take())
    for i in range(len(given)):
        assert_equal(len(given[i]), NONCE_BYTES)
    assert_true(given[0] != given[1])
    assert_false(nonces.accept(mine, Span(given[0])), "the oldest was forgotten")
    assert_false(nonces.accept(theirs, Span(given[1])), "not their nonce")
    assert_true(nonces.accept(mine, Span(given[1])))
    assert_false(nonces.accept(mine, Span(given[1])), "taken once")
    for i in range(2, len(given)):
        assert_true(nonces.accept(mine, Span(given[i])), String(i))
    assert_false(nonces.accept(mine, Span(given[2])), "every nonce is taken")


# Proves: a source that has no bytes gives no nonce, and a nonce is given again once the source has bytes (a failed draw leaves the
# request's other nonces as they were).
# Catches: a nonce given when no random bytes could be had (a zero nonce a forger could sign), and a failed draw that spends or
# forgets a nonce already given.
def test_no_random_bytes_give_no_nonce() raises:
    var nonces = Nonces()
    var random = _scripted(2)
    var mine = _hash("mine")
    var kept = nonces.take(random, mine)
    assert_true(Bool(kept))
    random.fail = True
    assert_false(Bool(nonces.take(random, mine)))
    random.fail = False
    assert_true(nonces.accept(mine, Span(kept.value())))
    var next = nonces.take(random, mine)
    assert_true(Bool(next))
    assert_equal(len(next.value()), NONCE_BYTES)

    var silent = FixedRandom()
    silent.fail = True
    var fresh = Nonces()
    assert_false(Bool(fresh.take(silent, _hash("mine"))))


# Proves: a nonce that is empty, one byte short, one byte long, or all zeros is not accepted, a nonce given for a request is not
# accepted for a request that was given none, and none of those refusals spends the real nonce; a request's nonces are kept apart
# from another's, so that using one request's whole allowance does not forget the other's.
# Catches: a comparison of nonces by prefix or length, a refusal that spends the good nonce (a forger could burn a host's nonce),
# and nonces kept in one pool for every request.
def test_a_nonce_that_is_not_the_one_given_is_never_accepted_and_spends_nothing() raises:
    var nonces = Nonces()
    var random = _scripted(2 + NONCES_PER_REQUEST + 1)
    var mine = _hash("mine")
    var theirs = _hash("theirs")
    var stranger = _hash("stranger")
    var only_given = nonces.take(random, mine)
    var other_given = nonces.take(random, theirs)
    assert_true(Bool(only_given) and Bool(other_given))
    var only = only_given.take()
    var other = other_given.take()

    var short = List[UInt8]()
    for i in range(NONCE_BYTES - 1):
        short.append(only[i])
    var long = only.copy()
    long.append(0)
    var zeros = List[UInt8]()
    for _ in range(NONCE_BYTES):
        zeros.append(0)
    var empty = List[UInt8]()
    assert_false(nonces.accept(mine, Span(empty)), "empty")
    assert_false(nonces.accept(mine, Span(short)), "one byte short")
    assert_false(nonces.accept(mine, Span(long)), "one byte long")
    assert_false(nonces.accept(mine, Span(zeros)), "zeros")
    assert_false(nonces.accept(stranger, Span(only)), "a request that was given none")
    assert_true(nonces.accept(mine, Span(only)), "the real nonce is still good")

    # The whole allowance of `theirs` is not spent by `mine`'s, and filling `mine` past its allowance forgets only `mine`'s oldest.
    for _ in range(NONCES_PER_REQUEST + 1):
        _ = nonces.take(random, mine)
    assert_true(nonces.accept(theirs, Span(other)), "the other request's nonce")


# Proves: an Enrollment forgets all but the newest NONCES_PER_REQUEST nonces it gave a request: with NONCES_PER_REQUEST + 1 unsigned
# Polls, a signed Poll over the first nonce is `bad_signature`, and one over each of the others is answered (once).
# Catches: nonces kept without bound (a daemon could sign over a nonce from any age), and an Enrollment that forgets a nonce it
# should still honour (a daemon that lost an answer or two could not enroll).
def test_an_enrollment_honours_only_the_newest_nonces_of_a_request() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(key, "machine-1"))
    var given = List[List[UInt8]]()
    for _ in range(NONCES_PER_REQUEST + 1):
        given.append(rig.enrollment.poll(_unsigned(key)).nonce.copy())
    assert_true(given[0] != given[1])
    assert_true(_bad_signature(rig, _signed_by(key, key, given[0])), "the oldest")
    for i in range(1, len(given)):
        var answered = rig.enrollment.poll(_signed_by(key, key, given[i]))
        assert_equal(len(answered.nonce), NONCE_BYTES)
    assert_true(_bad_signature(rig, _signed_by(key, key, given[1])), "taken once")


# Proves: a nonce is spent by a signed Poll whatever the answer: after a Poll over a nonce signed by another key is refused, the
# request's own key signing over the same nonce is refused as well, and only a nonce asked for afresh works.
# Catches: a nonce that survives a refused signature, which would let a caller try signatures over one nonce until one verifies.
def test_a_nonce_is_spent_by_a_poll_that_is_refused() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    var forger = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(key, "machine-1"))
    var nonce = rig.enrollment.poll(_unsigned(key)).nonce.copy()
    assert_true(_bad_signature(rig, _signed_by(key, forger, nonce)), "the forger")
    assert_true(_bad_signature(rig, _signed_by(key, key, nonce)), "the same nonce, signed by the key")
    var fresh = rig.enrollment.poll(_unsigned(key)).nonce.copy()
    var answered = rig.enrollment.poll(_signed_by(key, key, fresh))
    assert_equal(len(answered.nonce), NONCE_BYTES)


# Proves: the production source `OsRandom` fills a whole buffer and answers True, leaves its length as it was, answers True for an
# empty buffer and writes nothing, gives a new buffer at each call, and gives `Nonces.take` a nonce of NONCE_BYTES that is accepted
# once. The bytes are the operating system's, so the test asserts only what holds for any random source: two 32-byte draws, and a
# draw and the zeroes it overwrote, are equal with probability 2^-256.
# Catches: a fill that answers True without writing (the zeroes stay), one that writes part of the buffer or changes its length, a
# source that repeats itself, an empty buffer refused, and a production source the nonces cannot use.
def test_the_operating_systems_source_fills_the_whole_buffer() raises:
    var random = OsRandom()
    var zeroes = List[UInt8](length=NONCE_BYTES, fill=0)
    var first = zeroes.copy()
    assert_true(random.fill(first))
    assert_equal(len(first), NONCE_BYTES)
    assert_true(first != zeroes)
    var tail = List[UInt8]()
    for i in range(NONCE_BYTES // 2, NONCE_BYTES):
        tail.append(first[i])
    assert_true(tail != List[UInt8](length=NONCE_BYTES // 2, fill=0))
    var second = zeroes.copy()
    assert_true(random.fill(second))
    assert_true(first != second)

    var empty = List[UInt8]()
    assert_true(random.fill(empty))
    assert_equal(len(empty), 0)

    var nonces = Nonces()
    var id = KeyHash.from_hex(String("cd") * 32).value().copy()
    var nonce = nonces.take(random, id)
    assert_true(Bool(nonce))
    assert_equal(len(nonce.value()), NONCE_BYTES)
    assert_true(nonces.accept(id, Span(nonce.value())))
    assert_false(nonces.accept(id, Span(nonce.value())))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
