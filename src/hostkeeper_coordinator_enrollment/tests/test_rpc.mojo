# =============================================================================
# test_rpc.mojo -- Enroll, Poll and Renew as the coordinator answers them: who may call each, what each answers, the signed nonce,
# the calls that fail inside the coordinator, and the one call function that reads a body.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/tests/rpc.rs, test by test:
#
#   enroll_and_poll_work_without_a_client_certificate_and_heartbeat_does_not    -> test_enroll_and_poll_need_no_certificate_and_renew_does
#   a_call_reads_and_decodes_its_message_within_the_limit                       -> test_a_call_decodes_its_message_within_the_limit
#   enroll_answers_pending_a_duplicate_claim_or_where_a_known_request_stands    -> test_enroll_answers_pending_a_duplicate_claim_or_where_a_known_request_stands
#   enroll_refuses_a_bad_csr_a_foreign_key_and_a_renewal_it_cannot_allow        -> test_enroll_refuses_a_bad_csr_a_foreign_key_and_a_renewal_it_cannot_allow
#   a_poll_answers_where_the_request_stands_and_after_issue_the_same_certificate -> test_a_poll_answers_where_the_request_stands_and_after_issue_the_same_certificate
#   a_poll_signed_by_another_key_is_refused                                     -> test_a_poll_signed_by_another_key_is_refused
#   a_nonce_is_good_for_one_poll_of_its_own_request                             -> test_a_nonce_is_good_for_one_poll_of_its_own_request
#   a_poll_the_coordinator_cannot_answer_is_an_internal_error                   -> test_a_poll_the_coordinator_cannot_answer_is_an_internal_error
#
# What differs from the Rust file, and why:
#
# - The heartbeat half of the first Rust test (the heartbeat route answers 403 `forbidden` to a caller with no certificate and
#   never reads the body) is the HTTP surface, the listener's, step H11: not ported. The Renew half is ported, and the Mojo `call`
#   takes the body already read (the listener reads it, step H11), so "the body was not read" becomes "an undecodable body is still answered `forbidden`,
#   not `malformed`": the certificate is checked before the body is decoded.
# - The Rust `call` reads a body with a byte limit and a patience (hyper); here the body is given. The limit is the same
#   MAX_MESSAGE_BYTES and is tested at its edge (the largest body that decodes, and one byte more).
# - The Rust unreadable-request-file case (a request file of a newer schema) and the FaultFs case are file mechanics (the file records are not ported);
#   they are re-expressed with MemoryRecords' injected failure (`fail_at`): a store that cannot read, or cannot take its lock,
#   answers `internal`.
# - Beyond the Rust file: the pending cap (`with_max_pending`) refuses a new request `pending_full`, an Ed25519 request is
#   `key_not_p256`, and a failing store at Enroll is `internal` and leaves nothing half written.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from crypto.cert import DnAttribute, X509Certificate, x509_parse_certificate
from encoding import pem_decode
from proto_codec import decode_proto, encode_proto

from hostkeeper_coordinator_enrollment.enrollment import (
    Enrollment,
    MAX_MESSAGE_BYTES,
    Method,
)
from hostkeeper_coordinator_enrollment.rpc import all_methods
from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_coordinator_enrollment.ops import MemoryOps
from hostkeeper_coordinator_enrollment.random import FixedRandom, NONCE_BYTES
from hostkeeper_coordinator_enrollment.testing import (
    Rig,
    enroll_request,
    enrolled,
)
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.store_approve import approve as store_approve
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_reject import deny
from hostkeeper_enrollment.testing import (
    HostKey,
    NOW,
    SettableClock,
    decision,
    fixture_ca,
    host_id,
)
from hostkeeper_proto.agent import (
    Claims,
    CoordinatorRefusal,
    EnrollRequest,
    EnrollResponse,
    EnrollState,
    PollRequest,
    PollResponse,
    PollState,
    RenewRequest,
)

comptime TestRig = Rig[MemoryRecords]
comptime Built = Enrollment[MemoryRecords, SettableClock, MemoryOps, FixedRandom]


