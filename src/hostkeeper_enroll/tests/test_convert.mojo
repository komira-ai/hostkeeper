# =============================================================================
# test_convert.mojo -- the port's plain types and the messages of
# `hostkeeper.agent.v1`, both ways, with no server.
# =============================================================================
#
# The convert-level tests of crates/hostkeeper-enroll/src/grpc/tests.rs. The Rust
# tests read the messages a double saw after a call; these build the messages and
# call the conversions, so what the double saw is the message `enroll_request`,
# `poll_request` or `renew_request` makes, held field for field and through
# komira's protobuf codec. A gRPC status is a code and a message here, as the
# conversions take it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from encoding import pem_encode
from hostkeeper_proto.agent import (
    Claims as PbClaims,
    EnrollRequest as PbEnrollRequest,
    EnrollResponse,
    EnrollState as PbEnrollState,
    PollRequest,
    PollResponse,
    PollState as PbPollState,
    RenewRequest as PbRenewRequest,
    RenewResponse,
)
from proto_codec import decode_proto, encode_proto

from hostkeeper_enrollment.profile import P256Key
from hostkeeper_enroll.testcerts import TestCa

from hostkeeper_enroll.convert import (
    code_name,
    enroll_answer,
    enroll_request,
    pem,
    poll_answer,
    poll_request,
    quoted,
    reason,
    renew_answer_ok,
    renew_answer_status,
    renew_request,
    status_error,
)
from hostkeeper_enroll.fakes import host_key
from hostkeeper_enroll.wire import (
    Claims,
    EnrollAnswer,
    EnrollRequest,
    EnrollState,
    HostId,
    Issued,
    MAC_NONCE_BYTES,
    MacNonce,
    Poll,
    PollAnswer,
    Reason,
    RenewAnswer,
    RenewRequest,
    RequestId,
    TransportError,
    poll_message,
)


def _id() -> RequestId:
    var spki: List[UInt8] = [0x61, 0x20, 0x6B, 0x65, 0x79]
    return RequestId.of_spki(Span(spki))


