# =============================================================================
# test_service_repository.mojo -- `Services.SetRepository`: the repository of a package is coordinator state, read back by
# `Services.List`, kept by a restart, held in use against `Repositories.Remove`, and the one a host is sent.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/service_repository_tests.rs: a_set_repository_is_read_back_by_the_service_list,
# a_package_only_a_group_lists_takes_a_repository, a_repository_the_registry_lacks_is_refused_and_changes_nothing,
# a_set_that_breaks_a_rule_is_refused_and_changes_nothing, an_empty_repository_clears_the_setting_and_a_repeat_writes_its_entry,
# a_restart_keeps_the_repository, a_repository_a_service_names_is_in_use,
# a_repository_left_on_a_package_no_group_lists_can_be_cleared,
# a_group_package_from_a_repository_the_registry_lacks_is_listed_unregistered,
# a_failing_store_refuses_the_call_and_changes_nothing and a_host_is_sent_the_repository_its_groups_packages_were_given.
#
# Not ported here: nothing of the file; a_config_package_set_to_a_private_repository_deploys_to_its_group and
# a_set_of_a_role_placed_service_is_judged_by_the_repository_it_was_given are in test_service_repository_set.mojo, over the
# operator's set of the desired state.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import RepositoriesReport
from hostkeeper_proto.repositories import ListRepositoriesRequest, RemoveRepositoryRequest, RepositoriesRefusal
from hostkeeper_proto.operator import ServicesRefusal

from hostkeeper_wire import HostId, ServiceBeat

from hostkeeper_coordinator_store.fake import audit_failure, store_failure

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.testing import beat_of, runs, who

from hostkeeper_coordinator_groups.operator_repositories import repositories_list, repositories_remove
from hostkeeper_coordinator_groups.repository_push import hear_repositories, repository_set
from hostkeeper_coordinator_groups.repository_report import FEATURE
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import NONE, World
from hostkeeper_coordinator_groups.testing_repositories import ask_over, names_of, said
from hostkeeper_coordinator_groups.testing_services import (
    audited,
    farm,
    group,
    listed,
    registry_has,
    restart,
    seed_marks,
    set_as,
    set_number,
    set_to,
    shown,
)

comptime _S = ServicesRefusal


def _set_as_number(world: World, who: Caller, service: String, repository: String, reason: String) -> Int:
    try:
        _ = set_as(world, who, service, repository, reason)
    except refused:
        return refused.number
    return NONE


def _naming(world: World, name: String) raises -> List[String]:
    """The services `Repositories.List` shows the repository `name` as named by."""
    var all = repositories_list(world.rig.c, caller(), ListRepositoriesRequest()).repositories.copy()
    for i in range(len(all)):
        if all[i].repository.value().name == name:
            return all[i].services.copy()
    assert_true(False, "the repository is held")
    return List[String]()


def _remove_repository(world: World, name: String) -> Int:
    """The number of the refusal of the operator's `Repositories.Remove` of `name`, or `NONE` when it was made."""
    try:
        _ = repositories_remove(world.rig.c, caller(), RemoveRepositoryRequest(name.copy(), String("gone")))
    except refused:
        return refused.number
    return NONE


# Proves: the registry's repository `acme` set for `web` is what `Services.List` shows for it (`db` stays `komira`), the answer
# carries the audit entry `set_repository` naming the service with the reason `repository acme: moved`, and the ring holds that
# one entry.
# Catches: a repository that is written but still listed as the default, one set for the wrong service, or an entry that does not
# name the service or the repository.
def test_a_set_repository_is_read_back_by_the_service_list() raises:
    var world = farm()
    registry_has(world, "acme")
    var before = len(world.audit())
    assert_equal(shown(world, "web"), "komira")

    var done = set_to(world, "web", "acme")

    assert_equal(shown(world, "web"), "acme")
    assert_equal(shown(world, "db"), "komira")
    var after = world.audit_after(before)
    assert_equal(len(after), 1)
    var want = audited(UInt64(before + 1), "set_repository", "web", "repository acme: moved")
    assert_true(after[0] == want)
    var entry = done.entry.value().copy()
    assert_equal(entry.service.value(), "web")
    assert_equal(entry.reason.value(), "repository acme: moved")


# Proves: in a coordinator that holds a host group, a package only the group lists (the rollout file does not define `cfg-alpha`)
# takes a repository, `Services.List` shows it with the group that lists it, and a package neither the file nor a group names is
# `unknown_service`.
# Catches: a config package no rollout file defines that cannot be given a repository, or one that is shown as the default.
def test_a_package_only_a_group_lists_takes_a_repository() raises:
    var world = farm()
    registry_has(world, "acme")
    group(world, "alpha", "cfg-alpha")

    _ = set_to(world, "cfg-alpha", "acme")

    var entry = listed(world, "cfg-alpha").value().copy()
    assert_equal(entry.repository, "acme")
    assert_equal(len(entry.host_groups), 1)
    assert_equal(entry.host_groups[0], "alpha")
    assert_equal(set_number(world, "nope", "acme"), _S.SERVICES_REFUSAL_UNKNOWN_SERVICE)


