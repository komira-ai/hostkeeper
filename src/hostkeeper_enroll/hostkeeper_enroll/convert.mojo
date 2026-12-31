# =============================================================================
# convert.mojo -- the port's plain types and the messages of
# `hostkeeper.agent.v1`, both ways.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/grpc/convert.rs. An answer the port
# cannot represent is a `TransportError` that names what was wrong: a request id
# that is not 64 lower-case hex digits, an enum value this daemon does not know
# (or the UNSPECIFIED of an answer that has to say where a request stands), a
# reason that is not a token. None is replaced by a default.
#
# What the proto says and the port needs:
#
# - `Enroll` carries a Mac's nonce as `mac_nonce`, empty when there is none. It
#   answers PENDING or DUPLICATE_CLAIM (pending, with an alert for the operator),
#   or UNSPECIFIED for a request that waits for no one any more (approved, by an
#   operator or by the nonce just posted, issued or denied), which is
#   `EnrollState.DECIDED`. Approval and denial reach the daemon in `Poll`; a
#   refusal of `Enroll` is a gRPC status.
# - `Poll` answers UNSPECIFIED with a nonce (the challenge), PENDING, ISSUED or
#   DENIED. The message has no reason, so a denied poll carries the reason
#   `denied`, the state's own name.
# - `Renew` answers the certificate; a refusal is a gRPC status whose message is
#   one reason token, which is the `Reason` of the refusal. Any other status is a
#   transport error. The certificate comes as DER and is handed on as PEM; the
#   host id is the one the request named.
#
# Where the port differs: komira gives a gRPC status as a code and a message, not
# as a value, so the status of a `Renew` is read by `renew_answer_status` and the
# certificate of one that succeeded by `renew_answer_ok`; the status code is named
# as tonic's `Code` names it in its `Debug` text (`code_name`); PEM is written by
# komira's `pem_encode`, whose refusal text is komira's.
# =============================================================================

from encoding import pem_encode
from hostkeeper_config.debug_text import debug_str
from hostkeeper_proto.agent import (
    Claims as PbClaims,
    EnrollRequest as PbEnrollRequest,
    EnrollResponse,
    PollRequest,
    PollResponse,
    RenewRequest as PbRenewRequest,
    RenewResponse,
)

from hostkeeper_enroll.wire import (
    EnrollAnswer,
    EnrollRequest,
    EnrollState,
    HostId,
    Issued,
    Poll,
    PollAnswer,
    Reason,
    RenewAnswer,
    RenewRequest,
    RequestId,
    TransportError,
)

comptime DENIED = "denied"
"""The reason of a denied poll: the name of `POLL_STATE_DENIED` without its prefix."""

comptime CERTIFICATE = "CERTIFICATE"
"""The type label of a PEM certificate."""

comptime SHOWN = 64
"""The most characters of a coordinator's text that an error repeats."""


def quoted(text: String) -> String:
    """`text` as a quoted, escaped literal of at most `SHOWN` characters, for an error message."""
    var shown = String()
    var count = 0
    for c in text.codepoints():
        if count == SHOWN:
            break
        shown += chr(Int(c.to_u32()))
        count += 1
    return debug_str(shown)


def unknown(call: String, field: String, value: Int) -> TransportError:
    """The error for an enum value `value` of `field` in an answer to `call` that has no meaning here."""
    return TransportError(
        call + " answered " + field + " " + String(value) + ", which this daemon does not know"
    )


def code_name(code: Int) -> String:
    """The name of the gRPC status code `code` as tonic's `Code` writes it in `Debug`; a number that is no code is
    `Unknown`, as tonic reads it."""
    if code == 0:
        return String("Ok")
    if code == 1:
        return String("Cancelled")
    if code == 3:
        return String("InvalidArgument")
    if code == 4:
        return String("DeadlineExceeded")
    if code == 5:
        return String("NotFound")
    if code == 6:
        return String("AlreadyExists")
    if code == 7:
        return String("PermissionDenied")
    if code == 8:
        return String("ResourceExhausted")
    if code == 9:
        return String("FailedPrecondition")
    if code == 10:
        return String("Aborted")
    if code == 11:
        return String("OutOfRange")
    if code == 12:
        return String("Unimplemented")
    if code == 13:
        return String("Internal")
    if code == 14:
        return String("Unavailable")
    if code == 15:
        return String("DataLoss")
    if code == 16:
        return String("Unauthenticated")
    return String("Unknown")


