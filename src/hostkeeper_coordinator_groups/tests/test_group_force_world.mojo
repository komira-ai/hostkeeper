# =============================================================================
# test_group_force_world.mojo -- `Releases.Force` of a coordinator that holds host groups: whom it names and what it refuses.
# =============================================================================
#
# Ports of the first half of crates/hostkeeper-coordinator/src/group_force_tests.rs, which run over the whole coordinator:
# a_force_naming_hosts_of_two_groups_is_one_force_for_each_group, a_force_naming_a_host_no_group_places_refuses_all_and_changes_nothing,
# a_force_naming_a_group_reaches_that_group_alone, a_group_force_of_the_version_a_host_failed_to_start_orders_it_again,
# a_fleet_or_role_force_without_a_group_reaches_each_listing_group_or_the_named_one,
# a_role_naming_another_group_than_host_group_is_unknown_target, a_force_naming_a_group_that_does_not_list_the_package_is_refused
# and a_force_is_refused_for_every_group_when_it_is_refused_for_one. The second half is in test_group_force_marks.mojo.
#
# Not ported here: a_failed_write_of_a_force_is_a_conflict_or_a_store_failure, which the fleet package's test_force_targets.mojo
# holds under the same name. Differences from the Rust: the farm's sets are made over the operator's set of each group with the
# release of three platforms, as `Farm::deploy` makes them (testing_group_farm.mojo); the state a refused force must leave as it was
# is the world's `state()` where the Rust compares the coordinator's whole state.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import FleetTarget, ForceRequest, ReleasesRefusal

from hostkeeper_wire import ServiceBeat, ServiceReply

from hostkeeper_coordinator_fleet.testing_forces import fleet_request, hosts_request, role_request

from hostkeeper_coordinator_groups.testing_ci import wanted
from hostkeeper_coordinator_groups.testing_farm import (
    force_at,
    force_made,
    hosts_of,
    is_forced,
    joined,
    refusal_of_force,
    skipped,
)
from hostkeeper_coordinator_groups.testing_group_farm import (
    deploy_in,
    failed_to_start,
    force_id,
    forced_text,
    group_of,
    lone,
    new_farm,
    order_of,
    order_on,
    pairs,
    standing_farm,
    tell,
    tell_with,
    marks_in,
)
from hostkeeper_coordinator_groups.testing_assign import hold_on, scope_role

comptime _R = ReleasesRefusal


def _in(var request: ForceRequest, group: String) -> ForceRequest:
    """`request`, made in the host group `group`."""
    request.host_group = group.copy()
    return request^


def _force_of(service: String, version_text: String, target: String) -> ForceRequest:
    """A fleet force of `service` to `version_text`, confirmed by `target`."""
    return fleet_request(service, version_text, target)


# Proves: a force without `host_group` that names hosts of two groups is one force for each group: each group's desired version is
# the version forced, each group's marks hold a force of its own hosts, the answer holds one `force` entry for each group (naming
# it) and the sum of the hosts ordered, the entries are the whole of what was audited, and each host is sent the order of its own
# group's force (numbered by that group's force).
# Catches: a force that is written to one group, to the package alone, or to every group that lists the package.
def test_a_force_naming_hosts_of_two_groups_is_one_force_for_each_group() raises:
    var world = standing_farm()
    var audited = len(world.audit())

    var answer = force_at(world, hosts_request("web", "1.0", hosts_of("a1", "b1")))

    assert_equal(answer.targeted, 2)
    var entries = List[String]()
    for i in range(len(answer.entries)):
        entries.append(String(answer.entries[i].action, ":", answer.entries[i].host_group.value()))
    assert_equal(joined(entries), "force:alpha, mark_bad:alpha, force:beta")
    assert_equal(len(world.audit_after(audited)), 3)
    assert_equal(wanted(world, "alpha", "web").value().as_str(), "1.0")
    assert_equal(wanted(world, "beta", "web").value().as_str(), "1.0")
    assert_equal(forced_text(world, "alpha"), "a1")
    assert_equal(forced_text(world, "beta"), "b1")
    var services = world.ops().services.get("web")
    assert_false(Bool(services) and Bool(services.value().force))
    assert_true(is_forced(order_of(world, "a1", pairs(("web", "2.0"))), "1.0", 1, 1, 1))
    assert_true(is_forced(order_of(world, "b1", pairs(("web", "2.0"))), "1.0", 1, 1, 1))