def _read(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _refusal(value: Int) -> RpcError:
    return RpcError.refused(CoordinatorRefusal(value))


def _built(clock: SettableClock) raises -> Built:
    """An enrollment over a store of its own, built by hand so that a builder can be applied to it."""
    return Built(
        EnrollmentStore[MemoryRecords](MemoryRecords()),
        fixture_ca(clock),
        clock.copy(),
        MemoryOps(),
        FixedRandom(),
    )


def _unsigned(key: HostKey) raises -> PollRequest:
    return PollRequest(key.key_hash().to_hex(), List[UInt8](), List[UInt8]())


def _signed_by(key: HostKey, signer: HostKey, nonce: List[UInt8]) raises -> PollRequest:
    """A Poll for `key`'s request over `nonce`, signed by `signer`."""
    var id = key.key_hash()
    return PollRequest(id.to_hex(), nonce.copy(), signer.sign_poll(id, Span(nonce)))


def _challenge(mut rig: TestRig, key: HostKey) raises -> List[UInt8]:
    """The nonce an unsigned Poll of `key`'s request is answered with."""
    var answer = rig.enrollment.poll(_unsigned(key))
    return answer.nonce.copy()


def _poll_issued(mut rig: TestRig, key: HostKey, signer: HostKey) raises -> PollResponse:
    """An unsigned Poll, then one signed by `signer` over the nonce it gave."""
    var nonce = _challenge(rig, key)
    return rig.enrollment.poll(_signed_by(key, signer, nonce))


def _poll_refusal(mut rig: TestRig, request: PollRequest) raises -> RpcError:
    var caught = Optional[RpcError]()
    try:
        _ = rig.enrollment.poll(request)
    except e:
        caught = Optional[RpcError](e)
    if not caught:
        raise Error("the Poll was answered")
    return caught.take()


def _enroll_refusal(mut rig: TestRig, request: EnrollRequest) raises -> RpcError:
    var caught = Optional[RpcError]()
    try:
        _ = rig.enrollment.enroll(request)
    except e:
        caught = Optional[RpcError](e)
    if not caught:
        raise Error("the Enroll was answered")
    return caught.take()


def _call_refusal(
    mut enrollment: Built, method: UInt8, body: List[UInt8], peer: Optional[List[UInt8]]
) raises -> RpcError:
    var caught = Optional[RpcError]()
    try:
        _ = enrollment.call(Method(method), Span(body), peer.copy())
    except e:
        caught = Optional[RpcError](e)
    if not caught:
        raise Error("the call was answered")
    return caught.take()


def _parse(der: List[UInt8]) raises -> X509Certificate:
    return x509_parse_certificate(Span(der))


def _common_names(name: List[DnAttribute]) -> List[String]:
    var common_name: List[UInt32] = [2, 5, 4, 3]
    var out = List[String]()
    for i in range(len(name)):
        if name[i].oid == common_name:
            out.append(name[i].value)
    return out^


def _empty_enroll() -> EnrollRequest:
    return EnrollRequest(
        List[UInt8](), Optional[Claims](), String(), String(), List[UInt8](), List[String]()
    )


def _pending_count(mut rig: TestRig) raises -> Int:
    return len(rig.enrollment.store.pending(rig.clock.now_unix()))


# Proves: an Enroll and an unsigned Poll are answered with no client certificate (the Enroll's id is the key's hash and its state is
# pending; the Poll gives a nonce of NONCE_BYTES, no certificate and no host id), while a Renew without one is refused `forbidden`
# whether its body is a valid message or bytes that decode as nothing, and Enroll or Poll with such bytes are `malformed`, never
# `forbidden`.
# Catches: an Enroll or Poll refusing a caller that has no certificate, a Renew answered without one, and a certificate check that
# runs after the body is decoded (the undecodable body would be answered `malformed`).
def test_enroll_and_poll_need_no_certificate_and_renew_does() raises:
    var enrollment = _built(SettableClock(NOW))
    var key = HostKey.new()
    var none = Optional[List[UInt8]]()

    var body = encode_proto(enroll_request(key, "machine-1"))
    var answer = enrollment.call(Method(Method.ENROLL), Span(body), none.copy())
    var enrolled_answer = decode_proto[EnrollResponse](answer^)
    assert_equal(enrolled_answer.request_id, key.key_hash().to_hex())
    assert_equal(enrolled_answer.state.number(), EnrollState.ENROLL_STATE_PENDING)

    var poll = PollRequest(enrolled_answer.request_id, List[UInt8](), List[UInt8]())
    var poll_body = encode_proto(poll)
    var challenge_bytes = enrollment.call(Method(Method.POLL), Span(poll_body), none.copy())
    var challenge = decode_proto[PollResponse](challenge_bytes^)
    assert_equal(challenge.state.number(), PollState.POLL_STATE_UNSPECIFIED)
    assert_equal(len(challenge.nonce), NONCE_BYTES)
    assert_equal(len(challenge.certificate_der), 0)
    assert_equal(challenge.host_id, "")

    var garbage = List[UInt8]()
    garbage.append(0xFF)
    garbage.append(0xFF)
    garbage.append(0xFF)
    var renew_valid = encode_proto(
        RenewRequest(key.pending_csr())
    )
    assert_equal(
        _call_refusal(enrollment, Method.RENEW, renew_valid, none.copy()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_FORBIDDEN),
    )
    assert_equal(
        _call_refusal(enrollment, Method.RENEW, garbage, none.copy()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_FORBIDDEN),
    )
    assert_equal(
        _call_refusal(enrollment, Method.ENROLL, garbage, none.copy()),
        RpcError.malformed(),
    )
    assert_equal(
        _call_refusal(enrollment, Method.POLL, garbage, none.copy()),
        RpcError.malformed(),
    )


# Proves: a call answers an empty Enroll with `bad_csr` (the empty body was decoded as the method's message and answered), bytes that
# are not protobuf with `malformed`, a body of exactly MAX_MESSAGE_BYTES that decodes with the Enroll's own refusal, a body one byte
# over the limit with `malformed`, and the three methods' gRPC paths.
# Catches: a limit off by one in either direction, a body past the limit being decoded, an answer given before the body is decoded,
# and a method answered on another's path.
def test_a_call_decodes_its_message_within_the_limit() raises:
    var enrollment = _built(SettableClock(NOW))
    var none = Optional[List[UInt8]]()

    # The binary encoder writes every singular field, even at its default: an empty Enroll is four empty fields (csr_der,
    # image, renewal_of, mac_nonce), two bytes each. A body of no bytes at all is the same message.
    var empty = encode_proto(_empty_enroll())
    var base = len(empty)
    assert_equal(base, 8)
    assert_equal(
        _call_refusal(enrollment, Method.ENROLL, empty, none.copy()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_CSR),
    )
    assert_equal(
        _call_refusal(enrollment, Method.ENROLL, List[UInt8](), none.copy()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_CSR),
    )

    var garbage = List[UInt8]()
    for _ in range(3):
        garbage.append(0xFF)
    assert_equal(
        _call_refusal(enrollment, Method.POLL, garbage, none.copy()),
        RpcError.malformed(),
    )

    # An image of N bytes replaces the empty image field (2 bytes) by 1 (tag) + 2 (length) + N bytes, so a message of
    # MAX_MESSAGE_BYTES holds an image of MAX_MESSAGE_BYTES - base - 1 bytes.
    var at_limit_request = _empty_enroll()
    at_limit_request.image = _repeat("i", MAX_MESSAGE_BYTES - base - 1)
    var at_limit = encode_proto(at_limit_request)
    assert_equal(len(at_limit), MAX_MESSAGE_BYTES)
    assert_equal(
        _call_refusal(enrollment, Method.ENROLL, at_limit, none.copy()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_CSR),
    )
    var large_request = _empty_enroll()
    large_request.image = _repeat("i", MAX_MESSAGE_BYTES - base)
    var large = encode_proto(large_request)
    assert_equal(len(large), MAX_MESSAGE_BYTES + 1)
    assert_equal(
        _call_refusal(enrollment, Method.ENROLL, large, none.copy()),
        RpcError.malformed(),
    )

    assert_equal(Method(Method.ENROLL).path(), "/hostkeeper.agent.v1.Coordinator/Enroll")
    assert_equal(Method(Method.POLL).path(), "/hostkeeper.agent.v1.Coordinator/Poll")
    assert_equal(Method(Method.RENEW).path(), "/hostkeeper.agent.v1.Coordinator/Renew")


# Proves: an Enroll takes its request id from the key (the hash of the CSR's key, in hex) and answers pending; the same request again
# is answered identically and is not a second request; a second key from the same machine id is `duplicate_claim`; a request that was
# already issued is answered `unspecified` (it is polled for where it stands).
# Catches: a request id taken from the client, a repost that makes a second request, a second request for one machine id that is not
# flagged, and an issued request answered as pending.
def test_enroll_answers_pending_a_duplicate_claim_or_where_a_known_request_stands() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    var first = rig.enrollment.enroll(enroll_request(key, "machine-1"))
    assert_equal(first.request_id, key.key_hash().to_hex())
    assert_equal(first.state.number(), EnrollState.ENROLL_STATE_PENDING)
    var again = rig.enrollment.enroll(enroll_request(key, "machine-1"))
    assert_true(encode_proto(again) == encode_proto(first))
    assert_equal(_pending_count(rig), 1)

    var clone = HostKey.new()
    var second = rig.enrollment.enroll(enroll_request(clone, "machine-1"))
    assert_equal(second.state.number(), EnrollState.ENROLL_STATE_DUPLICATE_CLAIM)

    var issued = HostKey.new()
    _ = enrolled(rig, issued, "machine-2", "s2")
    var reposted = rig.enrollment.enroll(enroll_request(issued, "machine-2"))
    assert_equal(reposted.state.number(), EnrollState.ENROLL_STATE_UNSPECIFIED)


# Proves: an Enroll whose CSR is not one is `bad_csr`, one whose key is P-384 or Ed25519 is `key_not_p256`, and one that says
# `renewal_of` something that is no host id or no host the store knows is `renewal_not_allowed`; none of them is recorded.
# Catches: a CSR that is not one, a key that is not P-256, or a renewal the coordinator cannot allow being recorded as a request.
def test_enroll_refuses_a_bad_csr_a_foreign_key_and_a_renewal_it_cannot_allow() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    var bad_csr = enroll_request(key, "machine-1")
    bad_csr.csr_der = _bytes("not a CSR")
    assert_equal(
        _enroll_refusal(rig, bad_csr),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_CSR),
    )

    var p384 = enroll_request(key, "machine-1")
    p384.csr_der = _read("fixtures/ca/csr-p384.der")
    assert_equal(
        _enroll_refusal(rig, p384),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_KEY_NOT_P256),
    )
    var ed25519 = enroll_request(key, "machine-1")
    ed25519.csr_der = _read("fixtures/ca/csr-ed25519.der")
    assert_equal(
        _enroll_refusal(rig, ed25519),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_KEY_NOT_P256),
    )

    var renewals = List[String]()
    renewals.append("Not_An_Id")
    renewals.append("nobody")
    for i in range(len(renewals)):
        var request = enroll_request(key, "machine-1")
        request.renewal_of = renewals[i]
        assert_equal(
            _enroll_refusal(rig, request),
            _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_RENEWAL_NOT_ALLOWED),
            renewals[i],
        )
    assert_equal(_pending_count(rig), 0)


