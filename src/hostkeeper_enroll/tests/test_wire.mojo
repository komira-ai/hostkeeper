# =============================================================================
# test_wire.mojo -- the names and messages of the enrollment contract.
# =============================================================================
#
# The port of the unit tests of crates/hostkeeper-enroll/src/wire.rs (request id,
# host id and reason grammars), with the contract bytes of a signed poll written
# out here and not by the library, and the plain types' constructors and equality
# that the enroller reads answers through. `MacNonce` is here at the type level;
# test_nonce.mojo holds its test of the enroller.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_enroll.wire import (
    Claims,
    EnrollAnswer,
    EnrollRequest,
    EnrollState,
    HostId,
    Issued,
    MAC_NONCE_BYTES,
    MAX_HOST_ID,
    MAX_REASON,
    MacNonce,
    NONCE_MAX,
    NONCE_MIN,
    Poll,
    PollAnswer,
    Reason,
    RenewAnswer,
    RenewRequest,
    RequestId,
    TransportError,
    poll_message,
)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


def _id() -> RequestId:
    var spki: List[UInt8] = [0x61, 0x20, 0x6B, 0x65, 0x79]
    return RequestId.of_spki(Span(spki))


def _request_id_of(text: String) -> Bool:
    return Bool(RequestId.parse(text))


# Proves a request id from the coordinator is exactly 64 lower-case hex digits.
# Catches a request id taken without its grammar: too short, too long, upper case, a non-hex digit.
def test_a_received_request_id_is_64_lower_case_hex_digits() raises:
    var id = _id()
    var parsed = RequestId.parse(id.as_str())
    assert_true(Bool(parsed))
    assert_true(parsed.value() == id)
    var text = id.as_str()
    var short = String(text[byte=1 : 64])
    var long = text + "0"
    var upper = text.upper()
    var foreign = String(text[byte=1 : 64]) + "g"
    assert_false(_request_id_of(""))
    assert_false(_request_id_of(short))
    assert_false(_request_id_of(long))
    assert_false(_request_id_of(upper))
    assert_false(_request_id_of(foreign))


# Proves a host id is one to 64 bytes of letters, digits, dot, underscore and dash.
# Catches a host id outside its grammar: empty, too long, or holding a space, a separator or a control character.
def test_a_host_id_has_its_grammar() raises:
    var longest = _repeat("a", MAX_HOST_ID)
    var dotted = String("web") + chr(46) + "1"
    var good = List[String]()
    good.append("web-1")
    good.append("Web_1-a")
    good.append(dotted)
    good.append(longest)
    for i in range(len(good)):
        var made = HostId.new(good[i])
        assert_true(Bool(made))
        assert_equal(made.value().as_str(), good[i])
    var long = _repeat("a", MAX_HOST_ID + 1)
    var bad = List[String]()
    bad.append("")
    bad.append("web 1")
    bad.append("web\n1")
    bad.append("web/1")
    bad.append("web:1")
    bad.append(long)
    for i in range(len(bad)):
        assert_false(Bool(HostId.new(bad[i])))
    assert_equal(HostId.new(String("web-1")).value().subject(), "host:web-1")


# Proves a reason is one to 64 bytes of lower-case letters, digits and underscore.
# Catches a reason that is not a token (empty, upper case, a space, a control character, too long) reaching a log line.
def test_a_reason_is_a_token() raises:
    var longest = _repeat("a", MAX_REASON)
    var good = List[String]()
    good.append("duplicate_claim")
    good.append("pending_full")
    good.append("v2")
    good.append(longest)
    for i in range(len(good)):
        var made = Reason.new(good[i])
        assert_true(Bool(made))
        assert_equal(String(made.value()), good[i])
    var long = _repeat("a", MAX_REASON + 1)
    var bad = List[String]()
    bad.append("")
    bad.append("Denied")
    bad.append("a b")
    bad.append("denied\n")
    bad.append("denied-x")
    bad.append(long)
    for i in range(len(bad)):
        assert_false(Bool(Reason.new(bad[i])))


