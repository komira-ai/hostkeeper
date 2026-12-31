# =============================================================================
# test_group_set.mojo -- `Releases.SetDesired` for a coordinator that holds a host group: the group named, the groups that list the
# package when none is named, the refusals that name the group, the audit entries and the write record.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/group_set_desired_tests.rs: a_set_that_names_a_group_sets_that_group_alone,
# a_set_that_names_no_group_deploys_to_each_group_that_lists_the_package,
# if_generation_is_the_generation_of_the_one_group_that_lists_the_package,
# if_generation_with_no_group_is_ambiguous_for_two_groups, a_package_the_group_does_not_list_is_refused,
# limits_in_a_group_set_are_refused, a_refusal_for_one_group_changes_no_group,
# bad_versions_and_digests_are_the_packages_in_every_group, a_set_lifts_the_halt_and_ends_the_force_of_the_group_it_sets,
# a_set_the_store_cannot_write_changes_nothing and a_body_that_names_no_package_is_malformed.
#
# Not ported: ci_sets_each_group_that_lists_the_package_and_is_audited (the token of CI is checked by the verifier, which a later
# step wires to the route), a_set_with_targets_keeps_one_release_for_the_package, a_repeat_of_the_version_is_one_more_write_and_keeps_what_was_replaced,
# a_body_that_is_no_set_is_malformed, the_refusals_of_a_release_hold_in_a_group, a_set_naming_a_group_is_refused_where_no_group_is_held and
# a_set_past_the_cap_keeps_the_release_a_group_marked_good (they need the release targets of testing_releases in a group rig, and
# the registry's cap, which the route's step ports with the JSON bodies).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.errors import DesiredError
from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.force import ForceRecord, ForceTargets
from hostkeeper_coordinator_store.groups_marks import GroupMarks
from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.write_record import WriteAsk, WriteId
from hostkeeper_coordinator_store.registry import IndexRecord
from hostkeeper_wire import UpdateResult, Version

from hostkeeper_decide.testing import digest

from hostkeeper_coordinator_groups.service_errors import SetError
from hostkeeper_coordinator_groups.testing_ci import ci_world, operator_sets, package_digest, wanted
from hostkeeper_coordinator_groups.testing_host_groups import World
from hostkeeper_coordinator_groups.testing_services import group


def _two(mut world: World) raises:
    group(world, "alpha", "web")
    group(world, "beta", "web")


def _version(text: String) raises -> Version:
    return Version.parse(text)


def _deployment(seq: UInt64, by: String, group: String, reason: String) -> AuditEntry:
    var entry = AuditEntry.new(by, "set_desired")
    entry.seq = seq
    entry.service = Optional[String]("web")
    entry.host_group = Optional[String](group.copy())
    entry.reason = Optional[String](reason.copy())
    return entry^


def _refused(mut world: World, body: String, ask: WriteAsk, named: String) raises -> Optional[SetError]:
    try:
        _ = operator_sets(world, body, ask, named)
    except refused:
        return Optional[SetError](refused^)
    return Optional[SetError]()


def _marks_of(world: World, group_name: String, package: String) raises -> GroupMarks:
    return world.ops().group_marks(GroupName.parse(group_name), package)


def _seed(mut world: World, group_name: String, package: String, var marks: GroupMarks) raises:
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    var packages = open.state.host_groups.groups.get(group_name).or_else(OrderedMap[GroupMarks]())
    _ = packages.insert(package, marks^)
    _ = open.state.host_groups.groups.insert(group_name, packages^)
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))


def _hosts() -> List[String]:
    var out = List[String]()
    out.append(String("a1"))
    return out^


def _web(version: String, extra: String = "") -> String:
    return String('{"service":"web","version":"', version, '"', extra, "}")


