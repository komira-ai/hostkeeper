# =============================================================================
# test_group_force_marks.mojo -- what a force of a coordinator that holds host groups writes, ends and obeys.
# =============================================================================
#
# Ports of the second half of crates/hostkeeper-coordinator/src/group_force_tests.rs:
# a_set_in_a_group_ends_the_force_of_that_group_only, a_force_obeys_the_holds_of_a_group_and_clears_only_its_halt,
# a_force_of_a_package_only_a_group_lists_is_made, a_force_that_cannot_be_written_changes_nothing,
# a_force_naming_hosts_of_one_group_forces_that_group_alone, a_version_set_with_targets_is_forced_as_its_release and
# a_force_back_to_the_version_a_force_left_unmarks_it. The first half is in test_group_force_world.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import ForceRequest, ReleasesRefusal
from hostkeeper_proto.release import TargetList

from hostkeeper_wire import ServiceReply

from hostkeeper_coordinator_store.force import ForceTargets

from hostkeeper_coordinator_fleet.testing_forces import fleet_request, hosts_request
from hostkeeper_coordinator_fleet.testing_releases import targets

from hostkeeper_coordinator_groups.testing_assign import hold_on, scope_role
from hostkeeper_coordinator_groups.testing_ci import wanted
from hostkeeper_coordinator_groups.testing_farm import force_at, hosts_of, joined, refusal_of_force, skipped
from hostkeeper_coordinator_groups.testing_group_farm import (
    deploy_in,
    force_id,
    forced_text,
    group_of,
    host_in,
    marks_in,
    new_farm,
    order_of,
    pairs,
    seed_operator_halt,
    set_in,
    sorted_text,
    standing_farm,
    tell,
    tell_with,
)

comptime _R = ReleasesRefusal


def _in(var request: ForceRequest, group: String) -> ForceRequest:
    """`request`, made in the host group `group`."""
    request.host_group = group.copy()
    return request^


# Proves: a standing force of a group orders its host past the group's plan, and setting another version in that group ends it,
# audited `force_ended` naming the group, while the force of the other group stands.
# Catches: a force that is ended by a set in another group, or that stands for ever.
def test_a_set_in_a_group_ends_the_force_of_that_group_only() raises:
    var world = standing_farm()
    _ = force_at(world, fleet_request("web", "1.0", "web"))
    assert_true(Bool(marks_in(world, "alpha", "web").force))
    assert_true(Bool(marks_in(world, "beta", "web").force))
    var audited = len(world.audit())

    deploy_in(world, "alpha", "web", "3.0", 3)

    assert_false(Bool(marks_in(world, "alpha", "web").force))
    assert_true(Bool(marks_in(world, "beta", "web").force))
    var ended = List[String]()
    var seen = world.audit_after(audited)
    for i in range(len(seen)):
        if seen[i].action == "force_ended":
            ended.append(seen[i].host_group.value())
    assert_equal(joined(ended), "alpha")
    assert_equal(force_id(order_of(world, "a1", pairs(("web", "1.0")))), "")
    assert_true(Bool(order_of(world, "b1", pairs(("web", "2.0")))))


# Proves: a force skips the hosts a hold of the group's role holds, unless the call includes the held, and a force of a version
# below what a host runs marks the version left bad for every group while the group's halt is cleared with its own entry.
# Catches: a hold of a group that a force passes without being asked, or a halt of one group that a force of another clears.
def test_a_force_obeys_the_holds_of_a_group_and_clears_only_its_halt() raises:
    var world = standing_farm()
    hold_on(world, "web", scope_role("beta"))
    var skipped_all = force_at(world, _in(fleet_request("web", "1.0", "web"), "beta"))
    assert_equal(skipped_all.targeted, 0)
    assert_equal(sorted_text(skipped_all.held.copy()), "b1, b2")

    var included = _in(fleet_request("web", "1.0", "web", True), "beta")
    var answer = force_at(world, included^)
    assert_equal(answer.targeted, 2)
    var marked_in_beta = False
    for i in range(len(answer.entries)):
        if answer.entries[i].action == "mark_bad" and answer.entries[i].host_group.value() == "beta":
            marked_in_beta = True
    assert_true(marked_in_beta)

    seed_operator_halt(world, "alpha", "web", "2.0")
    var cleared = force_at(world, _in(fleet_request("web", "1.0", "web"), "beta"))
    for i in range(len(cleared.entries)):
        assert_true(cleared.entries[i].action != "clear_halt")
    assert_true(Bool(marks_in(world, "alpha", "web").halt))
    var lifted = force_at(world, _in(fleet_request("web", "1.0", "web"), "alpha"))
    var halts = List[String]()
    for i in range(len(lifted.entries)):
        if lifted.entries[i].action == "clear_halt":
            halts.append(lifted.entries[i].host_group.value())
    assert_equal(joined(halts), "alpha")


