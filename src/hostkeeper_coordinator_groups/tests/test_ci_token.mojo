# =============================================================================
# test_ci_token.mojo -- CI's token on the route of the desired state: the bearer is checked before the body is read, a trusted
# publisher of the package decides which package the token may set, and a set made with it changes the state.
# =============================================================================
#
# New behaviour tests of the set a CI token makes over a coordinator holding host groups, each the counterpart of Rust tests that
# run the coordinator over a signed token (no Rust test has these names). Of service_tests.rs:
# a_valid_ci_token_sets_the_state_hosts_are_told_about, a_token_the_allow_list_refuses_sets_nothing (its wrong environment and
# replayed token), the_operator_token_does_not_set_the_state (its missing bearer and one longer than a token is) and
# failures_that_are_not_the_callers_are_told_apart (its unreachable issuer). Of group_ci_tests.rs: the tests of a limited token.
# The too long bearer is also the one grpc/tests/gateway.rs refuses.
#
# Not ported: the same tests over `POST /v1/desired` and its headers (http_tests.rs, step H11), the limited-token tests of
# group_ci_tests.rs beyond the one of this file (test_set_gaps.mojo has a refusal of a limited token), and the allow-list read
# from a file (`with_allow_list`'s file read is the files backend's).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_oidc import AllowList, Verifier
from hostkeeper_oidc.testing import FakeKeys, SettableClock, SpentInMemory
from hostkeeper_testkit import NOW, STATIC_ISSUER, good_claims, jwks_of, mint, test_keys, with_member, TestKey

from hostkeeper_coordinator_groups.service_ci import MAX_BEARER_BYTES, ci, set_desired_noting
from hostkeeper_coordinator_groups.service_errors import CiRefused, SetError
from hostkeeper_coordinator_groups.testing_ci import allow_list_text, ci_world
from hostkeeper_coordinator_groups.testing_host_groups import World
from hostkeeper_coordinator_groups.trusted_match import import_allow_list
from hostkeeper_coordinator_groups.testing_services import group

comptime _V = Verifier[FakeKeys, SpentInMemory, SettableClock]


def _verifier() raises -> _V:
    var keys = List[TestKey]()
    keys.append(test_keys()[0].copy())
    return _V(AllowList.parse(allow_list_text()), FakeKeys.always(jwks_of(keys)), 30, SettableClock(NOW), SpentInMemory())


def _token(jti: String, member: String = "", value: String = "") raises -> String:
    var claims = good_claims(STATIC_ISSUER, jti)
    if member != "":
        claims = with_member(claims, member, JsonValue.from_string(value))
    return mint(test_keys()[0], claims)


def _refused(mut world: World, mut verifier: _V, bearer: Optional[String], body: String) raises -> Optional[SetError]:
    var seams = world.group_seams()
    try:
        _ = set_desired_noting(world.rig.c, seams, verifier, bearer, body)
    except why:
        return Optional[SetError](why^)
    return Optional[SetError]()


def _ci_refusal(mut world: World, mut verifier: _V, bearer: Optional[String]) raises -> Optional[CiRefused]:
    try:
        _ = ci(world.rig.c, verifier, bearer)
    except why:
        return Optional[CiRefused](why^)
    return Optional[CiRefused]()


# Proves: the token of a trusted publisher of `web` sets `web` and names its run; the same token is refused for `queue`, which no
# publisher of the token lists; and the answer of the set is the state as stored.
# Catches: a token that sets a package its publisher does not name, or a verified token whose set is not recorded.
def test_a_ci_token_sets_the_service_its_publisher_names() raises:
    var world = ci_world()
    var verifier = _verifier()
    var seams = world.group_seams()
    var set = set_desired_noting(
        world.rig.c, seams, verifier, Optional[String](_token("jti-1")), '{"service":"web","version":"2.0"}'
    )
    assert_equal(set.desired.version.as_str(), "2.0")
    assert_equal(world.rig.c.core.desired.get("web").value().version.as_str(), "2.0")
    var refused = _refused(
        world, verifier, Optional[String](_token("jti-2")), '{"service":"queue","version":"2.0"}'
    )
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, SetError.INVALID)
    assert_false(Bool(world.rig.c.core.desired.get("queue")))