# Proves: a signed Poll is answered pending (with a nonce and no certificate) before approval; after approval, issued, with the host
# id, a certificate whose subject is `host:s1`, and the CA's certificate as the PEM bundle; a second signed Poll returns the same
# certificate bytes with a new nonce; once the host is denied the Poll is answered denied and carries no certificate.
# Catches: a poll answered before approval as anything but pending, one after approval without the certificate, the host id or the CA
# bundle, a second poll minting another certificate, and a denied request answered as pending.
def test_a_poll_answers_where_the_request_stands_and_after_issue_the_same_certificate() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(key, "machine-1"))
    var pending = _poll_issued(rig, key, key)
    assert_equal(pending.state.number(), PollState.POLL_STATE_PENDING)
    assert_equal(len(pending.nonce), NONCE_BYTES)
    assert_equal(len(pending.certificate_der), 0)

    store_approve(
        rig.enrollment.store,
        key.key_hash(),
        key.key_hash(),
        decision("s1", False),
        rig.clock.now_unix(),
    )
    var issued = _poll_issued(rig, key, key)
    assert_equal(issued.state.number(), PollState.POLL_STATE_ISSUED)
    assert_equal(issued.host_id, "s1")
    var certificate = _parse(issued.certificate_der)
    var names = _common_names(certificate.subject)
    assert_equal(len(names), 1)
    assert_equal(names[0], "host:s1")
    var ca_der = pem_decode(issued.ca_bundle_pem, "CERTIFICATE")
    assert_true(ca_der == rig.enrollment.ca.bundle().certificate_der())

    var again = _poll_issued(rig, key, key)
    assert_equal(again.state.number(), PollState.POLL_STATE_ISSUED)
    assert_true(again.certificate_der == issued.certificate_der)
    assert_true(again.nonce != issued.nonce)

    _ = deny(rig.enrollment.store, host_id("s1"))
    var denied = _poll_issued(rig, key, key)
    assert_equal(denied.state.number(), PollState.POLL_STATE_DENIED)
    assert_equal(len(denied.certificate_der), 0)


