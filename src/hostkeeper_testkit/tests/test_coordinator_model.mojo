# =============================================================================
# test_coordinator_model.mojo -- the stand-in coordinator's logic, in process: no socket, no lane, no clock but the
# pki's manual one.
# =============================================================================
#
# The Rust originals are test support with no tests of their own (the `Coordinator` of the enroll crate's
# tests/enroll/support.rs and the `Double` of src/grpc/server.rs), held by the tests that use them. The testkit holds
# its port itself, so that a defect of the stand-in cannot make a consumer's test pass or fail for the wrong reason:
# rows made once per key, the operator's approval and denial, the challenge and the signed poll in the order the Rust
# coordinator checks them, one issuance per approval, the return of a host whose certificate expired, renewals, the
# scripts and knobs, the record, and the fixed defaults of the double. Requests are signed here with komira's keys, and
# the signed message is written out from the contract's bytes, not taken from the code under test.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from connect import GRPC_STATUS_INTERNAL
from crypto.cert import P256PrivateKey, csr_build
from proto_codec import decode_proto

from hostkeeper_enrollment import HOST_VALIDITY_SECS, HostId, KeyHash, P256Key, ProfileError, SignError
from hostkeeper_proto.agent import (
    Claims,
    EnrollRequest,
    EnrollResponse,
    EnrollState,
    HeartbeatRequest,
    HeartbeatResponse,
    PollRequest,
    PollResponse,
    PollState,
    RenewRequest,
    RenewResponse,
)
from hostkeeper_testkit.coordinator_model import (
    CoordinatorModel,
    empty_heartbeat_response,
    request_id_of,
    RPC_ENROLL,
    RPC_HEARTBEAT,
    RPC_POLL,
    RPC_POLL_SIGNED,
    RPC_RENEW,
    Refusal,
    Scripted,
    rpc_name,
)
from hostkeeper_testkit.p256_sign import sign_p256_der
from hostkeeper_testkit.tls_pki import TestPki

comptime _RSA_CSR = "fixtures/rsa2048-csr.der"


def _pki() raises -> ArcPointer[TestPki]:
    return ArcPointer[TestPki](TestPki())


@fieldwise_init
struct _Host(Movable):
    """A host: its key (PKCS#8), the CSR it sends and the id of its request."""

    var pkcs8: List[UInt8]
    var csr: List[UInt8]
    var request_id: String
    var spki: List[UInt8]


def _host() raises -> _Host:
    var key = P256PrivateKey.generate()
    var spki = key.public_key_der()
    var id = KeyHash.of_spki(Span(spki)).to_hex()
    return _Host(key.pkcs8_der(), csr_build(key, String("host:pending")), id^, spki^)


def _enroll_of(csr: List[UInt8]) -> EnrollRequest:
    return EnrollRequest(csr.copy(), Optional[Claims](), String("image"), String(), List[UInt8](), List[String]())


def _enroll_return(csr: List[UInt8], renewal_of: String) -> EnrollRequest:
    return EnrollRequest(csr.copy(), Optional[Claims](), String("image"), renewal_of.copy(), List[UInt8](), List[String]())


def _enroll_mac(csr: List[UInt8]) -> EnrollRequest:
    var nonce = List[UInt8]()
    nonce.append(UInt8(1))
    nonce.append(UInt8(2))
    return EnrollRequest(csr.copy(), Optional[Claims](), String("image"), String(), nonce^, List[String]())


def _unsigned(request_id: String) -> PollRequest:
    return PollRequest(request_id.copy(), List[UInt8](), List[UInt8]())


def _contract_message(request_id: String, nonce: List[UInt8]) -> List[UInt8]:
    """What a poll signs, from the contract's literal bytes: the 25 characters, a zero, the id, a zero, the nonce."""
    var tag = String("hostkeeper-enroll-poll-v1")
    var id = request_id.copy()
    var message = List[UInt8]()
    for b in tag.as_bytes():
        message.append(b)
    message.append(UInt8(0))
    for b in id.as_bytes():
        message.append(b)
    message.append(UInt8(0))
    for b in nonce:
        message.append(b)
    return message^


def _signed(host: _Host, nonce: List[UInt8]) raises -> PollRequest:
    var signature = sign_p256_der(Span(host.pkcs8), Span(_contract_message(host.request_id, nonce)))
    return PollRequest(host.request_id.copy(), nonce.copy(), signature^)


def _challenge(model: CoordinatorModel, host: _Host) raises -> List[UInt8]:
    return model.poll(_unsigned(host.request_id)).nonce.copy()


def _poll_signed(model: CoordinatorModel, host: _Host) raises -> PollResponse:
    return model.poll(_signed(host, _challenge(model, host)))


def _enrolled(model: CoordinatorModel, host: _Host, host_id: String) raises -> PollResponse:
    """Enroll, approve as `host_id`, and poll: the answer that issues the certificate."""
    _ = model.enroll(_enroll_of(host.csr))
    model.approve(host_id)
    return _poll_signed(model, host)


def _heartbeat_request() raises -> HeartbeatRequest:
    return decode_proto[HeartbeatRequest](List[UInt8]())


