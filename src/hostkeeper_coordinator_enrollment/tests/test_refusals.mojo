# =============================================================================
# test_refusals.mojo -- the one mapping from the errors of the enrollment store and the CA to what a caller is told: every refusal
# token they name is a value of CoordinatorRefusal, every failure is an internal error, and every refusal has the gRPC code its proto
# comment names.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/tests/refusals.rs, test by test:
#
#   every_refusal_token_of_the_store_is_a_value_of_coordinator_refusal  -> test_every_refusal_token_of_the_store_is_a_value_of_coordinator_refusal
#   every_refusal_has_the_grpc_code_its_proto_comment_names             -> test_every_refusal_has_the_grpc_code_its_proto_comment_names
#
# What differs from the Rust file, and why:
#
# - The Rust file holds a tonic `Status` (`error.status()`: the code and the message of the answer); the Mojo `RpcError` has the
#   code (`code()`, a gRPC number from CoordinatorCode) and the message (`message()`, the token), which is what a status is made of,
#   and the transport that builds the status is the listener's (H11). So the two Rust assertions on `status()` are the two on
#   `code()` and `message()`.
# - The Rust `rpc_error` is generic over the error type; the Mojo one is a function per source (`refusal_of_enroll` for PostError,
#   `refusal_of_poll` for PollError, `refusal_of_issue` for IssueError, `refusal_of_profile` for ProfileError, `refusal_of_store`
#   for StoreError, `refusal_of_ca` for SignError). The Rust case `IssueError::Sign(..)` has no Mojo variant here: a signing failure
#   of an issue is a SignError of the issue, and its mapping is `refusal_of_ca`.
# - The Rust enum `try_from(n)` over 1..=32 is a loop over the numbers whose proto name is known (`json_name` is the number itself
#   for a value the enum does not have).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_enrollment.errors import (
    CoordinatorCode,
    RpcError,
    refusal_of,
    refusal_of_ca,
    refusal_of_enroll,
    refusal_of_issue,
    refusal_of_poll,
    refusal_of_profile,
    refusal_of_store,
)
from hostkeeper_enrollment.issue import SignError
from hostkeeper_enrollment.profile import CsrDefect, ProfileError
from hostkeeper_enrollment.store_errors import (
    IssueError,
    PollError,
    PostError,
    StoreError as EnrollStoreError,
)
from hostkeeper_proto.agent import CoordinatorRefusal

comptime PREFIX = "COORDINATOR_REFUSAL_"


def _refusal(value: Int) -> RpcError:
    return RpcError.refused(CoordinatorRefusal(value))


def _store_failure() -> EnrollStoreError:
    return EnrollStoreError.io("store/requests/x.pb", "a disk error")


def _is_internal(error: RpcError) -> Bool:
    return error == RpcError.internal()


# Proves: each refusal the store or the CA names becomes the CoordinatorRefusal of its token: the four defects of a CSR and the
# P-256 key check are `bad_csr` and `key_not_p256` (as a post's or a profile's refusal), a renewal the store cannot allow is
# `renewal_not_allowed`, a full queue is `pending_full`, an unknown request is `unknown_request`, a denied host is `denied`, a
# signature or a nonce of a length outside 16 to 64 is `bad_signature`; and everything that is no refusal is `internal`: a store
# that cannot read or write, a request that is not approved when it is issued, a signing failure, and a CA refusal (a validity over
# the cap) that cannot happen for a host certificate, whose validity is fixed.
# Catches: a refusal whose token is no value of CoordinatorRefusal (it would reach a caller as an internal error), a refusal mapped
# to another value, and a failure of the coordinator told to a caller as a refusal.
def test_every_refusal_token_of_the_store_is_a_value_of_coordinator_refusal() raises:
    var defects = List[Int]()
    defects.append(CsrDefect.TOO_LARGE)
    defects.append(CsrDefect.NOT_DER)
    defects.append(CsrDefect.SIGNATURE)
    defects.append(CsrDefect.SUBJECT)
    for i in range(len(defects)):
        assert_equal(
            refusal_of_enroll(
                PostError.of_profile(ProfileError.bad_csr(CsrDefect(defects[i])))
            ),
            _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_CSR),
            String(defects[i]),
        )
        assert_equal(
            refusal_of_profile(ProfileError.bad_csr(CsrDefect(defects[i]))),
            _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_CSR),
            String(defects[i]),
        )
    assert_equal(
        refusal_of_enroll(PostError.of_profile(ProfileError.key_not_p256())),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_KEY_NOT_P256),
    )
    assert_equal(
        refusal_of_profile(ProfileError.key_not_p256()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_KEY_NOT_P256),
    )
    assert_equal(
        refusal_of_enroll(PostError.renewal_not_allowed()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_RENEWAL_NOT_ALLOWED),
    )
    assert_equal(
        refusal_of_enroll(PostError.pending_full()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_PENDING_FULL),
    )
    assert_equal(
        refusal_of_issue(IssueError.unknown_request()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_UNKNOWN_REQUEST),
    )
    assert_equal(
        refusal_of_issue(IssueError.denied()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_DENIED),
    )
    assert_equal(
        refusal_of_poll(PollError.unknown_request()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_UNKNOWN_REQUEST),
    )
    assert_equal(
        refusal_of_poll(PollError.bad_signature()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_SIGNATURE),
    )
    assert_equal(
        refusal_of_poll(PollError.bad_nonce_length(3)),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_SIGNATURE),
    )

    assert_true(_is_internal(refusal_of_enroll(PostError.of_store(_store_failure()))))
    assert_true(_is_internal(refusal_of_issue(IssueError.not_approved("Pending"))))
    assert_true(_is_internal(refusal_of_issue(IssueError.of_store(_store_failure()))))
    assert_true(_is_internal(refusal_of_poll(PollError.of_store(_store_failure()))))
    assert_true(_is_internal(refusal_of_store(_store_failure())))
    assert_true(_is_internal(refusal_of_ca(SignError.empty_validity())))
    assert_true(_is_internal(refusal_of_ca(SignError.signing("the library failed"))))
    # A refusal of the CA that is no refusal of the coordinator's: it cannot happen for a host certificate, whose validity is
    # fixed, so it is a failure.
    assert_true(_is_internal(refusal_of_ca(SignError.validity_over_cap(2, 1))))