# Proves: a force that names a host the coordinator has not heard from, a host of no group or a host of a group that does not
# list the package, together with a host that is fine, is refused `unknown_target` and changes nothing: not the desired versions,
# not the marks, not the audit.
# Catches: a force that is made for the hosts it can place before it finds one it cannot.
def test_a_force_naming_a_host_no_group_places_refuses_all_and_changes_nothing() raises:
    var world = standing_farm()
    world.enroll("never-heard")
    lone(world, "lone")
    assert_true(tell_with(world, "lone", List[ServiceBeat]()) == ServiceReply.nothing())
    var before = world.state()
    var strangers = hosts_of("never-heard", "lone", "c1", "nobody")
    for i in range(len(strangers)):
        assert_equal(
            refusal_of_force(world, hosts_request("web", "1.0", hosts_of("a1", strangers[i]))),
            _R.RELEASES_REFUSAL_UNKNOWN_TARGET,
            strangers[i],
        )
    assert_true(world.state().same(before))


# Proves: with `host_group` the `hosts` must each be in that group and `fleet` is that group alone: a host of another group is
# `unknown_target` and nothing changes, and a fleet force of alpha orders alpha's hosts and leaves beta's desired version, marks and
# hosts as they were.
# Catches: a `host_group` that is read as a filter of the answer rather than the group written.
def test_a_force_naming_a_group_reaches_that_group_alone() raises:
    var world = standing_farm()
    var before = world.state()
    assert_equal(
        refusal_of_force(world, _in(hosts_request("web", "1.0", hosts_of("a1", "b1")), "alpha")),
        _R.RELEASES_REFUSAL_UNKNOWN_TARGET,
    )
    assert_true(world.state().same(before))

    var answer = force_at(world, _in(_force_of("web", "1.0", "web"), "alpha"))

    assert_equal(answer.targeted, 1)
    for i in range(len(answer.entries)):
        assert_equal(answer.entries[i].host_group.value(), "alpha")
    assert_equal(wanted(world, "alpha", "web").value().as_str(), "1.0")
    assert_equal(wanted(world, "beta", "web").value().as_str(), "2.0")
    assert_equal(forced_text(world, "alpha"), "a1")
    assert_equal(forced_text(world, "beta"), "none")
    assert_equal(force_id(order_of(world, "b1", pairs(("web", "2.0")))), "")


# Proves: in a group, a host that runs the forced version because the group's force failed as it started the service is not sent
# that force again; a second force of the same version to the group orders it (`targeted` 1, the group's force naming it) and sends
# it `force-2` until it reports that verdict, while the host of the group that runs the version healthy is skipped
# `already_runs_version`.
# Catches: a group's failed force that a force of the same version cannot repair, or a healthy host counted as targeted when it is
# sent nothing.
def test_a_group_force_of_the_version_a_host_failed_to_start_orders_it_again() raises:
    var world = standing_farm()
    _ = tell(world, "b2", pairs(("web", "1.0")))
    var first = force_at(world, _in(hosts_request("web", "2.0", hosts_of("b2")), "beta"))
    assert_equal(first.targeted, 1)
    assert_equal(force_id(order_on(world, "b2", failed_to_start("force-1"))), "")

    var again = force_at(world, _in(_force_of("web", "2.0", "web"), "beta"))

    assert_equal(again.targeted, 1)
    assert_equal(joined(skipped(again)), "b1:already_runs_version")
    assert_equal(forced_text(world, "beta"), "b2")
    assert_equal(force_id(order_on(world, "b2", failed_to_start("force-1"))), "2.0 force-2")
    assert_equal(force_id(order_on(world, "b2", failed_to_start("force-2"))), "")
    assert_equal(force_id(order_of(world, "b1", pairs(("web", "2.0")))), "")


# Proves: a force by `fleet` without `host_group` is one force for each group that lists the package, and one by `role` is the
# force of the group of that name: gamma, which does not list `web`, is never reached, and a role naming it is `unknown_target`.
# Catches: a fleet force that reaches a group that does not run the package, or a role force that reaches every group.
def test_a_fleet_or_role_force_without_a_group_reaches_each_listing_group_or_the_named_one() raises:
    var world = standing_farm()
    var before = world.state()
    assert_equal(refusal_of_force(world, role_request("web", "1.0", "gamma")), _R.RELEASES_REFUSAL_UNKNOWN_TARGET)
    assert_equal(refusal_of_force(world, role_request("web", "1.0", "nothing")), _R.RELEASES_REFUSAL_UNKNOWN_TARGET)
    assert_true(world.state().same(before))

    var by_role = force_at(world, role_request("web", "1.0", "beta"))
    assert_equal(by_role.targeted, 2)
    assert_equal(forced_text(world, "alpha"), "none")
    assert_equal(forced_text(world, "beta"), "b1, b2")

    var everywhere = force_at(world, _force_of("web", "1.0", "web"))
    assert_equal(everywhere.targeted, 3)
    var groups = List[String]()
    for i in range(len(everywhere.entries)):
        if everywhere.entries[i].action == "force":
            groups.append(everywhere.entries[i].host_group.value())
    assert_equal(joined(groups), "alpha, beta")
    assert_equal(forced_text(world, "gamma"), "none")


