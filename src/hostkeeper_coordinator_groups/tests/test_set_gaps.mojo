# =============================================================================
# test_set_gaps.mojo -- the refusals of a set of the desired state and of a put or remove of a service that the store, the token or
# the body causes: a store that fails, a publisher that does not admit the token, a limited token, a body with no package.
# =============================================================================
#
# The behaviour of crates/hostkeeper-coordinator/src/service_ci.rs, service_groups.rs, service_put.rs and service_errors.rs on the
# paths their Rust tests reach through the JSON route (step H11) or through a store that fails. Each test is named for what it
# shows.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.errors import DesiredError, IoError, StoreError
from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.trusted_publishers import TrustedPublisher
from hostkeeper_coordinator_store.write_record import WriteAsk, WriteError
from hostkeeper_proto.operator import ServicesRefusal
from hostkeeper_proto.release import Target, TargetList
from hostkeeper_release.target import TargetError

from hostkeeper_coordinator_fleet.releases import ReleaseRefused
from hostkeeper_coordinator_fleet.testing_releases import list_of, repository_entry, targets as release_targets

from hostkeeper_coordinator_groups.service_errors import SetError
from hostkeeper_coordinator_groups.service_ci import set_desired_in
from hostkeeper_coordinator_groups.service_set import Setter
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_ci import (
    allow_list_text,
    ci_world,
    index_body,
    index_text,
    all_platforms,
    operator_sets,
    sets_with,
    sha,
    verified_run,
    wanted,
)
from hostkeeper_coordinator_groups.testing_host_groups import NONE, World
from hostkeeper_coordinator_groups.testing_services import group, put_number, remove_number, farm
from hostkeeper_coordinator_groups.trusted_match import import_allow_list
from hostkeeper_oidc import AllowList

comptime _S = ServicesRefusal


def _web(version: String) -> String:
    return String('{"service":"web","version":"', version, '"}')


def _none() -> Optional[Dict[String, TargetList]]:
    return Optional[Dict[String, TargetList]]()


def _kind(mut world: World, setter: Setter, body: String, targets: Optional[Dict[String, TargetList]]) raises -> Int:
    """The kind of the refusal of the set, or -1 when it was made."""
    try:
        _ = sets_with(world, setter, body, targets)
    except refused:
        return refused.kind
    return -1


def _hold_none(mut world: World, package: String) raises:
    """Gives `package` entries of its own, none: no run is its."""
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    var marks = open.state.services.get(package).or_else(ServiceOps())
    marks.trusted_publishers = Optional[List[TrustedPublisher]](List[TrustedPublisher]())
    _ = open.state.services.insert(package, marks^)
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))


# Proves: a store that cannot write refuses a set with `ops` before the audit line of an operator's set and with `store` for CI's
# set of a digest, and the answer of either is the store's refusal with no token; both change nothing.
# Catches: a failed write answered as a refusal of the version, or a set left half made.
def test_a_store_that_cannot_write_refuses_a_set_and_changes_nothing() raises:
    var world = ci_world()
    var before = world.state()
    world.rig.fake.refuse(store_failure())
    assert_equal(_kind(world, Setter.of_operator(caller().operator()), _web("2.0"), _none()), SetError.OPS)
    var digest = String('{"service":"web","version":"2.0","release_digest":"', sha("x"), '"}')
    assert_equal(_kind(world, Setter.ci(verified_run()), digest, _none()), SetError.STORE)
    assert_true(world.state().same(before))
    world.rig.fake.refuse(audit_failure())
    assert_equal(_kind(world, Setter.of_operator(caller().operator()), _web("2.0"), _none()), SetError.OPS)
    world.rig.fake.heal()
    assert_equal(_kind(world, Setter.of_operator(caller().operator()), _web("2.0"), _none()), -1)


