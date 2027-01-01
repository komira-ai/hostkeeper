# =============================================================================
# upload_body.mojo -- where the body of an upload comes from: a source of frames the handler pulls.
# =============================================================================
#
# The Rust handlers of xcode_put.rs and xcode_put_range.rs read the request's body as a hyper `Body`: frame after frame, each within
# the patience, a frame that is trailers skipped. Here the body is an `UploadBody`: `next` gives the bytes of the next frame, or
# none at the body's end, and raises `BodyFailed` when the body fails or stalls (the Rust's `Err(_) | timeout`: a 400 `bad_request`).
# `StreamedBody` is the implementation over komira's `RequestBodyReader`, which the streamed server round hands a handler; a
# scripted one (frames, a stall, a broken body) is `testing_put.ScriptedBody`.
#
# Differences from the Rust:
# - the patience of each frame is the server's one idle wait (`RequestBodyReader`'s `idle_ms`), a stall is the reader's own failure;
# - trailers are the transport's: komira's reader gives the bytes of the body alone.
#
# Not here (step H11's): the reader's making from a connection, and `ConnectionWaits`, the hold of an HTTP/2 connection while a body
# streams.
# =============================================================================

from http_server.request_body import RequestBodyReader

comptime FRAME_BYTES: Int = 64 * 1024
"""The most bytes a frame of a streamed body has."""


struct BodyFailed(Copyable, Equatable, Movable, Writable):
    """Why a body could not be read to its end: the client went away, no byte came within the wait, or the framing is broken."""

    var why: String
    """What the reader said."""

    def __init__(out self, why: String):
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return self.why != other.why

    def write_to(self, mut writer: Some[Writer]):
        writer.write("the request body failed: ", self.why)


trait UploadBody(Movable):
    """The body of a request, pulled a frame at a time."""

    def next(mut self) raises BodyFailed -> Optional[List[UInt8]]:
        """The bytes of the next frame (never empty), or none once the body has ended. Raises `BodyFailed` when it fails or stalls."""
        ...


struct StreamedBody(UploadBody, Movable):
    """The body of a request the server hands to a streamed handler (`RequestBodyReader`), in frames of at most `FRAME_BYTES`."""

    var reader: RequestBodyReader
    """Where the bytes come from."""

    def __init__(out self, var reader: RequestBodyReader):
        self.reader = reader^

    def next(mut self) raises BodyFailed -> Optional[List[UInt8]]:
        var buffer = List[UInt8](length=FRAME_BYTES, fill=UInt8(0))
        var got: Int
        try:
            got = self.reader.read(Span(buffer))
        except e:
            raise BodyFailed(String(e))
        if got <= 0:
            return Optional[List[UInt8]]()
        buffer.resize(got, UInt8(0))
        return Optional[List[UInt8]](buffer^)