def _read(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def _refused_enroll(model: CoordinatorModel, request: EnrollRequest) raises -> Refusal:
    var caught = Optional[Refusal]()
    try:
        _ = model.enroll(request)
    except e:
        caught = Optional[Refusal](e)
    if not caught:
        raise Error("the Enroll was answered")
    return caught.take()


def _refused_poll(model: CoordinatorModel, request: PollRequest) raises -> Refusal:
    var caught = Optional[Refusal]()
    try:
        _ = model.poll(request)
    except e:
        caught = Optional[Refusal](e)
    if not caught:
        raise Error("the Poll was answered")
    return caught.take()


def _refused_renew(model: CoordinatorModel, request: RenewRequest) raises -> Refusal:
    var caught = Optional[Refusal]()
    try:
        _ = model.renew(request)
    except e:
        caught = Optional[Refusal](e)
    if not caught:
        raise Error("the Renew was answered")
    return caught.take()


def _refused_heartbeat(model: CoordinatorModel, request: HeartbeatRequest) raises -> Refusal:
    var caught = Optional[Refusal]()
    try:
        _ = model.heartbeat(request)
    except e:
        caught = Optional[Refusal](e)
    if not caught:
        raise Error("the Heartbeat was answered")
    return caught.take()


def _pending_poll() -> PollResponse:
    return PollResponse(PollState(PollState.POLL_STATE_PENDING), List[UInt8](), String(), String(), List[UInt8]())


# ---- enroll ------------------------------------------------------------------------------------------------------


# Proves a request for a new key is answered pending under the SHA-256 of its key, and recorded with the request as sent.
# Catches an id taken from anywhere but the key, a request answered decided at once, or a call not recorded.
def test_a_new_request_is_pending_with_its_key_hash_as_id() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    var answer = model.enroll(_enroll_of(host.csr))
    assert_equal(answer.request_id, host.request_id)
    assert_equal(answer.state.number(), EnrollState.ENROLL_STATE_PENDING)
    var calls = model.calls()
    assert_equal(len(calls), 1)
    assert_equal(calls[0].rpc, RPC_ENROLL)
    assert_true(calls[0].enroll.value().csr_der == host.csr)


# Proves a repost of the same key is the same request and keeps what the operator decided.
# Catches a second row for one key, or an approval lost by a repost.
def test_posting_the_same_key_again_is_the_same_request_and_keeps_its_approval() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    _ = model.enroll(_enroll_of(host.csr))
    model.approve("host-a")
    var again = model.enroll(_enroll_of(host.csr))
    assert_equal(again.request_id, host.request_id)
    assert_equal(again.state.number(), EnrollState.ENROLL_STATE_UNSPECIFIED)


# Proves a CSR that does not parse is refused bad_csr as INVALID_ARGUMENT, with the text a client reads.
# Catches a garbage request that makes a row, or a refusal of another token or code.
def test_a_csr_that_does_not_parse_is_refused_bad_csr() raises:
    var model = CoordinatorModel(_pki())
    var garbage = List[UInt8]()
    garbage.append(UInt8(1))
    garbage.append(UInt8(2))
    garbage.append(UInt8(3))
    var refused = _refused_enroll(model, _enroll_of(garbage))
    assert_equal(refused, Refusal.bad_csr())
    assert_equal(String(refused), "bad_csr (status 3)")


# Proves a CSR of an RSA key is refused key_not_p256, not bad_csr.
# Catches the two profile refusals answered alike.
def test_a_csr_of_a_key_that_is_not_p256_is_refused_key_not_p256() raises:
    var model = CoordinatorModel(_pki())
    var refused = _refused_enroll(model, _enroll_of(_read(_RSA_CSR)))
    assert_equal(refused, Refusal.key_not_p256())
    assert_equal(String(refused), "key_not_p256 (status 3)")


# Proves a new request at the pending limit is refused pending_full, the pending ones are kept, and the limit counts only
# pending requests.
# Catches a limit that drops an old request, one that refuses a repost, or one that counts decided requests.
def test_a_new_request_at_the_pending_limit_is_refused_pending_full_and_the_old_ones_are_kept() raises:
    var model = CoordinatorModel(_pki())
    model.set_pending_limit(Optional[Int](1))
    var first = _host()
    var second = _host()
    _ = model.enroll(_enroll_of(first.csr))
    var refused = _refused_enroll(model, _enroll_of(second.csr))
    assert_equal(refused, Refusal.pending_full())
    assert_equal(String(refused), "pending_full (status 8)")
    var repost = model.enroll(_enroll_of(first.csr))
    assert_equal(repost.state.number(), EnrollState.ENROLL_STATE_PENDING)
    model.approve("host-a")
    var admitted = model.enroll(_enroll_of(second.csr))
    assert_equal(admitted.state.number(), EnrollState.ENROLL_STATE_PENDING)


# Proves the answer_id knob replaces the request id of every Enroll answer and none else.
# Catches a knob that is consumed by one call or that changes the row's own id.
def test_answer_id_replaces_the_request_id_of_every_enroll_answer() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    model.set_answer_id(Optional[String]("an-id-nobody-made"))
    assert_equal(model.enroll(_enroll_of(host.csr)).request_id, "an-id-nobody-made")
    assert_equal(model.enroll(_enroll_of(host.csr)).request_id, "an-id-nobody-made")
    model.set_answer_id(Optional[String]())
    assert_equal(model.enroll(_enroll_of(host.csr)).request_id, host.request_id)


# Proves an Enroll of a host the operator denied is answered decided (the wire has no denied enroll state) and its Poll
# says denied.
# Catches a denial reported as pending, or no denial at the poll.
def test_a_denied_request_polls_denied_and_enrolls_as_decided() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    _ = model.enroll(_enroll_of(host.csr))
    model.deny("not a host of ours")
    var again = model.enroll(_enroll_of(host.csr))
    assert_equal(again.state.number(), EnrollState.ENROLL_STATE_UNSPECIFIED)
    var answer = _poll_signed(model, host)
    assert_equal(answer.state.number(), PollState.POLL_STATE_DENIED)
    assert_equal(len(answer.certificate_der), 0)


# Proves the approve-on-Mac-nonce knob approves a pending request whose Enroll carries a Mac nonce, as the host id given,
# and leaves one without a nonce pending.
# Catches an approval of every request, or a nonce that approves nothing.
def test_a_mac_nonce_approves_when_the_knob_is_set() raises:
    var pki = _pki()
    var model = CoordinatorModel(pki)
    model.set_approve_on_mac_nonce(Optional[String]("host-m"))
    var plain = _host()
    var plain_answer = model.enroll(_enroll_of(plain.csr))
    assert_equal(plain_answer.state.number(), EnrollState.ENROLL_STATE_PENDING)
    var host = _host()
    var answer = model.enroll(_enroll_mac(host.csr))
    assert_equal(answer.state.number(), EnrollState.ENROLL_STATE_UNSPECIFIED)
    var issued = _poll_signed(model, host)
    assert_equal(issued.host_id, "host-m")


# Proves a return (renewal_of) after the issued certificate expired opens a new episode: pending again, the certificate
# forgotten. The last second of validity is not expired.
# Catches an expiry off by one, a return that keeps an old approval, or a certificate that is issued again unasked.
def test_a_return_after_the_certificate_expired_opens_a_new_episode() raises:
    var pki = _pki()
    var model = CoordinatorModel(pki)
    var host = _host()
    _ = _enrolled(model, host, "host-a")
    var not_after = pki[].clock.now_unix() + HOST_VALIDITY_SECS
    pki[].clock.set(not_after)
    var last_second = model.enroll(_enroll_return(host.csr, "host-a"))
    assert_equal(last_second.state.number(), EnrollState.ENROLL_STATE_UNSPECIFIED)
    pki[].clock.set(not_after + 1)
    var returned = model.enroll(_enroll_return(host.csr, "host-a"))
    assert_equal(returned.state.number(), EnrollState.ENROLL_STATE_PENDING)
    assert_false(Bool(model.issued_for(host.request_id)))
    assert_equal(_poll_signed(model, host).state.number(), PollState.POLL_STATE_PENDING)


# Proves a repost after expiry that names no renewal_of keeps its approval, and so does a return before expiry.
# Catches an episode opened by expiry alone, or by a return alone.
def test_a_return_before_the_certificate_expired_keeps_its_approval() raises:
    var pki = _pki()
    var model = CoordinatorModel(pki)
    var host = _host()
    _ = _enrolled(model, host, "host-a")
    var early = model.enroll(_enroll_return(host.csr, "host-a"))
    assert_equal(early.state.number(), EnrollState.ENROLL_STATE_UNSPECIFIED)
    pki[].clock.set(pki[].clock.now_unix() + HOST_VALIDITY_SECS + 1)
    var plain = model.enroll(_enroll_of(host.csr))
    assert_equal(plain.state.number(), EnrollState.ENROLL_STATE_UNSPECIFIED)


# ---- poll --------------------------------------------------------------------------------------------------------


# Proves an unsigned poll is answered with a challenge: state unspecified, a nonce of the set length (32 by default) whose
# byte i is byte i modulo 8 of the big-endian counter, and a fresh one each time.
# Catches a nonce of the wrong length, a repeated nonce, or a challenge that carries more than a nonce.
def test_an_unsigned_poll_is_answered_with_a_challenge_of_the_set_length() raises:
    var model = CoordinatorModel(_pki())
    var first = model.poll(_unsigned("an-id"))
    assert_equal(first.state.number(), PollState.POLL_STATE_UNSPECIFIED)
    assert_equal(len(first.nonce), 32)
    assert_equal(len(first.certificate_der), 0)
    assert_equal(first.host_id, "")
    for i in range(32):
        assert_equal(Int(first.nonce[i]), 1 if i % 8 == 7 else 0)
    model.set_nonce_len(16)
    var second = model.poll(_unsigned("an-id"))
    assert_equal(len(second.nonce), 16)
    for i in range(16):
        assert_equal(Int(second.nonce[i]), 2 if i % 8 == 7 else 0)
    assert_false(first.nonce == second.nonce)


# Proves a signed poll of a pending request is answered pending.
# Catches an issuance before the operator approved.
def test_a_signed_poll_before_approval_is_pending() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    _ = model.enroll(_enroll_of(host.csr))
    var answer = _poll_signed(model, host)
    assert_equal(answer.state.number(), PollState.POLL_STATE_PENDING)
    assert_equal(len(answer.certificate_der), 0)


# Proves an approved request's signed poll issues a certificate the CA reads back as the host approved, for the request's
# key, with the CA's PEM beside it.
# Catches a certificate for another key or name, or no CA bundle.
def test_a_signed_poll_after_approval_issues_a_certificate_the_ca_reads_back_as_the_host_for_the_requests_key() raises:
    var pki = _pki()
    var model = CoordinatorModel(pki)
    var host = _host()
    var answer = _enrolled(model, host, "host-a")
    assert_equal(answer.state.number(), PollState.POLL_STATE_ISSUED)
    assert_equal(answer.host_id, "host-a")
    assert_equal(answer.ca_bundle_pem, pki[].ca_pem())
    var read_back = pki[].ca.bundle().host_certificate(Span(answer.certificate_der))
    assert_true(Bool(read_back))
    assert_equal(read_back.value().host_id.as_str(), "host-a")
    assert_true(read_back.value().key.spki_der() == host.spki)


# Proves a certificate is issued once per approval: a later poll returns the same bytes, and the model can say which were
# issued for a request.
# Catches a certificate made again at each poll (a new serial every time) or issued_for that invents one.
def test_the_certificate_is_issued_once_and_the_same_bytes_come_again() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    var first = _enrolled(model, host, "host-a")
    var second = _poll_signed(model, host)
    assert_true(first.certificate_der == second.certificate_der)
    var held = model.issued_for(host.request_id)
    assert_true(Bool(held))
    assert_true(held.value() == first.certificate_der)
    assert_false(Bool(model.issued_for("no-such-request")))


# Proves a nonce is good for one signed poll.
# Catches a nonce that can be replayed.
def test_a_nonce_is_good_for_one_signed_poll() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    _ = model.enroll(_enroll_of(host.csr))
    var nonce = _challenge(model, host)
    _ = model.poll(_signed(host, nonce))
    var replay = _refused_poll(model, _signed(host, nonce))
    assert_equal(replay, Refusal.bad_signature())
    assert_equal(String(replay), "bad_signature (status 16)")


# Proves a nonce the coordinator never gave is refused bad_signature.
# Catches a signed poll accepted on any nonce.
def test_a_nonce_nobody_gave_is_refused_bad_signature() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    _ = model.enroll(_enroll_of(host.csr))
    var invented = List[UInt8]()
    for _ in range(32):
        invented.append(UInt8(7))
    assert_equal(_refused_poll(model, _signed(host, invented)), Refusal.bad_signature())


# Proves a poll signed by another key than the request's is refused bad_signature, and the nonce is spent.
# Catches a signature that is not checked against the stored key.
def test_a_poll_signed_by_another_key_is_refused_bad_signature() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    var other = _host()
    _ = model.enroll(_enroll_of(host.csr))
    var nonce = _challenge(model, host)
    var forged = PollRequest(
        host.request_id.copy(),
        nonce.copy(),
        sign_p256_der(Span(other.pkcs8), Span(_contract_message(host.request_id, nonce))),
    )
    assert_equal(_refused_poll(model, forged), Refusal.bad_signature())
    assert_equal(_refused_poll(model, _signed(host, nonce)), Refusal.bad_signature())


# Proves a signed poll for a request id nobody made is refused unknown_request as NOT_FOUND, after the nonce check.
# Catches an unknown request answered pending, or checked before the nonce.
def test_a_poll_for_a_request_nobody_made_is_refused_unknown_request() raises:
    var model = CoordinatorModel(_pki())
    var stranger = _host()
    var nonce = model.poll(_unsigned(stranger.request_id)).nonce.copy()
    var refused = _refused_poll(model, _signed(stranger, nonce))
    assert_equal(refused, Refusal.unknown_request())
    assert_equal(String(refused), "unknown_request (status 5)")
    assert_equal(_refused_poll(model, _signed(stranger, List[UInt8]())), Refusal.bad_signature())


# Proves the persistent unsigned answer replaces every nonce without being used up and without making a nonce, and the
# persistent signed answer comes only once the nonce, row and signature checked.
# Catches an answer consumed by its first use, a nonce made behind it, or a signed answer given to a bad poll.
def test_the_persistent_unsigned_answer_replaces_every_nonce_and_the_signed_one_waits_for_the_checks() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    _ = model.enroll(_enroll_of(host.csr))
    model.set_unsigned_poll_answer(Optional[PollResponse](_pending_poll()))
    assert_equal(model.poll(_unsigned(host.request_id)).state.number(), PollState.POLL_STATE_PENDING)
    assert_equal(model.poll(_unsigned(host.request_id)).state.number(), PollState.POLL_STATE_PENDING)
    model.set_unsigned_poll_answer(Optional[PollResponse]())
    var nonce = _challenge(model, host)
    assert_equal(Int(nonce[7]), 1)
    var denied = PollResponse(PollState(PollState.POLL_STATE_DENIED), List[UInt8](), String(), String(), List[UInt8]())
    model.set_signed_poll_answer(Optional[PollResponse](denied^))
    assert_equal(_refused_poll(model, _signed(_host(), nonce)), Refusal.unknown_request())
    assert_equal(model.poll(_signed(host, _challenge(model, host))).state.number(), PollState.POLL_STATE_DENIED)
    model.set_signed_poll_answer(Optional[PollResponse]())
    assert_equal(_poll_signed(model, host).state.number(), PollState.POLL_STATE_PENDING)


# ---- renew -------------------------------------------------------------------------------------------------------


# Proves a Renew for the key of an enrolled host is answered with a certificate for that key and host, and the CA's PEM.
# Catches a renewal for another key, or one that loses the host's name.
def test_renew_issues_a_certificate_for_the_enrolled_key() raises:
    var pki = _pki()
    var model = CoordinatorModel(pki)
    var host = _host()
    _ = _enrolled(model, host, "host-a")
    var renewed = model.renew(RenewRequest(host.csr.copy()))
    assert_equal(renewed.ca_bundle_pem, pki[].ca_pem())
    var read_back = pki[].ca.bundle().host_certificate(Span(renewed.certificate_der))
    assert_true(Bool(read_back))
    assert_equal(read_back.value().host_id.as_str(), "host-a")
    assert_true(read_back.value().key.spki_der() == host.spki)


# Proves a Renew by a key nobody enrolled, or one still pending, is refused renewal_not_allowed as FAILED_PRECONDITION.
# Catches a certificate for a host the operator never approved.
def test_renew_of_a_key_nobody_enrolled_is_refused_renewal_not_allowed() raises:
    var model = CoordinatorModel(_pki())
    var stranger = _host()
    var refused = _refused_renew(model, RenewRequest(stranger.csr.copy()))
    assert_equal(refused, Refusal.renewal_not_allowed())
    assert_equal(String(refused), "renewal_not_allowed (status 9)")
    var pending = _host()
    _ = model.enroll(_enroll_of(pending.csr))
    assert_equal(_refused_renew(model, RenewRequest(pending.csr.copy())), Refusal.renewal_not_allowed())


# Proves a CSR the profile refuses is refused as an Enroll's is, at a Renew too.
# Catches a renewal that reads a request nobody checked.
def test_a_renew_with_a_bad_csr_is_refused_as_an_enroll_is() raises:
    var model = CoordinatorModel(_pki())
    var garbage = List[UInt8]()
    garbage.append(UInt8(9))
    assert_equal(_refused_renew(model, RenewRequest(garbage^)), Refusal.bad_csr())
    assert_equal(_refused_renew(model, RenewRequest(_read(_RSA_CSR))), Refusal.key_not_p256())


# Proves the renew refusal answers its token as FAILED_PRECONDITION for an enrolled key, and that an unenrolled key is
# refused renewal_not_allowed before that token is read.
# Catches the two refusals read in the other order, or a token that is lost.
def test_renew_refusal_answers_the_token_as_failed_precondition() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    var stranger = _host()
    _ = _enrolled(model, host, "host-a")
    model.set_renew_refusal(Optional[String]("key_revoked"))
    var refused = _refused_renew(model, RenewRequest(host.csr.copy()))
    assert_equal(refused, Refusal.token(UInt8(9), "key_revoked"))
    assert_equal(String(refused), "key_revoked (status 9)")
    assert_equal(_refused_renew(model, RenewRequest(stranger.csr.copy())), Refusal.renewal_not_allowed())
    model.set_renew_refusal(Optional[String]())
    assert_true(len(model.renew(RenewRequest(host.csr.copy())).certificate_der) > 0)


# ---- lost replies ------------------------------------------------------------------------------------------------


# Proves a lost Enroll reply does its work (the row exists), is answered UNAVAILABLE with the Rust text, and is lost once.
# Catches a loss before the work, a loss that repeats, or another text.
def test_a_lost_enroll_reply_does_the_work_and_answers_unavailable_once() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    model.lose_reply_of(RPC_ENROLL)
    var lost = _refused_enroll(model, _enroll_of(host.csr))
    assert_equal(lost, Refusal.lost("Enroll"))
    assert_equal(String(lost), "the reply to Enroll was lost (status 14)")
    model.approve("host-a")
    var again = model.enroll(_enroll_of(host.csr))
    assert_equal(again.state.number(), EnrollState.ENROLL_STATE_UNSPECIFIED)


# Proves a lost unsigned-poll reply still gave its nonce (a poll signed on it is accepted), and a lost signed-poll reply
# still issued (the certificate is held); one kind of poll is not the other.
# Catches a nonce not remembered when its reply is lost, or an issuance skipped, or the two polls confused.
def test_a_lost_poll_reply_does_its_work_and_the_two_polls_are_told_apart() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    _ = model.enroll(_enroll_of(host.csr))
    model.approve("host-a")
    model.lose_reply_of(RPC_POLL)
    var lost = _refused_poll(model, _unsigned(host.request_id))
    assert_equal(String(lost), "the reply to UnsignedPoll was lost (status 14)")
    var counted = List[UInt8]()
    for i in range(32):
        counted.append(UInt8(1 if i % 8 == 7 else 0))
    model.lose_reply_of(RPC_POLL_SIGNED)
    var lost_signed = _refused_poll(model, _signed(host, counted))
    assert_equal(String(lost_signed), "the reply to SignedPoll was lost (status 14)")
    assert_true(Bool(model.issued_for(host.request_id)))
    model.lose_reply_of(RPC_POLL_SIGNED)
    var unsigned_is_not_signed = model.poll(_unsigned(host.request_id))
    assert_equal(len(unsigned_is_not_signed.nonce), 32)


# Proves a lost Renew reply issued, and a scripted answer is never lost (the loss waits for the next call that is not).
# Catches a loss applied to a scripted answer, or one that fires before the work.
def test_a_lost_renew_reply_and_a_scripted_answer_that_is_not_lost() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    _ = _enrolled(model, host, "host-a")
    model.lose_reply_of(RPC_RENEW)
    var scripted = RenewResponse(List[UInt8](), String("scripted"))
    model.script_renew(Scripted[RenewResponse].answer(scripted^))
    assert_equal(model.renew(RenewRequest(host.csr.copy())).ca_bundle_pem, "scripted")
    var lost = _refused_renew(model, RenewRequest(host.csr.copy()))
    assert_equal(String(lost), "the reply to Renew was lost (status 14)")
    assert_equal(len(model.calls()), 5)


# ---- scripts, record, heartbeat ----------------------------------------------------------------------------------


# Proves scripted answers come in call order, are returned as they are (a scripted duplicate-claim state included), make
# no row, and the model answers once the queue is empty.
# Catches a script applied out of order, replayed, or one that also runs the model.
def test_scripted_answers_come_in_order_and_then_the_model_answers() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    var first = EnrollResponse(String("first"), EnrollState(EnrollState.ENROLL_STATE_DUPLICATE_CLAIM))
    var second = EnrollResponse(String("second"), EnrollState(EnrollState.ENROLL_STATE_PENDING))
    model.script_enroll(Scripted[EnrollResponse].answer(first^))
    model.script_enroll(Scripted[EnrollResponse].answer(second^))
    var one = model.enroll(_enroll_of(host.csr))
    assert_equal(one.request_id, "first")
    assert_equal(one.state.number(), EnrollState.ENROLL_STATE_DUPLICATE_CLAIM)
    assert_equal(model.enroll(_enroll_of(host.csr)).request_id, "second")
    assert_equal(model.enroll(_enroll_of(host.csr)).request_id, host.request_id)
    var scripted_poll = PollResponse(PollState(PollState.POLL_STATE_DENIED), List[UInt8](), String(), String(), List[UInt8]())
    model.script_poll(Scripted[PollResponse].answer(scripted_poll^))
    assert_equal(model.poll(_unsigned(host.request_id)).state.number(), PollState.POLL_STATE_DENIED)
    assert_equal(len(model.poll(_unsigned(host.request_id)).nonce), 32)
    var features = empty_heartbeat_response()
    features.features.append(String("halt-v1"))
    model.script_heartbeat(Scripted[HeartbeatResponse].answer(features^))
    assert_equal(len(model.heartbeat(_heartbeat_request()).features), 1)
    assert_equal(len(model.heartbeat(_heartbeat_request()).features), 0)


# Proves a scripted status is raised as the refusal, for each of the four RPCs, and consumed.
# Catches a status that is swallowed, changed or left in the queue.
def test_a_scripted_status_is_raised_as_the_refusal() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    var status = Refusal.token(UInt8(7), "nope")
    model.script_heartbeat(Scripted[HeartbeatResponse].status(status.copy()))
    model.script_enroll(Scripted[EnrollResponse].status(status.copy()))
    model.script_poll(Scripted[PollResponse].status(status.copy()))
    model.script_renew(Scripted[RenewResponse].status(status.copy()))
    assert_equal(_refused_heartbeat(model, _heartbeat_request()), status)
    assert_equal(_refused_enroll(model, _enroll_of(host.csr)), status)
    assert_equal(_refused_poll(model, _unsigned(host.request_id)), status)
    assert_equal(_refused_renew(model, RenewRequest(host.csr.copy())), status)
    assert_equal(String(status), "nope (status 7)")
    assert_equal(model.enroll(_enroll_of(host.csr)).state.number(), EnrollState.ENROLL_STATE_PENDING)


# Proves the record holds every call in order, with the request as received, both polls under RPC_POLL, and that copies of
# a model share one record.
# Catches a call missing from the record, a poll recorded as another RPC, or a copy with its own state.
def test_the_record_holds_every_call_in_order_with_its_request() raises:
    var model = CoordinatorModel(_pki())
    var copy = model.copy()
    var host = _host()
    _ = copy.enroll(_enroll_of(host.csr))
    _ = model.heartbeat(_heartbeat_request())
    var nonce = _challenge(model, host)
    _ = copy.poll(_signed(host, nonce))
    _ = _refused_renew(copy, RenewRequest(host.csr.copy()))
    var calls = model.calls()
    assert_equal(len(calls), 5)
    assert_equal(calls[0].rpc, RPC_ENROLL)
    assert_equal(calls[1].rpc, RPC_HEARTBEAT)
    assert_true(Bool(calls[1].heartbeat))
    assert_equal(calls[2].rpc, RPC_POLL)
    assert_equal(len(calls[2].poll.value().signature), 0)
    assert_equal(calls[3].rpc, RPC_POLL)
    assert_true(len(calls[3].poll.value().signature) > 0)
    assert_equal(calls[4].rpc, RPC_RENEW)
    assert_true(calls[4].renew.value().csr_der == host.csr)
    assert_false(Bool(calls[0].poll))


# Proves an unscripted heartbeat is answered with nothing in it.
# Catches a default answer that carries an order or features.
def test_heartbeat_answers_empty_unless_scripted() raises:
    var model = CoordinatorModel(_pki())
    var answer = model.heartbeat(_heartbeat_request())
    assert_false(Bool(answer.order))
    assert_equal(len(answer.features), 0)
    assert_equal(len(answer.acks), 0)
    assert_equal(len(answer.health_written), 0)


# Proves approve refuses a host id that is not one, with the name error, and approves nothing.
# Catches an approval under a name the CA could not sign.
def test_approve_refuses_a_host_id_that_is_not_one() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    _ = model.enroll(_enroll_of(host.csr))
    var refused = False
    try:
        model.approve("Not A Host")
    except e:
        refused = String(e).startswith("host id")
    assert_true(refused)
    assert_equal(_poll_signed(model, host).state.number(), PollState.POLL_STATE_PENDING)


# ---- issuing -----------------------------------------------------------------------------------------------------


# Proves a failure of the CA to sign is an INTERNAL refusal that carries the CA's own text.
# Catches a failed issuance answered as success, or its text lost.
def test_issue_failure_is_an_internal_refusal() raises:
    var pki = _pki()
    var model = CoordinatorModel(pki)
    var host = _host()
    var past_the_last_certificate = UInt64(253_402_300_800)
    pki[].clock.set(past_the_last_certificate)
    _ = model.enroll(_enroll_of(host.csr))
    model.approve("host-a")
    var refused = _refused_poll(model, _signed(host, _challenge(model, host)))
    assert_equal(refused.code, GRPC_STATUS_INTERNAL)
    assert_equal(refused.message, String(SignError.clock_out_of_range(past_the_last_certificate)))


# Proves a host id that is no host id (set through the Mac-nonce knob, which is not checked) fails the issuance INTERNAL
# with the name error's text.
# Catches a certificate signed under a name that breaks the grammar.
def test_a_host_id_that_breaks_the_grammar_is_an_internal_refusal_at_the_issuance() raises:
    var model = CoordinatorModel(_pki())
    var host = _host()
    model.set_approve_on_mac_nonce(Optional[String]("Not A Host"))
    _ = model.enroll(_enroll_mac(host.csr))
    var refused = _refused_poll(model, _signed(host, _challenge(model, host)))
    assert_equal(refused.code, GRPC_STATUS_INTERNAL)
    assert_true(refused.message.startswith("host id"))


# Proves script_issue returns the queued bytes for the next issuance of its host (any host when empty), leaves them
# queued for another host, and that their not_after is read from the certificate: the last second is not expired, the next
# is.
# Catches scripted bytes ignored or used for the wrong host, and an expiry read from the wrong second.
def test_script_issue_returns_the_scripted_certificate() raises:
    var pki = _pki()
    var model = CoordinatorModel(pki)
    var host = _host()
    var serial = pki[].issue_serial()
    var made = pki[].ca.issue_host(HostId.parse("host-s"), P256Key.from_spki(Span(host.spki)), UInt64(1000), serial)
    model.script_issue(made.der.copy(), "host-s")
    var other = _host()
    var by_ca = _enrolled(model, other, "host-o")
    assert_true(by_ca.certificate_der != made.der)
    _ = model.enroll(_enroll_of(host.csr))
    model.approve("host-s")
    var issued = _poll_signed(model, host)
    assert_true(issued.certificate_der == made.der)
    pki[].clock.set(made.not_after)
    assert_equal(
        model.enroll(_enroll_return(host.csr, "host-s")).state.number(), EnrollState.ENROLL_STATE_UNSPECIFIED
    )
    pki[].clock.set(made.not_after + 1)
    assert_equal(model.enroll(_enroll_return(host.csr, "host-s")).state.number(), EnrollState.ENROLL_STATE_PENDING)


# Proves script_issue with no host id serves the next issuance of any host, and bytes that are no certificate count as
# expired at once.
# Catches an empty host id that matches nothing, or unparsable bytes read as valid forever.
def test_script_issue_for_any_host_and_bytes_that_are_no_certificate() raises:
    var pki = _pki()
    var model = CoordinatorModel(pki)
    var host = _host()
    var junk = List[UInt8]()
    junk.append(UInt8(1))
    junk.append(UInt8(2))
    model.script_issue(junk.copy(), "")
    var issued = _enrolled(model, host, "host-a")
    assert_true(issued.certificate_der == junk)
    var returned = model.enroll(_enroll_return(host.csr, "host-a"))
    assert_equal(returned.state.number(), EnrollState.ENROLL_STATE_PENDING)


# ---- the double --------------------------------------------------------------------------------------------------


# Proves the double answers the defaults of the Rust gRPC double: pending under the key's hash with no check of the
# request profile, a nonce of 32 nines for an unsigned poll, pending for a signed one, the fixed renewal and an empty
# heartbeat; and refuses an Enroll that holds no key to hash.
# Catches a double that runs the logic (and so refuses what the client tests send), or defaults that differ.
def test_double_mode_answers_the_defaults_of_the_rust_double() raises:
    var pki = _pki()
    var model = CoordinatorModel.double(pki)
    var host = _host()
    var enrolled = model.enroll(_enroll_of(host.csr))
    assert_equal(enrolled.request_id, host.request_id)
    assert_equal(enrolled.state.number(), EnrollState.ENROLL_STATE_PENDING)
    var rsa = model.enroll(_enroll_of(_read(_RSA_CSR)))
    assert_equal(rsa.state.number(), EnrollState.ENROLL_STATE_PENDING)
    assert_equal(_refused_enroll(model, _enroll_of(List[UInt8]())), Refusal.bad_csr())
    var challenge = model.poll(_unsigned(host.request_id))
    assert_equal(len(challenge.nonce), 32)
    for i in range(32):
        assert_equal(Int(challenge.nonce[i]), 9)
    var signature = List[UInt8]()
    signature.append(UInt8(1))
    var signed = model.poll(PollRequest(host.request_id.copy(), challenge.nonce.copy(), signature^))
    assert_equal(signed.state.number(), PollState.POLL_STATE_PENDING)
    var renewed = model.renew(RenewRequest(List[UInt8]()))
    assert_equal(String(unsafe_from_utf8=Span(renewed.certificate_der)), "a renewed certificate")
    assert_equal(renewed.ca_bundle_pem, "a bundle")
    assert_equal(len(model.heartbeat(_heartbeat_request()).features), 0)
    assert_equal(len(model.calls()), 7)
    var features = empty_heartbeat_response()
    features.features.append(String("x"))
    model.script_heartbeat(Scripted[HeartbeatResponse].answer(features^))
    assert_equal(len(model.heartbeat(_heartbeat_request()).features), 1)


# ---- helpers of the testkit --------------------------------------------------------------------------------------


# Proves request_id_of is the hash of the CSR's key and refuses bytes that hold no key, as a bad_csr profile error.
# Catches an id taken from the whole CSR, or garbage hashed as if it were a key.
def test_request_id_of_is_the_hash_of_the_csrs_key() raises:
    var host = _host()
    assert_equal(request_id_of(Span(host.csr)), host.request_id)
    var refused = Optional[ProfileError]()
    try:
        _ = request_id_of(Span(List[UInt8]()))
    except e:
        refused = Optional[ProfileError](e)
    assert_true(Bool(refused))
    assert_equal(refused.value().token(), "bad_csr")


# Proves each refusal constructor names its code and its one-token message, compares by both, and writes the text a
# client reads.
# Catches a token or status swapped between refusals.
def test_refusals_carry_their_code_and_token() raises:
    assert_equal(String(Refusal.bad_csr()), "bad_csr (status 3)")
    assert_equal(String(Refusal.key_not_p256()), "key_not_p256 (status 3)")
    assert_equal(String(Refusal.pending_full()), "pending_full (status 8)")
    assert_equal(String(Refusal.unknown_request()), "unknown_request (status 5)")
    assert_equal(String(Refusal.bad_signature()), "bad_signature (status 16)")
    assert_equal(String(Refusal.renewal_not_allowed()), "renewal_not_allowed (status 9)")
    assert_equal(String(Refusal.lost("Renew")), "the reply to Renew was lost (status 14)")
    assert_true(Refusal.bad_csr() != Refusal.key_not_p256())
    assert_true(Refusal.token(UInt8(3), "bad_csr") == Refusal.bad_csr())
    assert_true(Refusal.token(UInt8(4), "bad_csr") != Refusal.bad_csr())


# Proves the names the lost-reply text uses, one per call kind.
# Catches the signed and unsigned polls told by one name.
def test_rpc_names_tell_the_calls_apart() raises:
    assert_equal(rpc_name(RPC_HEARTBEAT), "Heartbeat")
    assert_equal(rpc_name(RPC_ENROLL), "Enroll")
    assert_equal(rpc_name(RPC_POLL), "UnsignedPoll")
    assert_equal(rpc_name(RPC_POLL_SIGNED), "SignedPoll")
    assert_equal(rpc_name(RPC_RENEW), "Renew")


# Proves a scripted answer holds a message or a status, never both.
# Catches the two constructors filling the same field.
def test_a_scripted_answer_is_a_message_or_a_status() raises:
    var answer = Scripted[RenewResponse].answer(RenewResponse(List[UInt8](), String("x")))
    assert_true(Bool(answer.message))
    assert_false(Bool(answer.refusal))
    var status = Scripted[RenewResponse].status(Refusal.bad_csr())
    assert_false(Bool(status.message))
    assert_true(Bool(status.refusal))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
