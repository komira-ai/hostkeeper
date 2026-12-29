# =============================================================================
# errors.mojo -- the one place an error of the enrollment store or the CA becomes what a caller is told.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/refusal.rs. An error of the store or the CA is a refusal when
# its token (`token()`) names a value of `CoordinatorRefusal`; every other failure (a store that cannot be read or
# written, signing, a refusal of the CA that cannot happen for a host certificate) is `RpcError.internal()`, logged here
# and told to no one. A refusal is a gRPC status whose message is exactly the token: the value's name without
# `COORDINATOR_REFUSAL_`, in lower case, with the status code the proto's comment on the value names (`RpcError.code`).
#
# Differences from the Rust:
#   * The Rust `rpc_error` is generic over a `Token` trait that five error enums implement; Mojo gets one function per
#     source (`refusal_of_enroll` for `PostError`, `refusal_of_poll`, `refusal_of_issue`, `refusal_of_profile`,
#     `refusal_of_store`, `refusal_of_ca`), each looking at the kind of its error: the same table. `IssueError.Sign` (the
#     CA failed inside an issue) is an internal error like the CA's own, so `refusal_of_issue` maps it to `internal`.
#   * `RpcError` is a struct with a `kind` and a `refusal` (Rust: an enum holding a `CoordinatorRefusal`). The tonic
#     `Status` is the listener's (step H11): `code()` is the gRPC code number (`CoordinatorCode`) and `message()` the
#     token, which is what a status is made of. Rust's `RpcError` has no `Display`; `write_to` here is the text a test
#     failure prints.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_enrollment.issue import SignError
from hostkeeper_enrollment.profile import ProfileError
from hostkeeper_enrollment.store_errors import (
    IssueError,
    PollError,
    PostError,
    StoreError as EnrollStoreError,
)
from hostkeeper_proto.agent import CoordinatorRefusal

comptime _PREFIX = "COORDINATOR_REFUSAL_"
"""The prefix of every value's name."""


struct CoordinatorCode:
    """The gRPC status codes the coordinator answers with, by their number (`tonic::Code`)."""

    comptime INVALID_ARGUMENT: Int = 3
    comptime NOT_FOUND: Int = 5
    comptime PERMISSION_DENIED: Int = 7
    comptime RESOURCE_EXHAUSTED: Int = 8
    comptime FAILED_PRECONDITION: Int = 9
    comptime INTERNAL: Int = 13
    comptime UNAUTHENTICATED: Int = 16


struct RpcError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a call of `Enroll`, `Poll` or `Renew` was not answered."""

    comptime REFUSED: UInt8 = 0
    """Refused: the caller is told the token (`refusal`)."""
    comptime MALFORMED: UInt8 = 1
    """The request is not a message of the method: larger than the limit or not protobuf. `INVALID_ARGUMENT`, no token."""
    comptime INTERNAL: UInt8 = 2
    """The coordinator failed (a store, signing, random bytes); the cause was logged. `INTERNAL`, no token."""

    var kind: UInt8
    var refusal: CoordinatorRefusal
    """The refusal, for `REFUSED`; unspecified for the others."""

    def __init__(out self, kind: UInt8, refusal: CoordinatorRefusal):
        self.kind = kind
        self.refusal = refusal

    @staticmethod
    def refused(refusal: CoordinatorRefusal) -> Self:
        """Refused with `refusal`."""
        return Self(Self.REFUSED, refusal)

    @staticmethod
    def malformed() -> Self:
        """The request is no message of the method."""
        return Self(Self.MALFORMED, CoordinatorRefusal(CoordinatorRefusal.COORDINATOR_REFUSAL_UNSPECIFIED))

    @staticmethod
    def internal() -> Self:
        """The coordinator failed."""
        return Self(Self.INTERNAL, CoordinatorRefusal(CoordinatorRefusal.COORDINATOR_REFUSAL_UNSPECIFIED))

    def message(self) -> String:
        """The token a caller is told: the refusal's name without its prefix, in lower case; empty for an error that is
        no refusal."""
        if self.kind != Self.REFUSED:
            return String()
        var name = self.refusal.json_name()
        var bytes = name.as_bytes()
        if name.startswith(_PREFIX):
            var rest = String(name[byte = _PREFIX.byte_length() : len(bytes)])
            return rest.lower()
        return name.lower()

    def code(self) -> Int:
        """The gRPC status code: the one the proto's comment on the refusal names."""
        if self.kind == Self.MALFORMED:
            return CoordinatorCode.INVALID_ARGUMENT
        if self.kind == Self.INTERNAL:
            return CoordinatorCode.INTERNAL
        var n = self.refusal.number()
        if (
            n == CoordinatorRefusal.COORDINATOR_REFUSAL_FORBIDDEN
            or n == CoordinatorRefusal.COORDINATOR_REFUSAL_DENIED
        ):
            return CoordinatorCode.PERMISSION_DENIED
        if (
            n == CoordinatorRefusal.COORDINATOR_REFUSAL_INVALID_HEARTBEAT
            or n == CoordinatorRefusal.COORDINATOR_REFUSAL_KEY_NOT_P256
            or n == CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_CSR
        ):
            return CoordinatorCode.INVALID_ARGUMENT
        if n == CoordinatorRefusal.COORDINATOR_REFUSAL_PENDING_FULL:
            return CoordinatorCode.RESOURCE_EXHAUSTED
        if n == CoordinatorRefusal.COORDINATOR_REFUSAL_UNKNOWN_REQUEST:
            return CoordinatorCode.NOT_FOUND
        if n == CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_SIGNATURE:
            return CoordinatorCode.UNAUTHENTICATED
        if n == CoordinatorRefusal.COORDINATOR_REFUSAL_RENEWAL_NOT_ALLOWED:
            return CoordinatorCode.FAILED_PRECONDITION
        return CoordinatorCode.INTERNAL

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        return self.kind != Self.REFUSED or self.refusal == other.refusal

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.REFUSED:
            writer.write("refused: ", self.message())
        elif self.kind == Self.MALFORMED:
            writer.write("malformed")
        else:
            writer.write("internal")