# Proves: a set that names a group sets the package in that group alone: one deployment, one audit entry `set_desired` naming the
# group, the other group untouched; the answer is the group's state and its write record.
# Catches: a named set that reaches every group that lists the package, or an entry that does not name the group.
def test_a_set_that_names_a_group_sets_that_group_alone() raises:
    var world = ci_world()
    _two(world)
    var audited = len(world.audit())
    var outcome = operator_sets(world, _web("2.0"), WriteAsk(), "alpha")
    assert_equal(wanted(world, "alpha", "web").value().as_str(), "2.0")
    assert_false(Bool(wanted(world, "beta", "web")))
    assert_equal(outcome.set.desired.version.as_str(), "2.0")
    assert_equal(len(outcome.set.dropped_roles), 0)
    var record = outcome.record.value().copy()
    assert_equal(record.generation, 1)
    assert_false(Bool(record.replaced))
    assert_false(Bool(record.write_id))
    var after = world.audit_after(audited)
    assert_equal(len(after), 1)
    assert_true(after[0] == _deployment(UInt64(audited + 1), "operator", "alpha", "2.0"))


# Proves: a set that names no group is one deployment to each group that lists the package, in one change: both hold the version,
# one audit entry for each in the order of their names, the answer is the first group's state with no write record; a group that
# does not list the package is left alone.
# Catches: the set of a package reaching a group that does not list it, or one entry for the two.
def test_a_set_that_names_no_group_deploys_to_each_group_that_lists_the_package() raises:
    var world = ci_world()
    _two(world)
    group(world, "gamma", "db")
    var audited = len(world.audit())
    var outcome = operator_sets(world, _web("2.0"), WriteAsk(), "")
    assert_equal(wanted(world, "alpha", "web").value().as_str(), "2.0")
    assert_equal(wanted(world, "beta", "web").value().as_str(), "2.0")
    assert_false(Bool(wanted(world, "gamma", "web")))
    assert_equal(outcome.set.desired.version.as_str(), "2.0")
    assert_false(Bool(outcome.record))
    var after = world.audit_after(audited)
    assert_equal(len(after), 2)
    assert_true(after[0] == _deployment(UInt64(audited + 1), "operator", "alpha", "2.0"))
    assert_true(after[1] == _deployment(UInt64(audited + 2), "operator", "beta", "2.0"))


# Proves: when exactly one group lists the package a set that names no group is the deployment to that group and answers its
# write record, and `if_generation` is read against that group's generation of the package: a stale one is refused
# `generation_conflict`, naming both numbers, and the right one is taken, raising the generation by one and remembering the
# version replaced and the writer's id.
# Catches: a precondition read against the package's generation, which no group has.
def test_if_generation_is_the_generation_of_the_one_group_that_lists_the_package() raises:
    var world = ci_world()
    group(world, "alpha", "web")
    group(world, "beta", "db")
    _ = operator_sets(world, _web("2.0"), WriteAsk(), "")
    var stale = WriteAsk()
    stale.if_generation = Optional[UInt64](5)
    var refused = _refused(world, _web("3.0"), stale, "")
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, SetError.INVALID)
    assert_equal(refused.value().desired.value().kind, DesiredError.GENERATION_CONFLICT)
    assert_equal(wanted(world, "alpha", "web").value().as_str(), "2.0")
    var ask = WriteAsk()
    ask.if_generation = Optional[UInt64](1)
    ask.write_id = Optional[WriteId](WriteId.parse("run-7"))
    var taken = operator_sets(world, _web("3.0"), ask, "")
    var record = taken.record.value().copy()
    assert_equal(record.generation, 2)
    assert_equal(record.replaced.value().version.as_str(), "2.0")
    assert_equal(record.write_id.value().as_str(), "run-7")


# Proves: `if_generation` with no group is refused `ambiguous_host_group` when two groups list the package, and nothing is
# written; the same precondition naming a group is read against that group.
# Catches: one generation compared for two groups.
def test_if_generation_with_no_group_is_ambiguous_for_two_groups() raises:
    var world = ci_world()
    _two(world)
    var before = world.state()
    var ask = WriteAsk()
    ask.if_generation = Optional[UInt64](0)
    var refused = _refused(world, _web("2.0"), ask, "")
    assert_equal(refused.value().kind, SetError.AMBIGUOUS_HOST_GROUP)
    assert_equal(refused.value().reason().value(), "ambiguous_host_group")
    assert_true(world.state().same(before))
    _ = operator_sets(world, _web("2.0"), ask, "beta")