# Proves the bytes a signed poll signs are the context, a zero, the 64 hex characters of the request id, a zero and the
# nonce, written here byte for byte. Catches a change of the context, of a separator or of the order of the parts.
def test_the_poll_message_is_the_contract_bytes() raises:
    var id = _id()
    var nonce = List[UInt8]()
    for i in range(16):
        nonce.append(UInt8(i + 1))
    var expected: List[UInt8] = [
        0x68, 0x6F, 0x73, 0x74, 0x6B, 0x65, 0x65, 0x70, 0x65, 0x72, 0x2D, 0x65, 0x6E,
        0x72, 0x6F, 0x6C, 0x6C, 0x2D, 0x70, 0x6F, 0x6C, 0x6C, 0x2D, 0x76, 0x31,
        0x00,
    ]
    expected.extend(_bytes_of(id.as_str()))
    expected.append(0)
    expected.extend(Span(nonce))
    var got = poll_message(id, Span(nonce))
    assert_true(got == expected)
    assert_equal(len(got), 25 + 1 + 64 + 1 + 16)
    assert_equal(NONCE_MIN, 16)
    assert_equal(NONCE_MAX, 64)


# Proves a request id is the lower-case hex SHA-256 of the key's SubjectPublicKeyInfo. Catches an id made from another
# digest, another case or another input.
def test_a_request_id_is_the_sha256_of_the_spki() raises:
    var abc: List[UInt8] = [0x61, 0x62, 0x63]
    assert_equal(
        RequestId.of_spki(Span(abc)).as_str(),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    )
    assert_equal(String(RequestId.of_spki(Span(abc))), RequestId.of_spki(Span(abc)).as_str())


# Proves a nonce of any length but 32 bytes is no Mac nonce, and one of 32 keeps its bytes and its digest.
# Catches a nonce of the wrong length made a nonce.
def test_a_nonce_of_another_length_is_no_nonce() raises:
    assert_false(Bool(MacNonce.new(List[UInt8]())))
    assert_false(Bool(MacNonce.new(List[UInt8](length=MAC_NONCE_BYTES - 1, fill=1))))
    assert_false(Bool(MacNonce.new(List[UInt8](length=MAC_NONCE_BYTES + 1, fill=1))))
    var nonce = MacNonce.new(List[UInt8](length=MAC_NONCE_BYTES, fill=1))
    assert_true(Bool(nonce))
    assert_true(nonce.value().as_bytes() == List[UInt8](length=MAC_NONCE_BYTES, fill=1))
    var digest = nonce.value().digest()
    assert_equal(len(digest), 32)
    var again = MacNonce.new(List[UInt8](length=MAC_NONCE_BYTES, fill=1))
    assert_true(nonce.value() == again.value())
    assert_true(digest == again.value().digest())
    var other = MacNonce.new(List[UInt8](length=MAC_NONCE_BYTES, fill=2))
    assert_false(nonce.value() == other.value())
    assert_false(digest == other.value().digest())


# Proves what a nonce writes shows no byte of it. Catches a nonce that reaches a log line or an error text.
def test_a_mac_nonce_prints_no_byte() raises:
    var nonce = MacNonce.new(List[UInt8](length=MAC_NONCE_BYTES, fill=0x5A))
    assert_equal(String(nonce.value()), "MacNonce(..)")


# Proves the claims start empty and compare by every field. Catches a claim left out of the comparison, which would make
# two requests that differ in it the same request.
def test_claims_start_empty_and_compare_by_every_field() raises:
    var empty = Claims()
    assert_false(Bool(empty.machine_id))
    assert_equal(len(empty.network_addresses), 0)
    assert_true(empty == Claims())
    var fields = List[Claims]()
    for i in range(7):
        var one = Claims()
        if i == 0:
            one.machine_id = Optional[String](String("m"))
        elif i == 1:
            one.product_serial = Optional[String](String("s"))
        elif i == 2:
            one.product_uuid = Optional[String](String("u"))
        elif i == 3:
            one.network_addresses.append(String("02:00:00:00:00:01"))
        elif i == 4:
            one.mac_serial = Optional[String](String("ms"))
        elif i == 5:
            one.platform_uuid = Optional[String](String("pu"))
        else:
            one.bmc_mac = Optional[String](String("0c:c4:7a:00:00:01"))
        assert_false(one == empty)
        assert_true(one == one.copy())
        fields.append(one^)