# Proves: a Poll signed by a key other than the request's is `bad_signature`, even for an approved request.
# Catches: a poll signed by another key accepted, which would hand a host's certificate to whoever knows its request id.
def test_a_poll_signed_by_another_key_is_refused() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(key, "machine-1"))
    store_approve(
        rig.enrollment.store,
        key.key_hash(),
        key.key_hash(),
        decision("s1", False),
        rig.clock.now_unix(),
    )
    var nonce = _challenge(rig, key)
    assert_equal(
        _poll_refusal(rig, _signed_by(key, HostKey.new(), nonce)),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_SIGNATURE),
    )


# Proves: a nonce is good for one signed Poll of its own request: a signed Poll succeeds once and a replay of it is `bad_signature`;
# another request's nonce signed over this request, a signed Poll with no nonce or with no signature, and a nonce never given are
# `bad_signature`; a Poll for a request id that is unknown, or is not a request id at all, is `unknown_request`.
# Catches: a nonce answered twice, a nonce given for another request accepted, a signed poll with no nonce or no signature accepted,
# and a poll for a request that does not exist answered with a nonce.
def test_a_nonce_is_good_for_one_poll_of_its_own_request() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    var other = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(key, "machine-1"))
    _ = rig.enrollment.enroll(enroll_request(other, "machine-2"))

    var nonce = _challenge(rig, key)
    var signed = _signed_by(key, key, nonce)
    _ = rig.enrollment.poll(signed)
    assert_equal(
        _poll_refusal(rig, signed),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_SIGNATURE),
    )

    var theirs = _challenge(rig, other)
    var borrowed = PollRequest(
        key.key_hash().to_hex(),
        theirs.copy(),
        key.sign_poll(key.key_hash(), Span(theirs)),
    )
    assert_equal(
        _poll_refusal(rig, borrowed),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_SIGNATURE),
    )

    var no_nonce = _signed_by(key, key, nonce)
    no_nonce.nonce = List[UInt8]()
    assert_equal(
        _poll_refusal(rig, no_nonce),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_SIGNATURE),
    )
    var fresh = _challenge(rig, key)
    var no_signature = PollRequest(key.key_hash().to_hex(), fresh.copy(), List[UInt8]())
    assert_equal(
        _poll_refusal(rig, no_signature),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_SIGNATURE),
    )

    var unknown = KeyHash.of_spki(Span(_bytes("no such key"))).to_hex()
    var made_up = List[UInt8]()
    for _ in range(NONCE_BYTES):
        made_up.append(1)
    var one_byte = List[UInt8]()
    one_byte.append(1)
    assert_equal(
        _poll_refusal(rig, PollRequest(unknown.copy(), made_up^, one_byte^)),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_SIGNATURE),
    )
    var ids = List[String]()
    ids.append(unknown^)
    ids.append("not a request id")
    for i in range(len(ids)):
        assert_equal(
            _poll_refusal(rig, PollRequest(ids[i], List[UInt8](), List[UInt8]())),
            _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_UNKNOWN_REQUEST),
            ids[i],
        )