# Proves: every one of the nine CoordinatorRefusal values has the gRPC code its proto comment names, and a message that is its name
# in lower case without the prefix; `refusal_of` returns the value for that token (and for the token in upper case) and none for
# `unspecified` or for a token that is no value (`key_mismatch`); a malformed request is `invalid argument` and an internal error
# or an unspecified refusal is `internal`, none of the three with a token; and the table covers every value the enum has.
# Catches: a refusal sent with another gRPC code than its proto comment names, a token that is not the value's name in lower case
# without its prefix, a token sent for an error that is no refusal, and a value added to the enum with no code in the table.
def test_every_refusal_has_the_grpc_code_its_proto_comment_names() raises:
    var values = List[Int]()
    var codes = List[Int]()
    var tokens = List[String]()
    values.append(CoordinatorRefusal.COORDINATOR_REFUSAL_FORBIDDEN)
    codes.append(CoordinatorCode.PERMISSION_DENIED)
    tokens.append("forbidden")
    values.append(CoordinatorRefusal.COORDINATOR_REFUSAL_INVALID_HEARTBEAT)
    codes.append(CoordinatorCode.INVALID_ARGUMENT)
    tokens.append("invalid_heartbeat")
    values.append(CoordinatorRefusal.COORDINATOR_REFUSAL_PENDING_FULL)
    codes.append(CoordinatorCode.RESOURCE_EXHAUSTED)
    tokens.append("pending_full")
    values.append(CoordinatorRefusal.COORDINATOR_REFUSAL_KEY_NOT_P256)
    codes.append(CoordinatorCode.INVALID_ARGUMENT)
    tokens.append("key_not_p256")
    values.append(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_CSR)
    codes.append(CoordinatorCode.INVALID_ARGUMENT)
    tokens.append("bad_csr")
    values.append(CoordinatorRefusal.COORDINATOR_REFUSAL_DENIED)
    codes.append(CoordinatorCode.PERMISSION_DENIED)
    tokens.append("denied")
    values.append(CoordinatorRefusal.COORDINATOR_REFUSAL_UNKNOWN_REQUEST)
    codes.append(CoordinatorCode.NOT_FOUND)
    tokens.append("unknown_request")
    values.append(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_SIGNATURE)
    codes.append(CoordinatorCode.UNAUTHENTICATED)
    tokens.append("bad_signature")
    values.append(CoordinatorRefusal.COORDINATOR_REFUSAL_RENEWAL_NOT_ALLOWED)
    codes.append(CoordinatorCode.FAILED_PRECONDITION)
    tokens.append("renewal_not_allowed")

    # Every value of the enum from 1 on is in the table: a number the enum knows has its proto name, one it does not know reads as
    # its own number.
    var known = List[Int]()
    for n in range(1, 33):
        if CoordinatorRefusal(n).json_name().startswith(PREFIX):
            known.append(n)
    assert_true(known == values, "every value of the enum is in the table")

    for i in range(len(values)):
        var error = _refusal(values[i])
        assert_equal(error.code(), codes[i], tokens[i])
        assert_equal(error.message(), tokens[i])
        assert_equal(
            CoordinatorRefusal(values[i]).json_name(),
            String(PREFIX) + tokens[i].upper(),
        )
        var found = refusal_of(tokens[i])
        assert_true(Bool(found), tokens[i])
        assert_equal(found.value().number(), values[i], tokens[i])
        var shouted = refusal_of(tokens[i].upper())
        assert_true(Bool(shouted), tokens[i].upper())
        assert_equal(shouted.value().number(), values[i], tokens[i].upper())
    assert_false(Bool(refusal_of("unspecified")))
    assert_false(Bool(refusal_of("key_mismatch")))
    assert_false(Bool(refusal_of("")))

    assert_equal(RpcError.malformed().code(), CoordinatorCode.INVALID_ARGUMENT)
    assert_equal(RpcError.internal().code(), CoordinatorCode.INTERNAL)
    assert_equal(
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_UNSPECIFIED).code(),
        CoordinatorCode.INTERNAL,
    )
    assert_equal(RpcError.malformed().message(), "")
    assert_equal(RpcError.internal().message(), "")
    assert_true(RpcError.malformed() != RpcError.internal())
    assert_true(
        RpcError.malformed()
        != _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_CSR)
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