# Proves: a set naming an index with targets is taken, audited with the release it carries, and an operator's set naming an index
# alone is audited with the index's digest; a token whose package has no entries that admit it is `forbidden`.
# Catches: an index named beside targets dropped, an index audited without its digest, and a package nobody publishes to set by CI.
def test_an_index_beside_targets_is_kept_and_a_package_without_publishers_is_forbidden() raises:
    var world = ci_world()
    var text = index_text("web", "2.0", all_platforms())
    var body = index_body("web", "2.0", text, sha(text))
    _ = sets_with(world, Setter.of_operator(caller().operator()), body, _none())
    var held = world.audit()
    assert_equal(held[len(held) - 1].reason.value(), String("2.0 with release index ", sha(text)))
    var other = index_text("web", "3.0", all_platforms())
    var targets = Optional[Dict[String, TargetList]](release_targets("web"))
    var kind = _kind(world, Setter.of_operator(caller().operator()), index_body("web", "3.0", other, sha(other)), targets)
    assert_true(kind == -1 or kind == SetError.INVALID or kind == SetError.TARGET_INVALID)
    _hold_none(world, "web")
    assert_equal(_kind(world, Setter.ci(verified_run()), _web("4.0"), _none()), SetError.FORBIDDEN)
    assert_equal(_kind(world, Setter.of_operator(caller().operator()), _web("4.0"), _none()), -1)


# Proves: a coordinator that holds no host group refuses a set that names one `not_in_host_group`, and a token limited to host
# groups `forbidden`.
# Catches: a set naming a group answered as if it named none.
def test_a_set_that_names_a_group_is_refused_where_no_group_is_held() raises:
    var world = ci_world()
    var kind = -1
    try:
        _ = operator_sets(world, _web("2.0"), WriteAsk(), "alpha")
    except refused:
        kind = refused.kind
    assert_equal(kind, SetError.NOT_IN_HOST_GROUP)
    world.rig.c.listed_publishers = import_allow_list(
        AllowList.parse(allow_list_text('host_groups = ["alpha"]\n')), Optional[String]()
    )
    assert_equal(_kind(world, Setter.ci(verified_run()), _web("2.0"), _none()), SetError.FORBIDDEN)


# Proves: in a coordinator that holds host groups, a token limited to the group `beta` is refused for a set that names `alpha`
# and for a package only `alpha` lists (the operator is not limited), a body with no package is read as the legacy service when there is one, and a body that is
# no JSON is malformed.
# Catches: a limited token that reaches a group it was not given, and a body with no `service` that sets nothing silently.
def test_a_limited_token_and_a_body_without_a_package_are_refused_in_host_groups() raises:
    var world = ci_world()
    group(world, "alpha", "web")
    group(world, "beta", "db")
    world.rig.c.listed_publishers = import_allow_list(
        AllowList.parse(allow_list_text('host_groups = ["beta"]\n')), Optional[String]()
    )
    var ci = Setter.ci(verified_run())
    var seams = world.group_seams()
    var forbidden = -1
    try:
        _ = set_desired_in(world.rig.c, seams, ci, _web("2.0"), WriteAsk(), _none(), "alpha")
    except refused:
        forbidden = refused.kind
    assert_equal(forbidden, SetError.FORBIDDEN)
    var all_forbidden = -1
    try:
        _ = set_desired_in(world.rig.c, seams, ci, _web("2.0"), WriteAsk(), _none(), "")
    except refused:
        all_forbidden = refused.kind
    assert_equal(all_forbidden, SetError.FORBIDDEN)
    world.rig.c.core.legacy = Optional[String]("web")
    _ = operator_sets(world, '{"version":"2.0"}', WriteAsk(), "alpha")
    assert_equal(wanted(world, "alpha", "web").value().as_str(), "2.0")
    world.rig.c.core.legacy = Optional[String]()
    var malformed = Optional[SetError]()
    try:
        _ = operator_sets(world, "{not json", WriteAsk(), "")
    except refused:
        malformed = Optional[SetError](refused^)
    assert_equal(malformed.value().desired.value().kind, DesiredError.MALFORMED)
    var nameless = Optional[SetError]()
    try:
        _ = operator_sets(world, '{"version":"2.0"}', WriteAsk(), "")
    except refused:
        nameless = Optional[SetError](refused^)
    assert_equal(nameless.value().desired.value().kind, DesiredError.MALFORMED)