# Proves: a Poll the coordinator cannot answer is `internal`, never a refusal and never an answer: when no random bytes can be had
# for the nonce, when the store cannot read the request, when the store fails inside the signed Poll's issuing, and an Enroll whose
# store fails; and after the failures the same requests are answered as before (nothing was half written).
# Catches: a failure inside the coordinator answered as a refusal or as anything but an internal error, and a failed Enroll or issue
# that leaves a request or a certificate behind.
def test_a_poll_the_coordinator_cannot_answer_is_an_internal_error() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(key, "machine-1"))

    # No random bytes: no nonce.
    rig.enrollment.random.fail = True
    assert_equal(_poll_refusal(rig, _unsigned(key)), RpcError.internal())
    rig.enrollment.random.fail = False

    # A store that cannot read the request (its first counted operation).
    rig.enrollment.store.records.reset_count()
    rig.enrollment.store.records.fail_at(1)
    assert_equal(_poll_refusal(rig, _unsigned(key)), RpcError.internal())

    # A store that fails inside the signed Poll: its read of the request (1), then issuing takes the store's lock (2).
    store_approve(
        rig.enrollment.store,
        key.key_hash(),
        key.key_hash(),
        decision("s1", False),
        rig.clock.now_unix(),
    )
    for operation in range(1, 3):
        var nonce = _challenge(rig, key)
        rig.enrollment.store.records.reset_count()
        rig.enrollment.store.records.fail_at(operation)
        assert_equal(
            _poll_refusal(rig, _signed_by(key, key, nonce)),
            RpcError.internal(),
            String(operation),
        )
    var recovered = _poll_issued(rig, key, key)
    assert_equal(recovered.state.number(), PollState.POLL_STATE_ISSUED)
    assert_equal(recovered.host_id, "s1")

    # An Enroll whose store fails records nothing; the same Enroll then succeeds and is the one request.
    var late = HostKey.new()
    rig.enrollment.store.records.reset_count()
    rig.enrollment.store.records.fail_at(1)
    assert_equal(
        _enroll_refusal(rig, enroll_request(late, "machine-9")), RpcError.internal()
    )
    assert_equal(_pending_count(rig), 0)
    var landed = rig.enrollment.enroll(enroll_request(late, "machine-9"))
    assert_equal(landed.state.number(), EnrollState.ENROLL_STATE_PENDING)
    assert_equal(_pending_count(rig), 1)