# Proves an enroll request compares by its key request, claims, image, return and nonce. Catches a repost that differs
# in one of them being taken for the same request.
def test_an_enroll_request_compares_by_every_field() raises:
    var csr: List[UInt8] = [1, 2, 3]
    var home = HostId.new(String("web-1"))
    var nonce = MacNonce.new(List[UInt8](length=MAC_NONCE_BYTES, fill=7))
    var base = EnrollRequest(csr.copy(), Claims(), String("image-1"), Optional[HostId](), Optional[MacNonce]())
    assert_true(base == base.copy())
    var other_csr: List[UInt8] = [1, 2, 4]
    assert_false(base == EnrollRequest(other_csr^, Claims(), String("image-1"), Optional[HostId](), Optional[MacNonce]()))
    var claimed = Claims()
    claimed.machine_id = Optional[String](String("m"))
    assert_false(base == EnrollRequest(csr.copy(), claimed^, String("image-1"), Optional[HostId](), Optional[MacNonce]()))
    assert_false(base == EnrollRequest(csr.copy(), Claims(), String("image-2"), Optional[HostId](), Optional[MacNonce]()))
    assert_false(base == EnrollRequest(csr.copy(), Claims(), String("image-1"), home.copy(), Optional[MacNonce]()))
    assert_false(base == EnrollRequest(csr.copy(), Claims(), String("image-1"), Optional[HostId](), nonce.copy()))


# Proves the answers carry what their kind says and compare by it. Catches an answer whose reason, nonce or certificate
# is dropped from the comparison.
def test_the_answers_compare_by_what_they_carry() raises:
    var id = _id()
    var denied = Reason.new(String("duplicate_claim")).value()
    var other = Reason.new(String("pending_full")).value()
    assert_true(EnrollState.pending() == EnrollState.pending())
    assert_false(EnrollState.pending() == EnrollState.decided())
    assert_false(EnrollState.denied(denied) == EnrollState.denied(other))
    assert_true(EnrollAnswer(id, EnrollState.denied(denied)) == EnrollAnswer(id, EnrollState.denied(denied)))
    assert_false(EnrollAnswer(id, EnrollState.pending()) == EnrollAnswer(id, EnrollState.decided()))
    var nonce: List[UInt8] = [1, 2, 3]
    var other_nonce: List[UInt8] = [1, 2, 4]
    assert_true(PollAnswer.challenge(nonce.copy()) == PollAnswer.challenge(nonce.copy()))
    assert_false(PollAnswer.challenge(nonce.copy()) == PollAnswer.challenge(other_nonce^))
    assert_false(PollAnswer.pending() == PollAnswer.denied(denied))
    assert_false(PollAnswer.denied(denied) == PollAnswer.denied(other))
    var issued = Issued(String("web-1"), String("cert"), String("bundle"))
    var changed = Issued(String("web-1"), String("cert"), String("another"))
    assert_true(PollAnswer.issued(issued.copy()) == PollAnswer.issued(issued.copy()))
    assert_false(PollAnswer.issued(issued.copy()) == PollAnswer.issued(changed.copy()))
    assert_true(RenewAnswer.issued(issued.copy()) == RenewAnswer.issued(issued.copy()))
    assert_false(RenewAnswer.issued(issued.copy()) == RenewAnswer.issued(changed.copy()))
    assert_false(RenewAnswer.issued(issued.copy()) == RenewAnswer.refused(denied))
    assert_true(RenewAnswer.refused(denied) == RenewAnswer.refused(denied))
    assert_false(RenewAnswer.refused(denied) == RenewAnswer.refused(other))
    var signature: List[UInt8] = [9]
    assert_true(Poll(id, nonce.copy(), signature.copy()) == Poll(id, nonce.copy(), signature.copy()))
    assert_false(Poll(id, nonce.copy(), signature.copy()) == Poll(id, nonce.copy(), List[UInt8]()))
    var home = HostId.new(String("web-1")).value()
    assert_true(RenewRequest(home, nonce.copy()) == RenewRequest(home, nonce.copy()))
    assert_false(RenewRequest(home, nonce.copy()) == RenewRequest(home, signature.copy()))


# Proves a transport error writes its text and nothing else. Catches a prefix or a quote added to what the coordinator's
# transport said.
def test_a_transport_error_is_its_text() raises:
    var error = TransportError(String("connection refused"))
    assert_equal(String(error), "connection refused")
    assert_true(error == TransportError(String("connection refused")))
    assert_false(error == TransportError(String("timed out")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