# Proves: a force of a package the rollout file does not define, which a group lists, is made as any other: its digest is the
# registered one and its hosts are those of the group that run it; and a target host of the group that does not run the package is
# skipped `unknown_target`.
# Catches: a force that needs the rollout file to know the package.
def test_a_force_of_a_package_only_a_group_lists_is_made() raises:
    var world = new_farm()
    group_of(world, "alpha", "cfg")
    host_in(world, "a1", "alpha")
    host_in(world, "a2", "alpha")
    deploy_in(world, "", "cfg", "1.0", 1)
    deploy_in(world, "", "cfg", "2.0", 2)
    assert_true(tell(world, "a1", pairs(("cfg", "2.0"))) == ServiceReply.nothing())
    assert_true(tell(world, "a2", List[Tuple[String, String]]()) == ServiceReply.nothing())

    var answer = force_at(world, hosts_request("cfg", "1.0", hosts_of("a1", "a2")))

    assert_equal(answer.targeted, 1)
    assert_equal(joined(skipped(answer)), "a2:unknown_target")
    var marked = marks_in(world, "alpha", "cfg")
    assert_true(marked.force.value().targets == ForceTargets.of_hosts(hosts_of("a1", "a2")))


# Proves: a force that cannot be written is refused `store_failed` and changes nothing: not the desired versions, not the marks of
# the groups, not the audit.
# Catches: a force made in memory that storage does not hold.
def test_a_force_that_cannot_be_written_changes_nothing() raises:
    var world = standing_farm()
    var before = world.state()
    world.rig.fake.fail()

    assert_equal(
        refusal_of_force(world, fleet_request("web", "1.0", "web")), _R.RELEASES_REFUSAL_STORE_FAILED
    )

    world.rig.fake.heal()
    assert_true(world.state().same(before))
    assert_equal(wanted(world, "alpha", "web").value().as_str(), "2.0")
    _ = force_at(world, fleet_request("web", "1.0", "web"))


# Proves: a force without `host_group` that names the hosts of one group forces that group alone, though another group lists the
# package; a group that holds marks of another package only is left as it is.
# Catches: a force of every group that lists the package, for the hosts of one.
def test_a_force_naming_hosts_of_one_group_forces_that_group_alone() raises:
    var world = standing_farm()
    world.seed_min_version("gamma", "db", "0.1")

    var answer = force_at(world, hosts_request("web", "1.0", hosts_of("b1", "b2")))

    assert_equal(answer.targeted, 2)
    assert_equal(wanted(world, "alpha", "web").value().as_str(), "2.0")
    assert_equal(wanted(world, "beta", "web").value().as_str(), "1.0")
    assert_equal(forced_text(world, "alpha"), "none")
    assert_equal(forced_text(world, "beta"), "b1, b2")


# Proves: a version set with targets is forced as its release: the force of a version no digest is registered for, which a set with
# targets kept the release of, is made and stands in the group's marks; a host whose daemon's installers are not read is skipped, as
# the picks say.
# Catches: a force of a version set with targets that is refused `no_digest`.
def test_a_version_set_with_targets_is_forced_as_its_release() raises:
    var world = new_farm()
    group_of(world, "alpha", "db")
    host_in(world, "a1", "alpha")
    _ = set_in(world, "", '{"service":"db","version":"2.0"}', Optional[Dict[String, TargetList]](targets("db")))
    assert_true(tell(world, "a1", pairs(("db", "1.0"))) == ServiceReply.nothing())

    var answer = force_at(world, _in(fleet_request("db", "2.0", "db"), "alpha"))

    assert_equal(joined(skipped(answer)), "a1:installer_dropped")
    assert_equal(marks_in(world, "alpha", "db").force.value().version.as_str(), "2.0")


# Proves: a force back to a version an earlier force left marks it good again, audited `unmark_bad` naming the group, and the
# group's force is the later one with a generation of its own.
# Catches: a version marked bad by a force that no later force can order again.
def test_a_force_back_to_the_version_a_force_left_unmarks_it() raises:
    var world = standing_farm()
    _ = force_at(world, _in(fleet_request("web", "1.0", "web"), "alpha"))
    var bad = world.ops().services.get("web").value().bad.copy()
    assert_equal(len(bad), 1)
    assert_equal(bad[0].as_str(), "2.0")

    var back = force_at(world, _in(fleet_request("web", "2.0", "web"), "alpha"))

    var entries = List[String]()
    for i in range(len(back.entries)):
        entries.append(String(back.entries[i].action, ":", back.entries[i].host_group.value()))
    assert_equal(joined(entries), "force:alpha, unmark_bad:alpha")
    assert_equal(len(world.ops().services.get("web").value().bad), 0)
    assert_equal(Int(marks_in(world, "alpha", "web").force.value().generation), 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
