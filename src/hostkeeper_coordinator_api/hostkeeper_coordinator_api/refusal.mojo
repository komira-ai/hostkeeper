# =============================================================================
# refusal.mojo -- how a refusal enum of a service answers: a gRPC code and a token.
# =============================================================================
#
# The port of the `Refusal` mapping of crates/hostkeeper-coordinator/src/grpc/refusal.rs: each of the 17 refusal enums of
# `hostkeeper.operator.v1` (and the agent's `CoordinatorRefusal`) maps each of its numbers to one gRPC code and the token
# the gateway writes in `{"code":"<NAME>","reason":"<token>"}`. The 17 tables themselves are in refusals.mojo (their numbers,
# codes and tokens, from docs/gateway.md); this module holds the shape every one answers with, so a handler can raise a
# refusal without importing a table.
#
# A number a table does not hold answers `Refusal.unspecified()`: INTERNAL with the token `unspecified` (the Rust maps a
# value the enum does not know to its zero, which every enum names `unspecified`).
# =============================================================================

from hostkeeper_coordinator_api.grpc_status import GRPC_INTERNAL, GrpcStatus


struct Refusal(Copyable, Equatable, Movable, Writable):
    """What one value of a refusal enum answers: the gRPC code, and the token that names the reason."""

    var code: UInt8
    var token: String

    def __init__(out self, code: UInt8, token: String):
        self.code = code
        self.token = token.copy()

    @staticmethod
    def unspecified() -> Self:
        """The answer for a number no table holds, and for `unspecified` itself."""
        return Self(GRPC_INTERNAL, "unspecified")

    def status(self) -> GrpcStatus:
        """The status a gRPC call answers with: the code, and the token as its message."""
        return GrpcStatus(self.code, self.token)

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code and self.token == other.token

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.token, " (code ", self.code, ")")