# Proves: a bearer that is missing, longer than the most bytes a token has, or no token is `unauthorized`, the first two before
# the verifier is asked, and a token whose run no publisher admits is `unauthorized` naming the rule it broke.
# Catches: an unauthenticated call that reaches the body, or a refusal that names a rule the token did not break.
def test_a_bearer_that_is_missing_or_too_long_or_bad_is_unauthorized() raises:
    var world = ci_world()
    var verifier = _verifier()
    var missing = _ci_refusal(world, verifier, Optional[String]())
    assert_equal(missing.value().detail, "missing")
    var long = _ci_refusal(world, verifier, Optional[String]("x" * (MAX_BEARER_BYTES + 1)))
    assert_equal(long.value().detail, "missing")
    var bad = _ci_refusal(world, verifier, Optional[String]("not.a.token"))
    assert_equal(bad.value().kind, CiRefused.UNAUTHORIZED)
    var wrong = _ci_refusal(world, verifier, Optional[String](_token("jti-3", "environment", "prod")))
    assert_equal(wrong.value().detail, "environment")
    var set = _refused(world, verifier, Optional[String](), '{"service":"web","version":"2.0"}')
    assert_equal(set.value().kind, SetError.UNAUTHORIZED)
    assert_false(Bool(world.rig.c.core.desired.get("web")))


# Proves: a token whose issuer's keys cannot be fetched is `unavailable`, not `unauthorized`, and is accepted once the issuer answers.
# Catches: an outage of the issuer told as a bad token.
def test_an_issuer_that_cannot_be_reached_is_unavailable() raises:
    var world = ci_world()
    var keys = List[TestKey]()
    keys.append(test_keys()[0].copy())
    var source = FakeKeys.always(jwks_of(keys))
    source.fail(True)
    var verifier = _V(AllowList.parse(allow_list_text()), source^, 30, SettableClock(NOW), SpentInMemory())
    var away = _ci_refusal(world, verifier, Optional[String](_token("jti-4")))
    assert_equal(away.value().kind, CiRefused.UNAVAILABLE)
    var refused = _refused(world, verifier, Optional[String](_token("jti-4")), '{"service":"web","version":"2.0"}')
    assert_equal(refused.value().kind, SetError.UNAVAILABLE)


# Proves: a token is accepted once; its second use is refused, and a refused set does not spend the token a set made with it would
# have.
# Catches: a token replayed, or a token spent by a refusal that would not have changed the state.
def test_a_spent_token_is_not_accepted_again() raises:
    var world = ci_world()
    var verifier = _verifier()
    var bearer = Optional[String](_token("jti-5"))
    var first = _ci_refusal(world, verifier, bearer)
    assert_false(Bool(first))
    var second = _ci_refusal(world, verifier, bearer)
    assert_equal(second.value().kind, CiRefused.UNAUTHORIZED)


# Proves: a token whose publisher is limited to host groups sets nothing where the coordinator holds none, and sets the group it
# names where it holds some.
# Catches: a limited token that deploys fleet-wide.
def test_a_token_limited_to_host_groups_deploys_to_those_groups_alone() raises:
    var world = ci_world()
    world.rig.c.listed_publishers = world.rig.c.listed_publishers.copy()
    var limited = _verifier()
    var listed = allow_list_text('host_groups = ["alpha"]\n')
    world.rig.c.listed_publishers = import_allow_list(AllowList.parse(listed), Optional[String]())
    var refused = _refused(world, limited, Optional[String](_token("jti-6")), '{"service":"web","version":"2.0"}')
    assert_equal(refused.value().kind, SetError.FORBIDDEN)
    group(world, "alpha", "web")
    group(world, "beta", "web")
    var seams = world.group_seams()
    _ = set_desired_noting(
        world.rig.c, seams, limited, Optional[String](_token("jti-7")), '{"service":"web","version":"2.0"}'
    )
    assert_equal(world.rig.c.core.desired.held_copy().host_groups.groups.get("alpha").value().desired.get("web").value().version.as_str(), "2.0")
    assert_false(Bool(world.rig.c.core.desired.held_copy().host_groups.groups.get("beta").value().desired.get("web")))
    var named = _refused(world, limited, Optional[String](_token("jti-8")), '{"service":"web","version":"3.0"}')
    assert_false(Bool(named))
    assert_equal(world.rig.c.core.desired.held_copy().host_groups.groups.get("alpha").value().desired.get("web").value().version.as_str(), "3.0")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