# Proves: a package the named group does not list, a group that does not exist, and a package no group lists are each
# `not_in_host_group` (a name that is no group's is `invalid`), and none of them writes anything.
# Catches: a set of a package into a group that does not run it, which would roll it to the group's hosts.
def test_a_package_the_group_does_not_list_is_refused() raises:
    var world = ci_world()
    group(world, "alpha", "web")
    group(world, "beta", "db")
    var before = world.state()
    var bodies = List[String]()
    var named = List[String]()
    bodies.append(_web("2.0"))
    named.append("beta")
    bodies.append(_web("2.0"))
    named.append("nowhere")
    bodies.append('{"service":"queue","version":"2.0"}')
    named.append("")
    bodies.append('{"service":"queue","version":"2.0"}')
    named.append("alpha")
    for i in range(len(bodies)):
        var refused = _refused(world, bodies[i], WriteAsk(), named[i])
        assert_equal(refused.value().kind, SetError.NOT_IN_HOST_GROUP, named[i])
        assert_equal(refused.value().reason().value(), "not_in_host_group")
    var invalid = _refused(world, _web("2.0"), WriteAsk(), "Not A Group")
    assert_equal(invalid.value().kind, SetError.INVALID)
    assert_equal(invalid.value().desired.value().kind, DesiredError.MALFORMED)
    assert_true(world.state().same(before))


# Proves: the limits of the desired state are a group's policy: a set that carries a `max_updating` or a `min_up` that names a
# role is refused `limits_in_host_group` and writes nothing, and one whose maps are empty is taken.
# Catches: a limit accepted and lost, which would make a policy of a number the policy ignores.
def test_limits_in_a_group_set_are_refused() raises:
    var world = ci_world()
    _two(world)
    var before = world.state()
    var limits = List[String]()
    limits.append(',"max_updating":{"alpha":2}')
    limits.append(',"min_up":{"alpha":1}')
    for i in range(len(limits)):
        var refused = _refused(world, _web("2.0", limits[i]), WriteAsk(), "alpha")
        assert_equal(refused.value().kind, SetError.LIMITS_IN_HOST_GROUP)
        assert_equal(refused.value().reason().value(), "limits_in_host_group")
    assert_true(world.state().same(before))
    _ = operator_sets(world, _web("2.0", ',"max_updating":{},"min_up":{}'), WriteAsk(), "alpha")
    assert_equal(wanted(world, "alpha", "web").value().as_str(), "2.0")


# Proves: a refusal decided for one group changes no group: a minimum version one group holds refuses the set that names none,
# and the set of the other group alone is taken.
# Catches: a refused set that wrote the groups it was decided for before it reached the one it was refused for.
def test_a_refusal_for_one_group_changes_no_group() raises:
    var world = ci_world()
    _two(world)
    var marks = GroupMarks()
    marks.min_version = Optional[Version](_version("3.0"))
    _seed(world, "beta", "web", marks^)
    var before = world.state()
    var refused = _refused(world, _web("2.0"), WriteAsk(), "")
    assert_equal(refused.value().kind, SetError.BELOW_MIN_VERSION)
    assert_true(world.state().same(before))
    _ = operator_sets(world, _web("2.0"), WriteAsk(), "alpha")
    assert_equal(wanted(world, "alpha", "web").value().as_str(), "2.0")


# Proves: a version marked bad is refused in every group, and a package set before with another package digest is
# `digest_conflict` whichever group it is set in: the first group takes the digest, the second is refused the same version with
# another.
# Catches: the registry of a package kept per group, which would let one version be two builds.
def test_bad_versions_and_digests_are_the_packages_in_every_group() raises:
    var world = ci_world()
    _two(world)
    var with_one = _web("2.0", String(',"release_digest":"', package_digest(1), '"'))
    var with_two = _web("2.0", String(',"release_digest":"', package_digest(2), '"'))
    _ = operator_sets(world, with_one, WriteAsk(), "alpha")
    var before = world.state()
    var refused = _refused(world, with_two, WriteAsk(), "beta")
    assert_equal(refused.value().kind, SetError.DIGEST_CONFLICT)
    assert_true(world.state().same(before))
    _ = operator_sets(world, with_one, WriteAsk(), "beta")
    world.seed_bad("web", "3.0", True)
    for name in ["alpha", "beta", ""]:
        var bad = _refused(world, _web("3.0"), WriteAsk(), String(name))
        assert_equal(bad.value().kind, SetError.BAD_VERSION, String(name))