# Proves: a `role` target that names another group than `host_group` is refused `unknown_target` and changes nothing, and one that
# names the same group is the force of it.
# Catches: a role target that is read for the group named in `host_group`, or the reverse.
def test_a_role_naming_another_group_than_host_group_is_unknown_target() raises:
    var world = standing_farm()
    var before = world.state()
    assert_equal(
        refusal_of_force(world, _in(role_request("web", "1.0", "beta"), "alpha")), _R.RELEASES_REFUSAL_UNKNOWN_TARGET
    )
    assert_true(world.state().same(before))

    var same = force_at(world, _in(role_request("web", "1.0", "beta"), "beta"))

    assert_equal(same.targeted, 2)
    assert_equal(wanted(world, "alpha", "web").value().as_str(), "2.0")


# Proves: a `host_group` that is no group name is `invalid_request`, one no group has the name of or that does not list the package
# is `not_in_host_group`, and a package nothing defines is `unknown_service`; nothing changes.
# Catches: a group that is not found read as naming none, which would force every group.
def test_a_force_naming_a_group_that_does_not_list_the_package_is_refused() raises:
    var world = standing_farm()
    deploy_in(world, "gamma", "db", "1.0", 4)
    var before = world.state()
    assert_equal(
        refusal_of_force(world, _in(_force_of("web", "1.0", "web"), "Not A Group")), _R.RELEASES_REFUSAL_INVALID_REQUEST
    )
    assert_equal(
        refusal_of_force(world, _in(_force_of("web", "1.0", "web"), "nothing")), _R.RELEASES_REFUSAL_NOT_IN_HOST_GROUP
    )
    assert_equal(
        refusal_of_force(world, _in(_force_of("web", "1.0", "web"), "gamma")), _R.RELEASES_REFUSAL_NOT_IN_HOST_GROUP
    )
    assert_equal(
        refusal_of_force(world, _in(_force_of("db", "1.0", "db"), "alpha")), _R.RELEASES_REFUSAL_NOT_IN_HOST_GROUP
    )
    assert_equal(
        refusal_of_force(world, _force_of("nothing", "1.0", "nothing")), _R.RELEASES_REFUSAL_UNKNOWN_SERVICE
    )
    assert_true(world.state().same(before))


# Proves: the refusals a force makes before it reads a group are the ones it makes without groups: hostkeeper itself, a version that
# does not parse, a reason that is empty, a version with no registered digest, a fleet target that does not confirm the package, and
# no targets; and a version below the minimum version of one group refuses the whole force, though the other groups would take it.
# Nothing changes.
# Catches: a refusal for the first group reached that leaves the forces of the groups before it made.
def test_a_force_is_refused_for_every_group_when_it_is_refused_for_one() raises:
    var world = standing_farm()
    world.seed_min_version("beta", "web", "1.5")
    var before = world.state()

    assert_equal(refusal_of_force(world, _force_of("web", "1.0", "web")), _R.RELEASES_REFUSAL_BELOW_MIN_VERSION)
    assert_equal(refusal_of_force(world, _force_of("hostkeeper", "1.0", "web")), _R.RELEASES_REFUSAL_SELF_SERVICE)
    assert_equal(refusal_of_force(world, _force_of("web", "x.y", "web")), _R.RELEASES_REFUSAL_INVALID_REQUEST)
    var empty_reason = _force_of("web", "1.0", "web")
    empty_reason.reason = String(" ")
    assert_equal(refusal_of_force(world, empty_reason^), _R.RELEASES_REFUSAL_INVALID_REQUEST)
    assert_equal(refusal_of_force(world, _force_of("web", "1.7", "web")), _R.RELEASES_REFUSAL_NO_DIGEST)
    assert_equal(refusal_of_force(world, _force_of("web", "1.0", "db")), _R.RELEASES_REFUSAL_CONFIRM_MISMATCH)
    var none = _force_of("web", "1.0", "web")
    none._oneof0_case = 0
    assert_equal(refusal_of_force(world, none^), _R.RELEASES_REFUSAL_INVALID_REQUEST)
    assert_true(world.state().same(before))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