def status_error(call: String, code: Int, message: String) -> TransportError:
    """The error for a gRPC status (`code`, `message`) that answered `call`."""
    return TransportError(
        call + " was answered with the status " + code_name(code) + ": " + quoted(message)
    )


def reason(call: String, token: String) raises TransportError -> Reason:
    """`token` as a `Reason`, or the error that says it is not one."""
    var made = Reason.new(token)
    if not made:
        raise TransportError(call + " answered the reason " + quoted(token) + ", which is not a reason token")
    return made.value()


def pem(label: String, der: Span[UInt8, _]) raises TransportError -> String:
    """`der` as a PEM document of the type `label` (`CERTIFICATE`)."""
    try:
        return pem_encode(label, der)
    except e:
        raise TransportError("cannot write a " + debug_str(label) + " as PEM: " + String(e))


def _or_empty(value: Optional[String]) -> String:
    if value:
        return value.value()
    return String()


def enroll_request(request: EnrollRequest) -> PbEnrollRequest:
    """The `Enroll` message of `request`: absent claims, an absent `renewal_of` and an absent nonce are empty, the claims
    message is always there, and `host_key_fingerprints` is empty."""
    var claims = PbClaims(
        _or_empty(request.claims.machine_id),
        _or_empty(request.claims.product_serial),
        _or_empty(request.claims.product_uuid),
        request.claims.network_addresses.copy(),
        _or_empty(request.claims.mac_serial),
        _or_empty(request.claims.platform_uuid),
        _or_empty(request.claims.bmc_mac),
    )
    var renewal_of = String()
    if request.renewal_of:
        renewal_of = request.renewal_of.value().as_str()
    var nonce = List[UInt8]()
    if request.mac_nonce:
        nonce = request.mac_nonce.value().as_bytes()
    return PbEnrollRequest(
        request.csr_der.copy(),
        Optional[PbClaims](claims^),
        request.image.copy(),
        renewal_of^,
        nonce^,
        List[String](),
    )


def enroll_answer(reply: EnrollResponse) raises TransportError -> EnrollAnswer:
    """The answer to an `Enroll`, or the error that says what the coordinator said that the port cannot represent."""
    var request_id = RequestId.parse(reply.request_id)
    if not request_id:
        raise TransportError(
            "Enroll answered the request id "
            + quoted(reply.request_id)
            + ", which is not 64 lower-case hex digits"
        )
    var state = reply.state.number()
    if state == 1 or state == 2:
        return EnrollAnswer(request_id.value(), EnrollState.pending())
    if state == 0:
        return EnrollAnswer(request_id.value(), EnrollState.decided())
    raise unknown("Enroll", "state", state)


def poll_request(poll: Poll) -> PollRequest:
    """The `Poll` message of `poll`."""
    return PollRequest(poll.request_id.as_str(), poll.nonce.copy(), poll.signature.copy())


def poll_answer(reply: PollResponse) raises TransportError -> PollAnswer:
    """The answer to a `Poll`: a challenge, pending, denied (the reason `denied`) or the certificate as PEM."""
    var state = reply.state.number()
    if state == 0:
        return PollAnswer.challenge(reply.nonce.copy())
    if state == 1:
        return PollAnswer.pending()
    if state == 3:
        return PollAnswer.denied(reason("Poll", String(DENIED)))
    if state == 2:
        var cert_pem = pem(String(CERTIFICATE), Span(reply.certificate_der))
        return PollAnswer.issued(Issued(reply.host_id.copy(), cert_pem^, reply.ca_bundle_pem.copy()))
    raise unknown("Poll", "state", state)


def renew_request(request: RenewRequest) -> PbRenewRequest:
    """The `Renew` message of `request`."""
    return PbRenewRequest(request.csr_der.copy())


def renew_answer_ok(reply: RenewResponse, host_id: HostId) raises TransportError -> RenewAnswer:
    """The answer to a `Renew` of `host_id` that succeeded: the certificate as PEM, with the host id the request named."""
    var cert_pem = pem(String(CERTIFICATE), Span(reply.certificate_der))
    return RenewAnswer.issued(Issued(host_id.as_str(), cert_pem^, reply.ca_bundle_pem.copy()))


def renew_answer_status(code: Int, message: String) raises TransportError -> RenewAnswer:
    """The answer to a `Renew` that a gRPC status (`code`, `message`) answered: the refusal its message names when that
    is one reason token, any other status is a transport error."""
    var made = Reason.new(message)
    if made:
        return RenewAnswer.refused(made.value())
    raise status_error("Renew", code, message)
