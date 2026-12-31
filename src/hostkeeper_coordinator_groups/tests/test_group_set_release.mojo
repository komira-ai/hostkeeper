# =============================================================================
# test_group_set_release.mojo -- `Releases.SetDesired` for a coordinator that holds a host group: the release a set keeps, CI's set
# of each group and the malformed bodies.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/group_set_desired_tests.rs that test_group_set.mojo left, now that the groups
# package has the release targets: a_set_with_targets_keeps_one_release_for_the_package, ci_sets_each_group_that_lists_the_package_and_is_audited,
# a_repeat_of_the_version_is_one_more_write_and_keeps_what_was_replaced, a_body_that_is_no_set_is_malformed,
# the_refusals_of_a_release_hold_in_a_group, a_set_naming_a_group_is_refused_where_no_group_is_held and
# a_set_past_the_cap_keeps_the_release_a_group_marked_good.
#
# Differences from the Rust: CI's set is made as the run the verifier admits (`verified_run`), the token's own check being the
# transport's (H11); the body that is no JSON is refused as `invalid` with the desired state's malformed refusal, and the state a
# refused set must leave as it was is the world's `state()`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.release import Target, TargetList

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.desired import Held
from hostkeeper_coordinator_store.errors import DesiredError
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.registry import Digest, MAX_REGISTRY
from hostkeeper_coordinator_store.releases import Release as Kept

from hostkeeper_decide.testing import digest, version

from hostkeeper_coordinator_fleet.testing_releases import archive_targets, list_of, repository_entry, targets

from hostkeeper_coordinator_groups.service_errors import SetError
from hostkeeper_coordinator_groups.service_groups import group_record
from hostkeeper_coordinator_groups.testing_ci import (
    WORKFLOW,
    ci_world,
    digest_body,
    index_body,
    index_text,
    operator_sets,
    sha,
    try_set,
    wanted,
)
from hostkeeper_coordinator_groups.testing_group_farm import group_of, name_of, new_farm, set_in
from hostkeeper_coordinator_groups.testing_host_groups import World
from hostkeeper_coordinator_groups.testing_repositories import rig_on
from hostkeeper_coordinator_groups.testing_services import group
from hostkeeper_coordinator_store.write_record import WriteAsk


def _deployments(world: World) raises -> List[AuditEntry]:
    """The audit entries of a set."""
    var out = List[AuditEntry]()
    var all = world.audit()
    for i in range(len(all)):
        if all[i].action == "set_desired":
            out.append(all[i].copy())
    return out^


def _web_body(at: String) -> String:
    return String('{"service":"web","version":"', at, '"}')


def _set_error(mut world: World, named: String, body: String, targets: Optional[Dict[String, TargetList]]) -> Int:
    """The kind of the refusal of the operator's set, or -1 when it is made."""
    try:
        _ = set_in(world, named, body, targets)
    except why:
        return why.kind
    return -1


# Proves: a set with targets keeps the release beside the groups' versions and audits it as a set with targets is, a version set
# before as another release is refused `release_exists` in any group, and the targets are judged before any group changes.
# Catches: the release of a version kept per group.
def test_a_set_with_targets_keeps_one_release_for_the_package() raises:
    var world = new_farm()
    group_of(world, "alpha", "db")
    group_of(world, "beta", "db")
    var body = String('{"service":"db","version":"2.0"}')

    _ = set_in(world, "alpha", body, Optional[Dict[String, TargetList]](targets("db")))

    assert_true(Bool(world.rig.c.core.desired.release("db", "2.0")))
    var sets = _deployments(world)
    assert_equal(len(sets), 1)
    assert_equal(sets[0].host_group.value(), "alpha")
    assert_equal(
        _set_error(world, "beta", body, Optional[Dict[String, TargetList]](archive_targets("db"))), SetError.RELEASE_EXISTS
    )
    assert_false(Bool(wanted(world, "beta", "db")))
    _ = set_in(world, "beta", body, Optional[Dict[String, TargetList]](targets("db")))
    assert_equal(wanted(world, "beta", "db").value().as_str(), "2.0")


# Proves: CI's set of a package with no group, the form the frozen `POST /v1/desired` takes, is one deployment to each group that
# lists it, answers the state's own keys, and is audited by `ci` for each group with the workflow that set it; the allow-list still
# names the package, and a package the token may not set is `forbidden`.
# Catches: CI's set unaudited per group, or the allow-list skipped by the group form.
def test_ci_sets_each_group_that_lists_the_package_and_is_audited() raises:
    var world = ci_world()
    group(world, "alpha", "web")
    group(world, "beta", "web")
    var audited = len(world.audit())

    var set = try_set(world, _web_body("2.0"))

    assert_equal(set.set.desired.version.as_str(), "2.0")
    assert_equal(wanted(world, "alpha", "web").value().as_str(), "2.0")
    assert_equal(wanted(world, "beta", "web").value().as_str(), "2.0")
    var after = world.audit_after(audited)
    assert_equal(len(after), 2)
    var reason = String("2.0 set by ", WORKFLOW)
    var names = List[String]()
    names.append(String("alpha"))
    names.append(String("beta"))
    for i in range(2):
        assert_equal(after[i].seq, UInt64(audited + 1 + i))
        assert_equal(after[i].action, "set_desired")
        assert_equal(after[i].by.copy(), "ci")
        assert_equal(after[i].service.value(), "web")
        assert_equal(after[i].host_group.value(), names[i])
        assert_equal(after[i].reason.value(), reason)
    var refused = Optional[SetError]()
    try:
        _ = try_set(world, String('{"service":"queue","version":"2.0"}'))
    except why:
        refused = Optional[SetError](why^)
    assert_equal(refused.value().kind, SetError.FORBIDDEN)


