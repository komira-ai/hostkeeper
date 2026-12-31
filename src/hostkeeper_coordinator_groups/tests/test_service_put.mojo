# =============================================================================
# test_service_put.mojo -- `Services.Put` and `Services.Remove`: a package is registered before any host group lists it, shown by
# `Services.List`, kept by a restart, held in use by a group that lists it, and taken out again.
# =============================================================================
#
# Ports of every test of crates/hostkeeper-coordinator/src/service_put_tests.rs:
# a_put_package_is_listed_with_its_repository_before_a_group_lists_it,
# an_empty_repository_is_the_default_one_which_the_registry_must_hold,
# a_put_sets_the_repository_of_a_package_already_registered, a_put_that_breaks_a_rule_is_refused_and_changes_nothing,
# a_package_no_group_lists_is_removed, a_package_a_group_lists_is_in_use,
# a_remove_that_breaks_a_rule_is_refused_and_changes_nothing and a_restart_keeps_the_registered_packages.
#
# Differences from the Rust: the world is the `World` of testing_services.mojo; the registry that holds no repository is made by
# starting the rig over a fake that holds none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import ServicesRefusal

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_store.fake import Fake

from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import NONE, World, packages_of, SELF
from hostkeeper_coordinator_groups.testing_repositories import rig_on
from hostkeeper_coordinator_groups.testing_services import (
    audited,
    farm,
    group,
    listed,
    put_as,
    put_number,
    put_package,
    registry_has,
    restart,
    remove_as,
    remove_number,
    remove_package,
    seed_marks,
)

comptime _S = ServicesRefusal


def _put_as_number(world: World, who: Caller, service: String, repository: String, reason: String) -> Int:
    try:
        _ = put_as(world, who, service, repository, reason)
    except refused:
        return refused.number
    return NONE


def _remove_as_number(world: World, who: Caller, service: String, reason: String) -> Int:
    try:
        _ = remove_as(world, who, service, reason)
    except refused:
        return refused.number
    return NONE


# Proves: a package no host group lists and the rollout file does not define is not listed; after `Put` in the registry's
# repository `acme` it is listed with that repository and no host group, the answer carries the audit entry `service_put` naming it
# and its repository, and a group that lists it afterwards shows it with the same repository.
# Catches: a registered package that the list leaves out, one shown with the default repository, or an entry that names neither
# the package nor the repository.
def test_a_put_package_is_listed_with_its_repository_before_a_group_lists_it() raises:
    var world = farm()
    registry_has(world, "acme")
    group(world, "alpha", "cfg-alpha")
    assert_false(Bool(listed(world, "js-agent")))
    var before = len(world.audit())

    var done = put_package(world, "js-agent", "acme")

    var shown = listed(world, "js-agent").value().copy()
    assert_equal(shown.repository, "acme")
    assert_equal(len(shown.host_groups), 0)
    var after = world.audit_after(before)
    assert_equal(len(after), 1)
    assert_true(after[0] == audited(UInt64(before + 1), "service_put", "js-agent", "repository acme: registered"))
    var entry = done.entry.value().copy()
    assert_equal(entry.service.value(), "js-agent")
    assert_equal(entry.reason.value(), "repository acme: registered")
    group(world, "beta", "js-agent")
    shown = listed(world, "js-agent").value().copy()
    assert_equal(shown.repository, "acme")
    assert_equal(len(shown.host_groups), 1)
    assert_equal(shown.host_groups[0], "beta")


# Proves: an empty repository registers the package in the default repository, `komira`, which is not built in: with an empty
# registry it is refused `repository_unknown` like any other the registry does not hold, and once it is put the empty name is
# taken.
# Catches: an empty repository stored as an empty name, a default that needs no `Put`, or a repository that is not checked
# against the registry.
def test_an_empty_repository_is_the_default_one_which_the_registry_must_hold() raises:
    var world = World()
    world.rig = rig_on(Fake())
    group(world, "alpha", "cfg-alpha")
    assert_equal(put_number(world, "tierstore", "elsewhere"), _S.SERVICES_REFUSAL_REPOSITORY_UNKNOWN)
    assert_false(Bool(listed(world, "tierstore")))
    assert_equal(put_number(world, "tierstore", ""), _S.SERVICES_REFUSAL_REPOSITORY_UNKNOWN)

    registry_has(world, "komira")
    _ = put_package(world, "tierstore", "")

    assert_equal(listed(world, "tierstore").value().repository, "komira")


# Proves: a package a group lists takes a `Put` too, which sets its repository, and registering one that is registered sets its
# repository again.
# Catches: a `Put` that refuses a package a group already lists, or that keeps the old repository.
def test_a_put_sets_the_repository_of_a_package_already_registered() raises:
    var world = farm()
    registry_has(world, "acme")
    group(world, "alpha", "cfg-alpha")

    _ = put_package(world, "cfg-alpha", "acme")
    assert_equal(listed(world, "cfg-alpha").value().repository, "acme")
    _ = put_package(world, "tierstore", "acme")
    _ = put_package(world, "tierstore", "komira")

    assert_equal(listed(world, "tierstore").value().repository, "komira")