def _bytes_of(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _full_request() -> EnrollRequest:
    var claims = Claims()
    claims.machine_id = Optional[String]("machine-1")
    claims.product_serial = Optional[String]("serial-1")
    claims.product_uuid = Optional[String]("uuid-1")
    claims.network_addresses = ["02:00:00:00:00:01", "02:00:00:00:00:02"]
    claims.mac_serial = Optional[String]("mac-serial-1")
    claims.platform_uuid = Optional[String]("platform-uuid-1")
    claims.bmc_mac = Optional[String]("0c:c4:7a:00:00:01")
    var nonce = MacNonce.new(List[UInt8](length=MAC_NONCE_BYTES, fill=0x5A))
    return EnrollRequest(
        _bytes_of("csr-1"),
        claims^,
        String("image-1"),
        HostId.new(String("web-1")),
        nonce^,
    )


def _bare_request() -> EnrollRequest:
    return EnrollRequest(_bytes_of("csr-2"), Claims(), String(), Optional[HostId](), Optional[MacNonce]())


def _enroll_error(reply: EnrollResponse) raises -> String:
    try:
        _ = enroll_answer(reply)
    except e:
        return String(e)
    raise Error("the answer was accepted")


def _poll_error(reply: PollResponse) raises -> String:
    try:
        _ = poll_answer(reply)
    except e:
        return String(e)
    raise Error("the answer was accepted")


def _renew_error(code: Int, message: String) raises -> String:
    try:
        _ = renew_answer_status(code, message)
    except e:
        return String(e)
    raise Error("the answer was accepted")


def _poll_response(state: Int) -> PollResponse:
    return PollResponse(PbPollState(state), List[UInt8](), String(), String(), List[UInt8]())


def _check_claims(got: PbClaims, expected: PbClaims) raises:
    assert_equal(got.machine_id, expected.machine_id)
    assert_equal(got.dmi_serial, expected.dmi_serial)
    assert_equal(got.product_uuid, expected.product_uuid)
    assert_true(got.addresses == expected.addresses)
    assert_equal(got.mac_serial, expected.mac_serial)
    assert_equal(got.platform_uuid, expected.platform_uuid)
    assert_equal(got.bmc_mac, expected.bmc_mac)


# Proves an Enroll request reaches the coordinator field for field: the claims, the image, the host it returns for and the
# Mac nonce, the absent claims, the absent return and the absent nonce as empty, the claims message always there, and no
# host key fingerprint; and that the messages survive komira's protobuf codec. Catches a field dropped, moved to another
# field or defaulted, and an absent claim sent as a value.
def test_an_enroll_request_goes_field_for_field_and_its_answer_is_read() raises:
    var full = enroll_request(_full_request())
    assert_true(full.csr_der == _bytes_of("csr-1"))
    assert_equal(full.image, "image-1")
    assert_equal(full.renewal_of, "web-1")
    assert_true(full.mac_nonce == List[UInt8](length=MAC_NONCE_BYTES, fill=0x5A))
    assert_equal(len(full.host_key_fingerprints), 0)
    assert_true(Bool(full.claims))
    var expected = PbClaims(
        String("machine-1"),
        String("serial-1"),
        String("uuid-1"),
        ["02:00:00:00:00:01", "02:00:00:00:00:02"],
        String("mac-serial-1"),
        String("platform-uuid-1"),
        String("0c:c4:7a:00:00:01"),
    )
    _check_claims(full.claims.value(), expected)

    var bare = enroll_request(_bare_request())
    assert_true(bare.csr_der == _bytes_of("csr-2"))
    assert_equal(bare.image, "")
    assert_equal(bare.renewal_of, "")
    assert_equal(len(bare.mac_nonce), 0)
    assert_equal(len(bare.host_key_fingerprints), 0)
    assert_true(Bool(bare.claims))
    _check_claims(
        bare.claims.value(),
        PbClaims(String(), String(), String(), List[String](), String(), String(), String()),
    )

    var back = decode_proto[PbEnrollRequest](encode_proto(full))
    assert_true(back.csr_der == full.csr_der)
    assert_equal(back.image, "image-1")
    assert_equal(back.renewal_of, "web-1")
    assert_true(back.mac_nonce == full.mac_nonce)
    _check_claims(back.claims.value(), expected)

    var id = _id()
    for state in [PbEnrollState.ENROLL_STATE_PENDING, PbEnrollState.ENROLL_STATE_DUPLICATE_CLAIM]:
        var answer = enroll_answer(EnrollResponse(id.as_str(), PbEnrollState(state)))
        assert_true(answer == EnrollAnswer(id, EnrollState.pending()))


# Proves the coordinator's answer to a post of a request that waits for no operator any more, UNSPECIFIED, is read as
# decided. Catches that answer taken as an error, which would keep a host that was approved by its nonce from polling.
def test_an_enroll_answered_unspecified_is_decided() raises:
    var id = _id()
    var answer = enroll_answer(EnrollResponse(id.as_str(), PbEnrollState(PbEnrollState.ENROLL_STATE_UNSPECIFIED)))
    assert_true(answer == EnrollAnswer(id, EnrollState.decided()))


# Proves an Enroll answer the port cannot represent, a request id that is not lower-case hex and a state this daemon does
# not know, is a transport error with the coordinator's text quoted. Catches such an answer taken for an answer, or
# given a default.
def test_an_enroll_answer_the_port_cannot_represent_is_a_transport_error() raises:
    var id = _id()
    var upper = id.as_str().upper()
    assert_equal(
        _enroll_error(EnrollResponse(upper, PbEnrollState(1))),
        'Enroll answered the request id "' + upper + '", which is not 64 lower-case hex digits',
    )
    assert_equal(
        _enroll_error(EnrollResponse(id.as_str(), PbEnrollState(99))),
        "Enroll answered state 99, which this daemon does not know",
    )
    assert_equal(
        _enroll_error(EnrollResponse(String(), PbEnrollState(1))),
        'Enroll answered the request id "", which is not 64 lower-case hex digits',
    )


# Proves a Poll answer is read as its state says: pending, denied with the reason `denied`, issued with the host id, the
# certificate as the PEM of the DER the coordinator sent and the bundle, and a challenge with its nonce; and a state this
# daemon does not know is an error. Catches a Poll answer read as another state.
def test_poll_answers_are_read_into_the_ports_types() raises:
    var ca = TestCa(UInt8(0x70))
    assert_true(poll_answer(_poll_response(1)) == PollAnswer.pending())
    assert_true(poll_answer(_poll_response(3)) == PollAnswer.denied(Reason.new(String("denied")).value()))
    var issued = PollResponse(PbPollState(2), ca.der.copy(), String("web-1"), ca.pem.copy(), List[UInt8]())
    assert_true(poll_answer(issued) == PollAnswer.issued(Issued(String("web-1"), ca.pem.copy(), ca.pem.copy())))
    var nonce = List[UInt8](length=32, fill=0x33)
    var challenge = PollResponse(PbPollState(0), List[UInt8](), String(), String(), nonce.copy())
    assert_true(poll_answer(challenge) == PollAnswer.challenge(nonce.copy()))
    assert_equal(_poll_error(_poll_response(7)), "Poll answered state 7, which this daemon does not know")


# Proves a refusal of Enroll or Poll, a gRPC status, is a transport error that names the status, and a long message of the
# coordinator is repeated in 64 characters. Catches a refusal lost or turned into an answer, and a long message repeated
# whole in an error.
def test_a_status_answering_enroll_or_poll_is_a_transport_error_naming_it() raises:
    assert_equal(
        String(status_error("Enroll", 8, "pending_full")),
        'Enroll was answered with the status ResourceExhausted: "pending_full"',
    )
    var long = _repeat("x", 100)
    assert_equal(
        String(status_error("Enroll", 3, long)),
        'Enroll was answered with the status InvalidArgument: "' + _repeat("x", 64) + '"',
    )
    assert_equal(
        String(status_error("Poll", 5, "unknown_request")),
        'Poll was answered with the status NotFound: "unknown_request"',
    )
    assert_equal(quoted("a\"b\n"), '"a\\"b\\n"')
    assert_equal(quoted(_repeat("x", 64)), '"' + _repeat("x", 64) + '"')


# Proves a Renew answer is read as its status says: the certificate as PEM with the host id the request named; a status
# whose message is one reason token is the refusal with that reason; and any other status is a transport error. Catches a
# renewed certificate not handed on with the host id of the request, a refusal not carried as its reason, and any other
# status taken for a refusal.
def test_renew_answers_are_read_into_the_ports_types() raises:
    var ca = TestCa(UInt8(0x70))
    var host = HostId.new(String("web-1")).value()
    var issued = renew_answer_ok(RenewResponse(ca.der.copy(), ca.pem.copy()), host)
    assert_true(issued == RenewAnswer.issued(Issued(String("web-1"), ca.pem.copy(), ca.pem.copy())))
    assert_true(renew_answer_status(7, "denied") == RenewAnswer.refused(Reason.new(String("denied")).value()))
    assert_equal(
        _renew_error(14, "try again later"),
        'Renew was answered with the status Unavailable: "try again later"',
    )
    var request = renew_request(RenewRequest(host, _bytes_of("csr-3")))
    assert_true(request.csr_der == _bytes_of("csr-3"))
    var back = decode_proto[PbRenewRequest](encode_proto(request))
    assert_true(back.csr_der == _bytes_of("csr-3"))


# Proves a reason that is not a token is an error whose text repeats the coordinator's, quoted. Catches a reason that is
# not a token taken as one, and the coordinator's text repeated unquoted.
def test_a_reason_that_is_not_a_token_is_an_error() raises:
    var caught = Optional[TransportError]()
    try:
        _ = reason("Poll", "Not A Token")
    except e:
        caught = Optional[TransportError](e^)
    assert_true(Bool(caught))
    assert_equal(
        String(caught.value()),
        'Poll answered the reason "Not A Token", which is not a reason token',
    )
    assert_equal(String(reason("Poll", "denied")), "denied")


# Proves a certificate that cannot be written as PEM is a transport error that names the type and repeats what the PEM
# writer said, and one that can is the PEM of komira's writer. Catches a certificate or key handed on in a default.
def test_a_pem_that_cannot_be_written_is_a_transport_error() raises:
    var der: List[UInt8] = [0x64, 0x65, 0x72]
    var why = String()
    try:
        _ = pem_encode("BAD\nLABEL", Span(der))
        raise Error("komira wrote a PEM with a bad label")
    except e:
        why = String(e)
    var caught = Optional[TransportError]()
    try:
        _ = pem("BAD\nLABEL", Span(der))
    except e:
        caught = Optional[TransportError](e^)
    assert_true(Bool(caught))
    assert_equal(String(caught.value()), 'cannot write a "BAD\\nLABEL" as PEM: ' + why)
    assert_equal(pem("CERTIFICATE", Span(der)), pem_encode("CERTIFICATE", Span(der)))


# Proves the poll a daemon sends follows the documented challenge: an unsigned poll carries an empty nonce and signature,
# the signed one carries the nonce and a signature that verifies under the host's key over the contract's bytes written
# out here, and the PollResponse of a challenge is the nonce in field five on the wire. Catches a poll that does not
# follow the contract.
def test_a_poll_round_trips_the_documented_challenge() raises:
    var key = host_key(UInt8(9))
    var id = key.request_id()
    var unsigned = poll_request(Poll(id, List[UInt8](), List[UInt8]()))
    assert_equal(unsigned.request_id, id.as_str())
    assert_equal(len(unsigned.nonce), 0)
    assert_equal(len(unsigned.signature), 0)

    var nonce = List[UInt8](length=32, fill=0x33)
    var message = poll_message(id, Span(nonce))
    var signature = key.sign(Span(message))
    var signed = poll_request(Poll(id, nonce.copy(), signature.copy()))
    assert_equal(signed.request_id, id.as_str())
    assert_true(signed.nonce == nonce)
    assert_true(signed.signature == signature)
    var back = decode_proto[PollRequest](encode_proto(signed))
    assert_true(back.nonce == nonce)
    assert_true(back.signature == signature)

    var documented = _bytes_of("hostkeeper-enroll-poll-v1")
    documented.append(0)
    documented.extend(_bytes_of(id.as_str()))
    documented.append(0)
    documented.extend(Span(nonce))
    assert_true(documented == message)
    assert_true(P256Key.from_spki(Span(key.spki_der())).verify(Span(documented), Span(signature)))

    var challenge = PollResponse(PbPollState(0), List[UInt8](), String(), String(), nonce.copy())
    var wire = encode_proto(challenge)
    var expected: List[UInt8] = [0x2A, 0x20]
    expected.extend(Span(nonce))
    # komira's encoder may write the zero state (08 00) that prost leaves out; either parses the same, so the nonce field is
    # what is held: field 5, 32 bytes, at the end.
    assert_true(len(wire) >= len(expected) and wire[len(wire) - len(expected) :] == expected)
    assert_true(poll_answer(decode_proto[PollResponse](wire^)) == PollAnswer.challenge(nonce.copy()))


# Proves every gRPC status code has the name tonic writes for it, and a number that is no code is Unknown. Catches a
# name misspelt in the error a log would show, and a code mapped to its neighbour's name.
def test_every_status_code_has_its_tonic_name() raises:
    var names = List[String]()
    names.append("Ok")
    names.append("Cancelled")
    names.append("Unknown")
    names.append("InvalidArgument")
    names.append("DeadlineExceeded")
    names.append("NotFound")
    names.append("AlreadyExists")
    names.append("PermissionDenied")
    names.append("ResourceExhausted")
    names.append("FailedPrecondition")
    names.append("Aborted")
    names.append("OutOfRange")
    names.append("Unimplemented")
    names.append("Internal")
    names.append("Unavailable")
    names.append("DataLoss")
    names.append("Unauthenticated")
    assert_equal(len(names), 17)
    for code in range(17):
        assert_equal(code_name(code), names[code])
    assert_equal(code_name(17), "Unknown")
    assert_equal(code_name(-1), "Unknown")
    assert_equal(code_name(99), "Unknown")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