# Proves: the same version set again is one more write, which raises the group's generation and keeps the version the last change
# of version replaced; a package or a group with no desired version has no record.
# Catches: a repeated set that forgets what the last change replaced, which a writer that lost an answer reads its write by.
def test_a_repeat_of_the_version_is_one_more_write_and_keeps_what_was_replaced() raises:
    var world = ci_world()
    group(world, "alpha", "web")
    var versions = List[String]()
    versions.append(String("1.0"))
    versions.append(String("2.0"))
    versions.append(String("2.0"))
    for i in range(len(versions)):
        _ = operator_sets(world, _web_body(versions[i]), WriteAsk(), "alpha")

    var record = group_record(world.rig.c, name_of("alpha"), "web").value().copy()
    assert_equal(Int(record.generation), 3)
    assert_equal(record.replaced.value().version.as_str(), "1.0")
    assert_false(Bool(group_record(world.rig.c, name_of("alpha"), "none")))
    assert_false(Bool(group_record(world.rig.c, name_of("nowhere"), "web")))
    assert_false(Bool(wanted(world, "nowhere", "web")))


# Proves: what is not a set is refused as malformed with nothing written: a body that is no JSON, and a version no scheme reads.
# Catches: a body that is read as a set of nothing, or a refusal that writes before it refuses.
def test_a_body_that_is_no_set_is_malformed() raises:
    var world = ci_world()
    group(world, "alpha")
    var before = world.state()
    var bodies = List[String]()
    bodies.append(String("not json"))
    bodies.append(String('{"service":"web","version":"x y"}'))
    for i in range(len(bodies)):
        var refused = Optional[SetError]()
        try:
            _ = operator_sets(world, bodies[i], WriteAsk(), "alpha")
        except why:
            refused = Optional[SetError](why^)
        assert_equal(refused.value().kind, SetError.INVALID, bodies[i])
        assert_equal(refused.value().desired.value().kind, DesiredError.MALFORMED, bodies[i])
    assert_true(world.state().same(before))


# Proves: the refusals of a set's release hold for a group: targets beside a package digest are refused, a repository entry names a
# repository the registry must hold, and a release index is audited as the set's release.
# Catches: a release judged for the service alone, which would let a group take a release no host can be sent.
def test_the_refusals_of_a_release_hold_in_a_group() raises:
    var world = new_farm()
    group_of(world, "alpha", "web")
    var before = world.state()

    var both = String('{"service":"web","version":"2.0","release_digest":"', digest(1), '"}')
    assert_equal(
        _set_error(world, "alpha", both, Optional[Dict[String, TargetList]](targets("web"))), SetError.INVALID
    )
    # The registry holds `komira`: a channel it does not have is the unknown one.
    var entries = List[Target]()
    entries.append(repository_entry("web", "komira-edge"))
    var by_platform = Dict[String, TargetList]()
    by_platform["linux-x86_64"] = list_of(entries^)
    assert_equal(
        _set_error(world, "alpha", _web_body("2.0"), Optional[Dict[String, TargetList]](by_platform^)),
        SetError.REPOSITORY_UNKNOWN,
    )
    assert_true(world.state().same(before))

    var packages = List[Tuple[String, Int]]()
    packages.append((String("linux-x86_64"), 1))
    var text = index_text("web", "2.0", packages)
    var hashed = sha(text)
    var named = String(
        '{"service":"web","version":"2.0","release_index":', quoted_text(text), ',"release_index_digest":"', hashed, '"}'
    )
    assert_equal(_set_error(world, "alpha", named, Optional[Dict[String, TargetList]]()), -1)
    var sets = _deployments(world)
    assert_equal(len(sets), 1)
    assert_equal(sets[0].reason.value(), String("2.0 with release index ", hashed))


def quoted_text(text: String) -> String:
    """`text` as a JSON string."""
    return String('"', text.replace("\\", "\\\\").replace('"', '\\"'), '"')


# Proves: a coordinator that holds no group refuses a set that names one `not_in_host_group`, whatever the adapter above it checked.
# Catches: a named group read as a service of the rollout file when no group is held.
def test_a_set_naming_a_group_is_refused_where_no_group_is_held() raises:
    var world = ci_world()

    var refused = Optional[SetError]()
    try:
        _ = operator_sets(world, _web_body("2.0"), WriteAsk(), "alpha")
    except why:
        refused = Optional[SetError](why^)

    assert_equal(refused.value().kind, SetError.NOT_IN_HOST_GROUP)


# Proves: a set with targets of a package that already has the most releases drops the oldest release that no group's last good
# version keeps, in the same change, and keeps the release just set.
# Catches: the registry's cap dropping a version a group may roll back to, or growing without bound.
def test_a_set_past_the_cap_keeps_the_release_a_group_marked_good() raises:
    var held = Held()
    var book = OrderedMap[Kept]()
    for n in range(MAX_REGISTRY):
        _ = book.insert(String("1.", n), Kept.new(parse_document(String("{}")), Optional[Digest]()))
    _ = held.releases.insert(String("web"), book^)
    var world = World()
    world.rig = rig_on(Fake.holding_desired(held^))
    group_of(world, "alpha", "web")
    world.seed_last_good("alpha", "web", "1.0", 0)

    _ = set_in(world, "alpha", _web_body("2.0"), Optional[Dict[String, TargetList]](targets("web")))

    ref desired = world.rig.c.core.desired
    assert_true(Bool(desired.release("web", "1.0")))  # kept by alpha's last good
    assert_false(Bool(desired.release("web", "1.1")))  # the oldest no group keeps
    assert_true(Bool(desired.release("web", "1.2")))
    assert_true(Bool(desired.release("web", "2.0")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