def refusal_of(token: String) -> Optional[CoordinatorRefusal]:
    """The refusal whose token is `token` (in any case), if a value of `CoordinatorRefusal` has it; `unspecified` is
    none."""
    var found = CoordinatorRefusal.from_json_name(String(_PREFIX) + token.upper())
    if found.number() == CoordinatorRefusal.COORDINATOR_REFUSAL_UNSPECIFIED:
        return Optional[CoordinatorRefusal]()
    return Optional[CoordinatorRefusal](found)


def _refused_or_internal(token: Optional[String], text: String) -> RpcError:
    """What a caller is told of an error whose refusal token is `token` and whose text is `text`: the refusal it names, or
    for one that names none (or a token that is no refusal of the coordinator's) an internal error, logged."""
    if token:
        var found = refusal_of(token.value())
        if found:
            return RpcError.refused(found.value())
    error["an enrollment call failed", "hostkeeper_coordinator_enrollment.errors"](Field("error", ArgStr(text)))
    return RpcError.internal()


def refusal_of_enroll(e: PostError) -> RpcError:
    """What a caller is told of a failed post: `bad_csr` and `key_not_p256` (the profile's), `renewal_not_allowed` and
    `pending_full`; a store failure is internal."""
    if e.kind == PostError.PROFILE and e.profile:
        return _refused_or_internal(Optional[String](e.profile.value().token()), String(e))
    if e.kind == PostError.RENEWAL_NOT_ALLOWED:
        return _refused_or_internal(Optional[String](String("renewal_not_allowed")), String(e))
    if e.kind == PostError.PENDING_FULL:
        return _refused_or_internal(Optional[String](String("pending_full")), String(e))
    return _refused_or_internal(Optional[String](), String(e))


def refusal_of_issue(e: IssueError) -> RpcError:
    """What a caller is told of a failed issue: `unknown_request` and `denied`; a request not approved, a failed signature
    and a store failure are internal (a poll answers the first itself)."""
    if e.kind == IssueError.UNKNOWN_REQUEST:
        return _refused_or_internal(Optional[String](String("unknown_request")), String(e))
    if e.kind == IssueError.DENIED:
        return _refused_or_internal(Optional[String](String("denied")), String(e))
    return _refused_or_internal(Optional[String](), String(e))


def refusal_of_poll(e: PollError) -> RpcError:
    """What a caller is told of a refused poll: `unknown_request`, and `bad_signature` for a signature that does not verify
    and a nonce of a length outside 16 to 64; a store failure is internal."""
    if e.kind == PollError.UNKNOWN_REQUEST:
        return _refused_or_internal(Optional[String](String("unknown_request")), String(e))
    if e.kind == PollError.BAD_SIGNATURE or e.kind == PollError.BAD_NONCE_LENGTH:
        return _refused_or_internal(Optional[String](String("bad_signature")), String(e))
    return _refused_or_internal(Optional[String](), String(e))


def refusal_of_profile(e: ProfileError) -> RpcError:
    """What a caller is told of a CSR the profile refuses: `bad_csr` or `key_not_p256`."""
    return _refused_or_internal(Optional[String](e.token()), String(e))


def refusal_of_store(e: EnrollStoreError) -> RpcError:
    """What a caller is told of a store failure: an internal error, logged."""
    return _refused_or_internal(Optional[String](), String(e))


def refusal_of_ca(e: SignError) -> RpcError:
    """What a caller is told of a CA that did not sign: an internal error, logged. The CA's one refusal
    (`validity_over_cap`) is no refusal of the coordinator's: the validity of a host certificate is fixed."""
    return _refused_or_internal(e.token(), String(e))
