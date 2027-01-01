# =============================================================================
# grpc_reply.mojo -- a gRPC answer as the dispatch seam writes it, and read back.
# =============================================================================
#
# The framing of crates/hostkeeper-coordinator/src/grpc/gateway.rs (`frame`, `unframe`, `reply`) over komira's gRPC runtime. The
# typed handlers of this package answer a `GrpcAnswer` (a status and, for an OK one, the encoded message); komira's `GrpcResponse` is
# what a gRPC dispatch returns and carries the status in one place (`grpc_status`, `grpc_message`), so the Rust rule "the status is
# read from the trailers, then from the headers" has no Mojo form.
#
#   frame(message)          one uncompressed gRPC message: a zero flag byte, the length as four big-endian bytes, the message
#   unframe(body)           the message of a body that is exactly one such frame; INTERNAL with no message for anything else (fewer than
#                           five bytes, a set compression flag, a length that is not the bytes that follow)
#   grpc_response(answer)   HTTP 200, `application/grpc+proto`, the status in the trailer; an OK answer's body is its message framed, a
#                           refusal's body is empty and its message is percent-encoded (komira's `grpc_percent_encode_message`)
#   answer_of(response)     the answer a response carries: a status that is not OK is the answer, whatever the body holds, with its message
#                           percent-decoded; an OK response is its one message. An OK response whose body is not exactly one frame raises
#                           INTERNAL with no message.
# =============================================================================

from connect import GRPC_CONTENT_TYPE_PROTO, grpc_encode_unary, grpc_percent_decode_message, grpc_percent_encode_message
from http_core.transport.grpc_emit import GrpcResponse

from hostkeeper_coordinator_api.grpc_status import GRPC_INTERNAL, GrpcAnswer, GrpcStatus

comptime _HEADER_BYTES: Int = 5
"""A frame's header: the compression flag and the four-byte length."""


def frame(message: Span[UInt8, _]) -> List[UInt8]:
    """`message` as one uncompressed gRPC message."""
    return grpc_encode_unary(message)


def unframe(body: Span[UInt8, _]) raises GrpcStatus -> List[UInt8]:
    """The message of `body`, which must be exactly one uncompressed gRPC message; INTERNAL with no message when it is not."""
    if len(body) < _HEADER_BYTES or body[0] != 0:
        raise GrpcStatus(GRPC_INTERNAL, "")
    var length = (Int(body[1]) << 24) | (Int(body[2]) << 16) | (Int(body[3]) << 8) | Int(body[4])
    if length != len(body) - _HEADER_BYTES:
        raise GrpcStatus(GRPC_INTERNAL, "")
    var message = List[UInt8](capacity=length)
    for i in range(length):
        message.append(body[_HEADER_BYTES + i])
    return message^


def grpc_response(var answer: GrpcAnswer) -> GrpcResponse:
    """The response a gRPC dispatch returns for `answer`: HTTP 200 with the status in the trailer."""
    var body = List[UInt8]()
    var message = String()
    if answer.status.is_ok():
        body = grpc_encode_unary(Span(answer.body))
    else:
        message = grpc_percent_encode_message(answer.status.message)
    return GrpcResponse(body^, UInt16(200), answer.status.code, message^, String(GRPC_CONTENT_TYPE_PROTO), True)


def answer_of(response: GrpcResponse) raises GrpcStatus -> GrpcAnswer:
    """The answer `response` carries: its refusal, or its one message; INTERNAL with no message when an OK response holds no whole message."""
    if response.grpc_status != 0:
        var message = response.grpc_message.copy()
        try:
            message = grpc_percent_decode_message(response.grpc_message)
        except:
            pass
        return GrpcAnswer.refused(GrpcStatus(response.grpc_status, message^))
    return GrpcAnswer.of(unframe(Span(response.body)))