# Proves: a repository the registry does not hold is refused `repository_unknown`, and nothing changes: not the repository shown,
# not the ops state, the desired state or the audit ring.
# Catches: a package pointed at a repository no host could be sent, or a refused call that still writes its audit entry.
def test_a_repository_the_registry_lacks_is_refused_and_changes_nothing() raises:
    var world = farm()
    var before = world.state()

    assert_equal(set_number(world, "web", "acme"), _S.SERVICES_REFUSAL_REPOSITORY_UNKNOWN)

    assert_true(world.state().same(before))
    assert_equal(shown(world, "web"), "komira")


# Proves: a caller that is not the operator is refused before the request is read (no bearer `unauthorized`, a CI token
# `forbidden`), a reason that is empty, has a control character or is over 256 bytes is `invalid_request`, so is a repository name
# that breaks the registry's grammar, and a service no one manages is `unknown_service`; each leaves the whole state as it was.
# Catches: CI or an anonymous caller that can repoint a package, or a bad field that is stored.
def test_a_set_that_breaks_a_rule_is_refused_and_changes_nothing() raises:
    var world = farm()
    registry_has(world, "acme")
    var before = world.state()

    assert_equal(_set_as_number(world, Caller.anonymous(), "web", "acme", "why"), _S.SERVICES_REFUSAL_UNAUTHORIZED)
    assert_equal(_set_as_number(world, Caller.ci(), "web", "acme", "why"), _S.SERVICES_REFUSAL_FORBIDDEN)
    var reasons = List[String]()
    reasons.append(String(""))
    reasons.append(String("  "))
    reasons.append(String("two\nlines"))
    reasons.append(String("x") * 257)
    for i in range(len(reasons)):
        assert_equal(_set_as_number(world, caller(), "web", "acme", reasons[i]), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    var names = List[String]()
    names.append(String("Acme"))
    names.append(String("acme!"))
    names.append(String("acme x"))
    names.append(String("a") * 33)
    for i in range(len(names)):
        assert_equal(_set_as_number(world, caller(), "web", names[i], "why"), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    assert_equal(_set_as_number(world, caller(), "nope", "acme", "why"), _S.SERVICES_REFUSAL_UNKNOWN_SERVICE)

    assert_true(world.state().same(before))


# Proves: an empty repository clears the setting: `Services.List` shows `komira` again, the service's marks no longer hold an entry
# for it, and the audit entry reads `repository komira (the default): back`; clearing a service that has none set still writes its
# entry, and so does setting the same repository twice.
# Catches: a clear that leaves the old repository in force, an empty marks entry left behind, or a repeated call that writes nothing
# where `SetMinVersion` writes its entry.
def test_an_empty_repository_clears_the_setting_and_a_repeat_writes_its_entry() raises:
    var world = farm()
    registry_has(world, "acme")
    var before = len(world.audit())

    _ = set_to(world, "web", "acme")
    _ = set_to(world, "web", "acme")
    assert_equal(world.ops().services.get("web").value().repository.value(), "acme")
    _ = set_as(world, caller(), "web", "", "back")
    assert_equal(shown(world, "web"), "komira")
    assert_false(world.ops().services.contains("web"))
    _ = set_as(world, caller(), "db", "", "again")

    var after = world.audit_after(before)
    var want = List[String]()
    want.append(String("repository acme: moved"))
    want.append(String("repository acme: moved"))
    want.append(String("repository komira (the default): back"))
    want.append(String("repository komira (the default): again"))
    assert_equal(len(after), len(want))
    for i in range(len(want)):
        assert_equal(after[i].reason.value(), want[i])


# Proves: a coordinator started over the state the first one committed shows the repository the first one set, and a cleared one
# stays cleared.
# Catches: a repository that lives in memory only and goes back to the default at a restart.
def test_a_restart_keeps_the_repository() raises:
    var world = farm()
    registry_has(world, "acme")
    _ = set_to(world, "web", "acme")
    _ = set_to(world, "db", "acme")
    _ = set_as(world, caller(), "db", "", "back")

    restart(world)

    assert_equal(shown(world, "web"), "acme")
    assert_equal(shown(world, "db"), "komira")


# Proves: `Repositories.Remove` of a repository a service names is refused `in_use` and the registry lists the service as naming
# it; once the service is cleared the remove is taken. The default repository (`komira`) is named by a package a host group lists,
# which the rollout file does not define; it is refused `in_use` like any other.
# Catches: a repository removed from under a package that comes from it, or a package of a host group that is not counted as coming
# from the default repository.
def test_a_repository_a_service_names_is_in_use() raises:
    var world = farm()
    registry_has(world, "acme")
    group(world, "alpha", "cfg-alpha")
    _ = set_to(world, "web", "acme")
    # A service that has other marks but no repository set names no repository by them.
    seed_marks(world, "gone", Optional[String](), 1)

    var acme = _naming(world, "acme")
    assert_equal(len(acme), 1)
    assert_equal(acme[0], "web")
    var komira = _naming(world, "komira")
    assert_equal(len(komira), 3)
    assert_equal(komira[0], "cfg-alpha")
    assert_equal(komira[1], "db")
    assert_equal(komira[2], "hostkeeper")
    assert_equal(_remove_repository(world, "acme"), RepositoriesRefusal.REPOSITORIES_REFUSAL_IN_USE)
    # `komira` is an entry like another: services name it, so it is in use.
    assert_equal(_remove_repository(world, "komira"), RepositoriesRefusal.REPOSITORIES_REFUSAL_IN_USE)

    _ = set_as(world, caller(), "web", "", "back")
    assert_equal(_remove_repository(world, "acme"), NONE)


# Proves: a repository left set on a package that no host group lists and the coordinator does not define (a group put without it)
# still holds the repository in use, and `SetRepository` takes the package to clear it, after which the repository can be removed;
# a package with no repository set that nothing lists is still `unknown_service`.
# Catches: a repository that can never be removed because the only call that clears it refuses the package it is set on.
def test_a_repository_left_on_a_package_no_group_lists_can_be_cleared() raises:
    var world = farm()
    registry_has(world, "acme")
    seed_marks(world, "left", Optional[String]("acme"), 0)

    var left = _naming(world, "acme")
    assert_equal(len(left), 1)
    assert_equal(left[0], "left")
    assert_equal(_remove_repository(world, "acme"), RepositoriesRefusal.REPOSITORIES_REFUSAL_IN_USE)
    assert_equal(set_number(world, "unset", "acme"), _S.SERVICES_REFUSAL_UNKNOWN_SERVICE)

    _ = set_as(world, caller(), "left", "", "the package is gone")
    assert_false(world.ops().services.contains("left"))
    assert_equal(set_number(world, "left", "acme"), _S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    assert_equal(_remove_repository(world, "acme"), NONE)


# Proves: `Repositories.List` names a repository the registry lacks when a package a host group lists comes from it, and does not
# name the default `komira`, which the registry holds.
# Catches: a group's package that comes from a repository no one can see is missing, or the repository the registry holds listed as
# lacking.
def test_a_group_package_from_a_repository_the_registry_lacks_is_listed_unregistered() raises:
    var world = farm()
    group(world, "alpha", "cfg-alpha")
    var none = repositories_list(world.rig.c, caller(), ListRepositoriesRequest()).unregistered.copy()
    assert_equal(len(none), 0)
    seed_marks(world, "cfg-alpha", Optional[String]("elsewhere"), 0)
    var lacking = repositories_list(world.rig.c, caller(), ListRepositoriesRequest()).unregistered.copy()
    assert_equal(len(lacking), 1)
    assert_equal(lacking[0], "elsewhere")


# Proves: a store that cannot write refuses the call `store_failed` and one that cannot append the audit line `audit_unavailable`,
# each leaving the state as it was; the same call is taken once the store is healthy.
# Catches: a repository that stands in memory while its commit failed.
def test_a_failing_store_refuses_the_call_and_changes_nothing() raises:
    var world = farm()
    registry_has(world, "acme")
    var before = world.state()

    world.rig.fake.refuse(store_failure())
    assert_equal(set_number(world, "web", "acme"), _S.SERVICES_REFUSAL_STORE_FAILED)
    assert_true(world.state().same(before))
    world.rig.fake.refuse(audit_failure())
    assert_equal(set_number(world, "web", "acme"), _S.SERVICES_REFUSAL_AUDIT_UNAVAILABLE)
    assert_true(world.state().same(before))
    world.rig.fake.heal()
    _ = set_to(world, "web", "acme")
    assert_equal(shown(world, "web"), "acme")


# Proves: a host of a group whose packages were given the repository `acme` is sent the entry of `acme` and no longer the entry of
# `komira`, which it was sent while they came from the default.
# Catches: the repositories a host is sent read from the package's definition instead of the repository an operator set.
def test_a_host_is_sent_the_repository_its_groups_packages_were_given() raises:
    var world = farm()
    registry_has(world, "acme")
    group(world, "alpha", "cfg-alpha")
    world.host("a1", "alpha")
    var seams = world.group_seams()
    var running = List[ServiceBeat]()
    ask_over(
        world.rig, seams, "a1", "storage", beat_of(names_of("heartbeat-v2", String(FEATURE)), running^)
    )
    hear_repositories(world.rig.c, who("a1", "storage"), said(Optional[RepositoriesReport]()))
    var first = repository_set(world.rig.c, seams, HostId.parse("a1")).value().copy()
    assert_equal(len(first.entries), 1)
    assert_equal(first.entries[0].name, "komira")

    _ = set_to(world, "cfg-alpha", "acme")
    _ = set_to(world, "hostkeeper", "acme")

    var later = world.group_seams()
    var second = repository_set(world.rig.c, later, HostId.parse("a1")).value().copy()
    assert_equal(len(second.entries), 1)
    assert_equal(second.entries[0].name, "acme")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
