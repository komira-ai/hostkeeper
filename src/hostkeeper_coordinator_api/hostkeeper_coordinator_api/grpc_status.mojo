# =============================================================================
# grpc_status.mojo -- a gRPC status: its code and its message.
# =============================================================================
#
# What the Rust `tonic::Status` is to crates/hostkeeper-coordinator/src/grpc: a code and a message, which every handler of the
# agent and the operator services raises and `route` writes as the `grpc-status` and `grpc-message` trailers (komira's
# `GrpcResponse` carries both; the percent encoding of the message is komira's). The numbers are those of the gRPC spec, the
# same as komira's `GRPC_STATUS_*`.
#
# Not here (the dispatch module's): the conversion to komira's `GrpcResponse` and from a refusal enum number.
# =============================================================================

comptime GRPC_OK: UInt8 = 0
comptime GRPC_CANCELLED: UInt8 = 1
comptime GRPC_UNKNOWN: UInt8 = 2
comptime GRPC_INVALID_ARGUMENT: UInt8 = 3
comptime GRPC_DEADLINE_EXCEEDED: UInt8 = 4
comptime GRPC_NOT_FOUND: UInt8 = 5
comptime GRPC_ALREADY_EXISTS: UInt8 = 6
comptime GRPC_PERMISSION_DENIED: UInt8 = 7
comptime GRPC_RESOURCE_EXHAUSTED: UInt8 = 8
comptime GRPC_FAILED_PRECONDITION: UInt8 = 9
comptime GRPC_ABORTED: UInt8 = 10
comptime GRPC_OUT_OF_RANGE: UInt8 = 11
comptime GRPC_UNIMPLEMENTED: UInt8 = 12
comptime GRPC_INTERNAL: UInt8 = 13
comptime GRPC_UNAVAILABLE: UInt8 = 14
comptime GRPC_DATA_LOSS: UInt8 = 15
comptime GRPC_UNAUTHENTICATED: UInt8 = 16


struct GrpcStatus(Copyable, Equatable, Movable, Writable):
    """A gRPC status: the code, and the message the caller reads (empty for none). Raised by a handler that refuses."""

    var code: UInt8
    var message: String

    def __init__(out self, code: UInt8, message: String = ""):
        self.code = code
        self.message = message.copy()

    @staticmethod
    def ok() -> Self:
        """The status of a call that succeeded."""
        return Self(GRPC_OK)

    def is_ok(self) -> Bool:
        return self.code == GRPC_OK

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code and self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("grpc-status ", self.code)
        if self.message != "":
            writer.write(": ", self.message)


struct GrpcAnswer(Copyable, Movable):
    """What a gRPC method of this package answers: a status and, for a status that is OK, the encoded protobuf message."""

    var status: GrpcStatus
    var body: List[UInt8]

    def __init__(out self, var status: GrpcStatus, var body: List[UInt8] = List[UInt8]()):
        self.status = status^
        self.body = body^

    @staticmethod
    def of(var body: List[UInt8]) -> Self:
        """The answer of a call that succeeded with the message `body`."""
        return Self(GrpcStatus.ok(), body^)

    @staticmethod
    def refused(var status: GrpcStatus) -> Self:
        """The answer of a call that failed with `status`: no message."""
        return Self(status^)