# Proves: with a cap of one pending request (`with_max_pending`), a second new request is `pending_full` and is not recorded, while the
# request already waiting is still answered when it is posted again.
# Catches: a cap that is not applied, one that refuses an existing request's repost, and a refused request that is recorded anyway.
def test_a_full_pending_queue_refuses_a_new_request_and_keeps_the_waiting_one() raises:
    var enrollment = _built(SettableClock(NOW)).with_max_pending(1)
    var first = HostKey.new()
    var second = HostKey.new()
    var answer = enrollment.enroll(enroll_request(first, "machine-1"))
    assert_equal(answer.state.number(), EnrollState.ENROLL_STATE_PENDING)

    var caught = Optional[RpcError]()
    var request = enroll_request(second, "machine-2")
    try:
        _ = enrollment.enroll(request)
    except e:
        caught = Optional[RpcError](e)
    assert_true(Bool(caught))
    assert_equal(
        caught.take(), _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_PENDING_FULL)
    )
    var reposted = enrollment.enroll(enroll_request(first, "machine-1"))
    assert_equal(reposted.state.number(), EnrollState.ENROLL_STATE_PENDING)
    assert_equal(len(enrollment.store.pending(NOW)), 1)


# Proves: `all_methods` (the Rust `Method::ALL`) is exactly Enroll, Poll and Renew, in the proto's order, each on its own path, and
# only Renew needs a client certificate.
# Catches: a method left out of the list or listed twice, the list out of the proto's order, and a listed method on another's path.
def test_every_method_is_listed_once_in_the_protos_order() raises:
    var methods = all_methods()
    assert_equal(len(methods), 3)
    assert_equal(methods[0].kind, Method.ENROLL)
    assert_equal(methods[1].kind, Method.POLL)
    assert_equal(methods[2].kind, Method.RENEW)
    assert_equal(methods[0].path(), "/hostkeeper.agent.v1.Coordinator/Enroll")
    assert_equal(methods[1].path(), "/hostkeeper.agent.v1.Coordinator/Poll")
    assert_equal(methods[2].path(), "/hostkeeper.agent.v1.Coordinator/Renew")
    assert_true(not methods[0].needs_certificate())
    assert_true(not methods[1].needs_certificate())
    assert_true(methods[2].needs_certificate())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