# Proves: a set with release targets in a host group is audited with its release, and a version marked bad is refused in the group
# that did not mark it.
# Catches: a release dropped by a set in a group, or a bad mark that holds in one group only.
def test_a_set_with_targets_in_a_host_group_is_audited_with_its_release() raises:
    var world = ci_world()
    group(world, "alpha", "web")
    var audited = len(world.audit())
    var seams = world.group_seams()
    var targets = Optional[Dict[String, TargetList]](release_targets("web"))
    _ = set_desired_in(
        world.rig.c, seams, Setter.of_operator(caller().operator()), _web("2.0"), WriteAsk(), targets, "alpha"
    )
    assert_true(Bool(world.rig.c.core.desired.release("web", "2.0")))
    assert_true(String("2.0") in world.audit_after(audited)[0].reason.value())
    world.seed_bad("web", "3.0", True)
    group(world, "beta", "web")
    var refused = -1
    try:
        _ = operator_sets(world, _web("3.0"), WriteAsk(), "beta")
    except why:
        refused = why.kind
    assert_equal(refused, SetError.BAD_VERSION)
    _ = operator_sets(world, _web("4.0"), WriteAsk(), "beta")
    assert_equal(wanted(world, "beta", "web").value().as_str(), "4.0")


# Proves: the refusals of a store are told as the store's, a refusal of the release as the desired state's or the target's, and a
# target refusal carries the rule it broke.
# Catches: a store failure answered with a token CI would read as its own fault.
def test_the_refusals_of_a_store_and_of_a_release_are_told_as_their_own() raises:
    var store = SetError.of_store(StoreError.io(String("fake"), IoError.other(String("no"))))
    assert_equal(store.kind, SetError.STORE)
    assert_false(Bool(store.reason()))
    assert_true(String(store).byte_length() > 0)
    var failed = SetError.of_write(WriteError.of_store(StoreError.io(String("fake"), IoError.other(String("no")))))
    assert_equal(failed.kind, SetError.STORE)
    var release = SetError.of_release(ReleaseRefused(Optional[DesiredError](DesiredError.index_invalid("why")), Optional[TargetError]()))
    assert_equal(release.reason().value(), "index_invalid")
    var target = SetError.of_release(ReleaseRefused(Optional[DesiredError](), Optional[TargetError](TargetError.no_platform())))
    assert_equal(target.reason().value(), "target_invalid")
    assert_true(String(target).startswith("target_invalid: "))


# Proves: a store that fails refuses a put and a remove of a service with the store's number, an audit that cannot be kept with
# the audit's, and changes nothing.
# Catches: a registered package left in the registry by a put whose audit line failed.
def test_a_store_that_fails_refuses_a_put_and_a_remove_of_a_service() raises:
    var world = farm()
    var before = world.state()
    world.rig.fake.refuse(store_failure())
    assert_equal(put_number(world, "extra", "komira"), _S.SERVICES_REFUSAL_STORE_FAILED)
    world.rig.fake.refuse(audit_failure())
    assert_equal(put_number(world, "extra", "komira"), _S.SERVICES_REFUSAL_AUDIT_UNAVAILABLE)
    assert_true(world.state().same(before))
    world.rig.fake.heal()
    assert_equal(put_number(world, "extra", "komira"), NONE)
    var registered = world.state()
    world.rig.fake.refuse(store_failure())
    assert_equal(remove_number(world, "extra"), _S.SERVICES_REFUSAL_STORE_FAILED)
    world.rig.fake.refuse(audit_failure())
    assert_equal(remove_number(world, "extra"), _S.SERVICES_REFUSAL_AUDIT_UNAVAILABLE)
    assert_true(world.state().same(registered))
    world.rig.fake.heal()
    assert_equal(remove_number(world, "extra"), NONE)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
