# =============================================================================
# test_service_errors.mojo -- the refusals of a set of the desired state (`SetError`) and of a CI token (`CiRefused`): the closed
# token each tells the caller and the text each is logged and answered with.
# =============================================================================
#
# The behaviour of crates/hostkeeper-coordinator/src/service_errors.rs, which has no test file of its own in the Rust: its
# `reason` and `Display` are exercised there by the tests of the routes that answer them (step H11 ports those).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.errors import DesiredError
from hostkeeper_coordinator_store.write_record import WriteError

from hostkeeper_coordinator_groups.service_errors import CiRefused, SetError


def _text(refused: SetError) -> String:
    return String(refused)


# Proves: every refusal of the version, of the release and of the host group has the token it answers and the text it is logged
# with, and every other refusal (the token, the store) has no token.
# Catches: a refusal told with another token, which CI would read as another fault.
def test_every_refusal_of_a_set_has_its_token_and_its_text() raises:
    var kinds = List[Int]()
    var tokens = List[String]()
    var texts = List[String]()
    kinds.append(SetError.BELOW_MIN_VERSION)
    tokens.append("below_min_version")
    texts.append("below_min_version: the version is below the service's min_version")
    kinds.append(SetError.UNPARSEABLE_VERSION)
    tokens.append("unparseable_version")
    texts.append("unparseable_version: the service's version scheme cannot read the version")
    kinds.append(SetError.BAD_VERSION)
    tokens.append("bad_version")
    texts.append("bad_version: the version is marked bad")
    kinds.append(SetError.DIGEST_CONFLICT)
    tokens.append("digest_conflict")
    texts.append("digest_conflict: the version was set before with another package digest")
    kinds.append(SetError.RELEASE_EXISTS)
    tokens.append("release_exists")
    texts.append("release_exists: the version was set before as another release")
    kinds.append(SetError.REPOSITORY_UNKNOWN)
    tokens.append("repository_unknown")
    texts.append("repository_unknown: a repository entry names a repository the registry lacks")
    kinds.append(SetError.NOT_IN_HOST_GROUP)
    tokens.append("not_in_host_group")
    texts.append("not_in_host_group: no such group lists the package")
    kinds.append(SetError.AMBIGUOUS_HOST_GROUP)
    tokens.append("ambiguous_host_group")
    texts.append("ambiguous_host_group: more than one group lists the package")
    kinds.append(SetError.LIMITS_IN_HOST_GROUP)
    tokens.append("limits_in_host_group")
    texts.append("limits_in_host_group: the limits are the group's policy")
    for i in range(len(kinds)):
        var refused = SetError(kinds[i])
        assert_equal(refused.reason().value(), tokens[i])
        assert_equal(_text(refused), texts[i])
    var untold = List[SetError]()
    untold.append(SetError(SetError.FORBIDDEN))
    untold.append(SetError(SetError.UNAVAILABLE))
    untold.append(SetError.unauthorized("missing"))
    for i in range(len(untold)):
        assert_false(Bool(untold[i].reason()))
    assert_equal(_text(untold[0]), "the token may not set this service")
    assert_equal(_text(untold[1]), "the issuer's keys are unavailable")
    assert_equal(_text(untold[2]), "unauthorized: missing")


# Proves: a refusal of the desired state carries its own token and text; a generation conflict and a store that keeps no record
# are refusals of the desired state, and a store that fails is the store's, with no token.
# Catches: a conflict of generations answered as a failed write.
def test_a_write_refusal_is_told_as_the_desired_state_or_the_store() raises:
    var conflict = SetError.of_write(WriteError.conflict(5, 1))
    assert_equal(conflict.kind, SetError.INVALID)
    assert_equal(conflict.desired.value().kind, DesiredError.GENERATION_CONFLICT)
    var unrecorded = SetError.of_write(WriteError.unrecorded())
    assert_equal(unrecorded.desired.value().kind, DesiredError.UNRECORDED)
    assert_equal(_text(unrecorded), String(DesiredError.unrecorded()))
    var invalid = SetError.invalid(DesiredError.index_invalid("why"))
    assert_equal(invalid.reason().value(), "index_invalid")
    assert_equal(_text(invalid), String(DesiredError.index_invalid("why")))


# Proves: a CI token that was not accepted is `unauthorized` with the verifier's reason, or `unavailable` when the issuer's keys
# could not be fetched, and becomes the same refusal of a set.
# Catches: an outage of the issuer answered as a bad token, which would have CI give up instead of retry.
def test_a_refused_ci_token_becomes_the_refusal_of_its_set() raises:
    var bad = CiRefused(CiRefused.UNAUTHORIZED, "expired")
    var away = CiRefused(CiRefused.UNAVAILABLE)
    assert_equal(String(bad), "unauthorized: expired")
    assert_equal(String(away), "the issuer's keys are unavailable")
    assert_true(bad == CiRefused(CiRefused.UNAUTHORIZED, "expired"))
    assert_true(bad != away)
    var set_bad = bad.into_set_error()
    assert_equal(set_bad.kind, SetError.UNAUTHORIZED)
    assert_equal(_text(set_bad), "unauthorized: expired")
    assert_equal(away.into_set_error().kind, SetError.UNAVAILABLE)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