# Proves: `Put` is refused, and changes nothing, for a caller that is not the operator (no bearer `unauthorized`, a CI token
# `forbidden`), a reason that is empty, has a control character or is over 256 bytes, a package name that breaks the grammar (upper
# case, a space, empty, over 64 bytes), a repository name that does (`invalid_request`) and one the registry lacks
# (`repository_unknown`).
# Catches: CI or an anonymous caller that registers a package, or a bad field that is stored.
def test_a_put_that_breaks_a_rule_is_refused_and_changes_nothing() raises:
    var world = farm()
    registry_has(world, "acme")
    group(world, "alpha", "cfg-alpha")
    var before = world.state()

    assert_equal(_put_as_number(world, Caller.anonymous(), "tierstore", "acme", "why"), _S.SERVICES_REFUSAL_UNAUTHORIZED)
    assert_equal(_put_as_number(world, Caller.ci(), "tierstore", "acme", "why"), _S.SERVICES_REFUSAL_FORBIDDEN)
    var reasons = List[String]()
    reasons.append(String(""))
    reasons.append(String("  "))
    reasons.append(String("two\nlines"))
    reasons.append(String("x") * 257)
    for i in range(len(reasons)):
        assert_equal(
            _put_as_number(world, caller(), "tierstore", "acme", reasons[i]), _S.SERVICES_REFUSAL_INVALID_REQUEST
        )
    var packages = List[String]()
    packages.append(String("Tier"))
    packages.append(String("tier store"))
    packages.append(String(""))
    packages.append(String("a") * 65)
    for i in range(len(packages)):
        assert_equal(put_number(world, packages[i], "acme"), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    var names = List[String]()
    names.append(String("Acme"))
    names.append(String("acme!"))
    names.append(String("a") * 33)
    for i in range(len(names)):
        assert_equal(put_number(world, "tierstore", names[i]), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    assert_equal(put_number(world, "tierstore", "other"), _S.SERVICES_REFUSAL_REPOSITORY_UNKNOWN)

    assert_true(world.state().same(before))


# Proves: a registered package that no group lists is taken out by `Remove`: `Services.List` no longer shows it, the ops state
# holds no entry for it, the audit entry is `service_remove` naming it with the operator's reason, and a second `Remove` of it is
# `unknown_service`.
# Catches: a remove that leaves the package listed or an empty marks entry behind, or one that writes no audit entry.
def test_a_package_no_group_lists_is_removed() raises:
    var world = farm()
    registry_has(world, "acme")
    group(world, "alpha", "cfg-alpha")
    _ = put_package(world, "js-agent", "acme")
    var before = len(world.audit())

    var done = remove_package(world, "js-agent")

    assert_false(Bool(listed(world, "js-agent")))
    assert_false(world.ops().services.contains("js-agent"))
    var after = world.audit_after(before)
    assert_equal(len(after), 1)
    assert_true(after[0] == audited(UInt64(before + 1), "service_remove", "js-agent", "gone"))
    assert_equal(done.entry.value().action, "service_remove")
    assert_equal(remove_number(world, "js-agent"), _S.SERVICES_REFUSAL_UNKNOWN_SERVICE)


# Proves: `Remove` of a package a host group lists is refused `in_use` and changes nothing, so does one the rollout file defines
# (`web`), whether or not the operator registered it; once the group stops listing it the remove is taken.
# Catches: a package removed from under the group that deploys it.
def test_a_package_a_group_lists_is_in_use() raises:
    var world = farm()
    registry_has(world, "acme")
    group(world, "alpha", "cfg-alpha")
    _ = put_package(world, "cfg-alpha", "acme")
    _ = put_package(world, "web", "acme")
    var before = world.state()

    assert_equal(remove_number(world, "cfg-alpha"), _S.SERVICES_REFUSAL_IN_USE)
    assert_equal(remove_number(world, "web"), _S.SERVICES_REFUSAL_IN_USE)
    assert_true(world.state().same(before))

    _ = world.put("alpha", packages_of(SELF), Optional[UInt64](UInt64(1)))
    _ = remove_package(world, "cfg-alpha")
    assert_false(Bool(listed(world, "cfg-alpha")))


# Proves: `Remove` is refused, and changes nothing, for a caller that is not the operator, a bad reason, a name that breaks the
# grammar (`invalid_request`) and a package nothing registers (`unknown_service`), and a package whose other marks stand (here a
# service of the ops state with no repository) is not one it takes.
# Catches: CI or an anonymous caller that removes a package, or a package registered only by marks that are not a repository.
def test_a_remove_that_breaks_a_rule_is_refused_and_changes_nothing() raises:
    var world = farm()
    group(world, "alpha", "cfg-alpha")
    seed_marks(world, "gone", Optional[String](), 1)
    var before = world.state()

    assert_equal(_remove_as_number(world, Caller.anonymous(), "tierstore", "why"), _S.SERVICES_REFUSAL_UNAUTHORIZED)
    assert_equal(_remove_as_number(world, Caller.ci(), "tierstore", "why"), _S.SERVICES_REFUSAL_FORBIDDEN)
    assert_equal(_remove_as_number(world, caller(), "tierstore", ""), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    assert_equal(remove_number(world, "Tier Store"), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    assert_equal(remove_number(world, "tierstore"), _S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    assert_equal(remove_number(world, "gone"), _S.SERVICES_REFUSAL_UNKNOWN_SERVICE)

    assert_true(world.state().same(before))


# Proves: a coordinator started over the state the first one committed lists the package the first registered, and not one it
# removed.
# Catches: a registration that lives in memory only and is gone after a restart.
def test_a_restart_keeps_the_registered_packages() raises:
    var world = farm()
    registry_has(world, "acme")
    group(world, "alpha", "cfg-alpha")
    _ = put_package(world, "js-agent", "acme")
    _ = put_package(world, "tierstore", "acme")
    _ = remove_package(world, "tierstore")

    restart(world)

    assert_equal(listed(world, "js-agent").value().repository, "acme")
    assert_false(Bool(listed(world, "tierstore")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