# Proves: a set lifts the halt an updater raised and ends the force in the group it sets, and in no other: the group's halt
# generation moves, the other group keeps its halt, and the entries are `set_desired`, `force_ended` and `lift_halt`, in that order,
# each naming the group.
# Catches: a halt that outlives the version it was raised against, or a lift that reaches another group.
def test_a_set_lifts_the_halt_and_ends_the_force_of_the_group_it_sets() raises:
    var world = ci_world()
    _two(world)
    var alpha = GroupMarks()
    alpha.halt = Optional[Halt](
        Halt(String("a1"), String("artifact_changed"), _version("1.5"), Optional[UpdateResult](), HaltOrigin.UPDATER)
    )
    alpha.last_good = Optional[Version](_version("1.0"))
    alpha.force = Optional[ForceRecord](
        ForceRecord(
            _version("1.5"),
            1,
            String("for the tests"),
            String("operator"),
            Digest.parse(digest(1)),
            Optional[IndexRecord](),
            0,
            ForceTargets.fleet(),
            False,
            _hosts(),
        )
    )
    _seed(world, "alpha", "web", alpha^)
    var beta = GroupMarks()
    beta.halt = Optional[Halt](
        Halt(String("a1"), String("artifact_changed"), _version("1.5"), Optional[UpdateResult](), HaltOrigin.UPDATER)
    )
    _seed(world, "beta", "web", beta^)
    var audited = len(world.audit())
    _ = operator_sets(world, _web("2.0"), WriteAsk(), "alpha")
    var now = _marks_of(world, "alpha", "web")
    assert_false(Bool(now.halt))
    assert_false(Bool(now.force))
    assert_equal(now.halt_generation, 1)
    assert_true(Bool(_marks_of(world, "beta", "web").halt))
    var after = world.audit_after(audited)
    assert_equal(len(after), 3)
    var actions = List[String]()
    actions.append("set_desired")
    actions.append("force_ended")
    actions.append("lift_halt")
    for i in range(3):
        assert_equal(after[i].action, actions[i])
        assert_equal(after[i].host_group.value(), "alpha")


# Proves: a set the store or the audit cannot write changes nothing, and is taken once the store heals.
# Catches: a desired version written before its audit line, or an audit line for a set that failed.
def test_a_set_the_store_cannot_write_changes_nothing() raises:
    var world = ci_world()
    _two(world)
    var before = world.state()
    var failures = List[Int]()
    for round in range(2):
        if round == 0:
            world.rig.fake.refuse(store_failure())
        else:
            world.rig.fake.refuse(audit_failure())
        var refused = _refused(world, _web("2.0"), WriteAsk(), "")
        assert_true(Bool(refused), String(round))
        assert_equal(refused.value().kind, SetError.OPS)
        assert_true(world.state().same(before))
    world.rig.fake.heal()
    _ = operator_sets(world, _web("2.0"), WriteAsk(), "")
    assert_equal(wanted(world, "beta", "web").value().as_str(), "2.0")


# Proves: a body that names no package, or is no object, is malformed, and writes nothing.
# Catches: a set of an unnamed package read as the legacy service, or a refusal that is not a bad request.
def test_a_body_that_names_no_package_is_malformed() raises:
    var world = ci_world()
    _two(world)
    var before = world.state()
    var bodies = List[String]()
    bodies.append('{"version":"2.0"}')
    bodies.append("[1]")
    bodies.append('{"service":5,"version":"2.0"}')
    for i in range(len(bodies)):
        var refused = _refused(world, bodies[i], WriteAsk(), "")
        assert_equal(refused.value().kind, SetError.INVALID, bodies[i])
        assert_equal(refused.value().desired.value().kind, DesiredError.MALFORMED, bodies[i])
    assert_true(world.state().same(before))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
