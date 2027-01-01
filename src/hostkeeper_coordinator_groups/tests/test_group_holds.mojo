# =============================================================================
# test_group_holds.mojo -- the holds of a coordinator that holds host groups, and the odd edges of the calls beside them.
# =============================================================================
#
# Ports `a_hold_of_a_group_stops_that_group_only` of crates/hostkeeper-coordinator/src/group_calls_tests.rs. The other tests of
# the file are ported in test_group_rollouts.mojo, test_group_advance.mojo, test_group_assign.mojo and test_audit_list.mojo, but
# `hosts_name_their_group`, which reads `Hosts.Get` (H11), is not ported.
# Not Rust tests: the refusal of a role scope that names no group (also read from `holds_calls_tests.rs`'s grammar), the text a
# refusal writes, and the unhold that takes the same checks as the hold.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.operator import HoldRequest, HoldScope as ProtoScope, ServicesRefusal, UnholdRequest, WholeFleet

from hostkeeper_coordinator_fleet.testing import web_db_services

from hostkeeper_coordinator_groups.operator_host_groups import HostGroupsRefused
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, hold, unhold
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import NONE, SELF, World, packages_of

comptime _S = ServicesRefusal


def _role(name: String) -> Optional[ProtoScope]:
    return Optional[ProtoScope](ProtoScope(2, Optional[String](), Optional[String](name.copy()), Optional[WholeFleet]()))


def _host(id: String) -> Optional[ProtoScope]:
    return Optional[ProtoScope](ProtoScope(1, Optional[String](id.copy()), Optional[String](), Optional[WholeFleet]()))


def _held(mut world: World, service: String, scope: Optional[ProtoScope]) -> Int:
    try:
        _ = hold(world.rig.c, world.seams, caller(), HoldRequest(scope.copy(), service.copy(), String("looking")))
    except refused:
        return refused.number
    return NONE


def _released(mut world: World, service: String, scope: Optional[ProtoScope], reason: String = "done") -> Int:
    try:
        _ = unhold(world.rig.c, world.seams, caller(), UnholdRequest(scope.copy(), service.copy(), reason.copy()))
    except refused:
        return refused.number
    return NONE


def _on(*specs: String) -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    for spec in specs:
        var at = String(spec).find("@").or_else(-1)
        out.append((String(String(spec)[byte = 0:at]), String(String(spec)[byte = at + 1 :])))
    return out^


def _farm() raises -> World:
    """The groups `alpha`, which lists `web` and its config `cfg`, and `beta`, which lists `web`; `a1` and `a2` are of `alpha` and
    `b1` of `beta`."""
    var world = World()
    world.rig.c.core.services = web_db_services()
    _ = world.put("alpha", packages_of(SELF, "web", "cfg"))
    _ = world.put("beta", packages_of(SELF, "web"))
    world.host("a1", "alpha")
    world.host("a2", "alpha")
    world.host("b1", "beta")
    return world^


# Proves: a hold with a role scope that names a group holds that group's hosts of the package and no other group's: with 2.0
# desired in both groups, the held group's hosts are told nothing and the other group's host is ordered the update; a release of
# the hold orders them; a role that is no group is `unknown_host_group` and changes nothing; a hold of a package only a group
# lists is made.
# Catches: a hold of a role that holds no one, or the hosts of every group.
def test_a_hold_of_a_group_stops_that_group_only() raises:
    var world = _farm()
    world.deploy("", "web", "2.0", 2)
    var before = world.state()
    assert_equal(_held(world, "web", _role("nothing")), _S.SERVICES_REFUSAL_UNKNOWN_HOST_GROUP)
    assert_true(world.state().same(before))
    assert_equal(_held(world, "web", _role("alpha")), NONE)
    assert_equal(world.told("a1", _on("web@1.0", "cfg@1.0")), "")
    assert_equal(world.told("a2", _on("web@1.0", "cfg@1.0")), "")
    assert_equal(world.told("b1", _on("web@1.0")), "update web")
    assert_equal(_released(world, "web", _role("alpha")), NONE)
    assert_equal(world.told("a1", _on("web@1.0", "cfg@1.0")), "update web")
    assert_equal(_held(world, "cfg", _host("a2")), NONE)


# Proves: where groups are held, a role scope that breaks the name grammar is `invalid_request` and one that names no group
# `unknown_host_group` for a hold (an unhold of it is `not_held`, as of any role not held), and one that names a group is
# accepted; an unhold with a blank reason is `invalid_request`.
# Catches: a grammar failure answered as a crash or as a hold of nobody, or an unhold that skips what the hold checks.
def test_a_role_scope_is_a_group_where_groups_are_held_and_a_release_needs_a_reason() raises:
    var world = _farm()
    assert_equal(_held(world, "web", _role("Bad Name")), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    assert_equal(_held(world, "web", _role("gamma")), _S.SERVICES_REFUSAL_UNKNOWN_HOST_GROUP)
    assert_equal(_released(world, "web", _role("Bad Name")), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    assert_equal(_released(world, "web", _role("gamma")), _S.SERVICES_REFUSAL_NOT_HELD)
    assert_equal(_released(world, "web", _role("alpha")), _S.SERVICES_REFUSAL_NOT_HELD)
    assert_equal(_held(world, "web", _role("beta")), NONE)
    assert_equal(_released(world, "web", _role("beta"), "   "), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    assert_equal(_released(world, "web", _role("beta")), NONE)


# Proves: a refusal writes as its number, for a call of the operator's and for one of the host groups'.
# Catches: a refusal that writes nothing a failed test could show.
def test_a_refusal_writes_as_its_number() raises:
    assert_equal(String(OperatorRefused(7)), "refused 7")
    assert_equal(String(HostGroupsRefused(5)), "host groups refusal 5")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
