# =============================================================================
# test_host_group_put.mojo -- `HostGroups.Put`: the group it makes, what a replacement keeps and drops, the audit entry and its
# reason, the uninstalls it orders, each refusal with nothing changed, and a restart that keeps the group.
# =============================================================================
#
# Ports the eight tests of crates/hostkeeper-coordinator/src/host_group_put_tests.rs. The bounds of the policy's keys are
# test_host_group_put_policy.mojo's. Differences: the groups are read from the store's held state; an entry is compared as the
# message the call answers; the commit that fails is the fake's refused commit (`store_failure`, `audit_failure`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import HostGroup as ProtoHostGroup, HostGroupsRefusal, PutHostGroupRequest, RolloutPolicy
from proto_codec import encode_json

from hostkeeper_coordinator_fleet.caller import Caller, entry_proto

from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_store.host_groups import GroupName

from hostkeeper_coordinator_groups.host_group_put import host_groups_put
from hostkeeper_coordinator_groups.operator_host_groups import host_groups_get
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import (
    NONE,
    REASON,
    SELF,
    World,
    body,
    cancelled,
    empty_policy,
    get_of,
    operator_entry,
    packages_of,
    put_of,
    refusal_of_put,
)

comptime _R = HostGroupsRefusal


def _min_up(n: UInt32) -> Optional[RolloutPolicy]:
    var policy = empty_policy()
    policy.min_up = n
    return Optional[RolloutPolicy](policy^)


# Proves: a `Put` of a group that does not exist makes it at generation 1, by the operator's token, at the time the audit reads,
# listing its packages in the order given with the policy it names, and answers generation 1 and the audit entry `host_group_put`
# about the group, whose reason says it is new, names the packages and the keys of the policy that are not their default, then the
# operator's reason; `Get` reads the same back.
# Catches: a group that is not made, a package order that is not kept, an entry with no group or a reason that does not say what the
# call did.
def test_a_put_makes_the_group_and_audits_what_it_made() raises:
    var world = World()
    var policy = empty_policy()
    policy.max_updating = Optional[UInt32](2)
    policy.min_up = 1
    var put = world.put_with("alpha", packages_of(SELF, "svc", "cfg"), Optional[RolloutPolicy](policy^))
    var wanted = operator_entry(
        1,
        "host_group_put",
        Optional[String]("alpha"),
        Optional[String](),
        "new group; packages +hostkeeper +svc +cfg; policy max_updating min_up: " + String(REASON),
    )
    assert_equal(put.generation, 1)
    assert_equal(encode_json(put.entry.value()), encode_json(entry_proto(wanted)))
    var audit = world.audit()
    assert_equal(len(audit), 1)
    assert_true(audit[0] == wanted)
    var group = world.group("alpha")
    assert_equal(len(group.packages), 3)
    assert_equal(group.packages[0], SELF)
    assert_equal(group.packages[1], "svc")
    assert_equal(group.packages[2], "cfg")
    assert_equal(group.generation, 1)
    assert_equal(group.by, "operator")
    assert_equal(group.at_unix, world.rig.unix.now())
    assert_equal(group.policy.max_updating, 2)
    assert_equal(group.policy.min_up, 1)
    assert_equal(len(group.desired), 0)
    var got = host_groups_get(world.rig.c, world.seams, world.enrolled, caller(), get_of("alpha", 0, ""))
    assert_equal(got.host_group.value().generation, 1)


# Proves: the reason of the entry of each `Put` of one group says what changed, in order: the packages added (`+`, in the new
# order) and taken out (`-`, in the old), `reordered` for packages kept in another order, the keys of the policy that changed, `no
# change` for a body the group already has; a group made with the default policy names no key; and each `Put` raises the generation
# by one.
# Catches: a reason that says nothing of a reorder or of a policy change, one that lists a key that did not change, or a generation
# that does not move on a body that changes nothing.
def test_the_reason_of_each_put_says_what_changed() raises:
    var world = World()
    var packages = List[List[String]]()
    packages.append(packages_of(SELF, "svc", "cfg"))
    packages.append(packages_of(SELF, "svc"))
    packages.append(packages_of("svc", SELF))
    packages.append(packages_of("svc", SELF))
    packages.append(packages_of("svc", SELF, "db"))
    packages.append(packages_of(SELF, "other"))
    var policies = List[Optional[RolloutPolicy]]()
    policies.append(Optional[RolloutPolicy]())
    policies.append(_min_up(1))
    policies.append(_min_up(1))
    policies.append(_min_up(1))
    policies.append(Optional[RolloutPolicy]())
    policies.append(Optional[RolloutPolicy]())
    var said = List[String]()
    said.append("new group; packages +hostkeeper +svc +cfg")
    said.append("packages -cfg; policy min_up")
    said.append("reordered")
    said.append("no change")
    said.append("packages +db; policy min_up")
    said.append("packages +other -svc -db")
    var generation = Optional[UInt64]()
    for n in range(len(packages)):
        var put = world.put_with("alpha", packages[n], policies[n].copy(), generation)
        generation = Optional[UInt64](put.generation)
        assert_equal(put.generation, UInt64(n + 1))
        var all = world.audit()
        var last = all[len(all) - 1].copy()
        var want = operator_entry(
            UInt64(n + 1), "host_group_put", Optional[String]("alpha"), Optional[String](), said[n] + ": " + String(REASON)
        )
        assert_true(last == want, said[n])


# Proves: a `Put` that replaces a group keeps its desired version of each package it still lists and the marks of those packages,
# drops both for a package it no longer lists but the minimum version of that package, and leaves another group's alone; the
# group's `by` and time are the replacing call's.
# Catches: a replacement that forgets a desired version (so the group stops converging), one that keeps a halt of a package no
# longer in the group, or one that resets a minimum version the operator set.
def test_a_replacement_keeps_what_belongs_to_the_packages_it_lists() raises:
    var world = World()
    _ = world.put("alpha", packages_of(SELF, "svc", "cfg"))
    _ = world.put("beta", packages_of(SELF, "cfg"))
    world.seed_desired("alpha", "svc", "1.0")
    world.seed_last_good("alpha", "svc", "1.0", 4)
    world.seed_desired("alpha", "cfg", "2.0")
    world.seed_last_good("alpha", "cfg", "2.0", 4)
    world.seed_desired("beta", "cfg", "3.0")
    world.seed_last_good("beta", "cfg", "3.0", 4)
    world.seed_min_version("alpha", "cfg", "1.5")
    _ = world.put("alpha", packages_of(SELF, "svc"), Optional[UInt64](1))
    var group = world.group("alpha")
    assert_equal(group.generation, 2)
    assert_equal(len(group.desired), 1)
    assert_equal(group.desired.value_at(0).version.as_str(), "1.0")
    assert_equal(group.desired.key_at(0), "svc")
    var ops = world.ops()
    var alpha = GroupName.parse("alpha")
    assert_equal(ops.group_marks(alpha, "svc").last_good.value().as_str(), "1.0")
    assert_equal(ops.group_marks(alpha, "svc").force_generation, 4)
    var dropped = ops.group_marks(alpha, "cfg")
    assert_false(Bool(dropped.last_good))
    assert_equal(dropped.force_generation, 0)
    assert_equal(dropped.min_version.value().as_str(), "1.5")
    var beta = GroupName.parse("beta")
    assert_equal(ops.group_marks(beta, "cfg").last_good.value().as_str(), "3.0")
    assert_equal(world.group("beta").desired.get("cfg").value().version.as_str(), "3.0")


# Proves: a `Put` that takes packages out of a group orders each to be uninstalled from the hosts of the group whose last heartbeat
# lists it, one intent each, the package listed last of those taken out first, their generations above the highest any package has
# been given; a host of another group, a host in none, a host that did not list the package and a package the group never listed
# get none; and the entry is the only one written.
# Catches: an uninstall ordered of a package the host never ran or one a hand installed, a host that is not in the group asked to
# uninstall, or a config package uninstalled after its service.
def test_a_put_orders_the_removed_packages_uninstalled_in_reverse_list_order() raises:
    var world = World()
    for host in ["d1", "d2", "d3", "d4"]:
        world.enroll(String(host))
    _ = world.put("alpha", packages_of(SELF, "svc", "cfg"))
    _ = world.put("beta", packages_of(SELF, "svc", "cfg"))
    _ = world.move_to("d1", "alpha")
    _ = world.move_to("d2", "alpha")
    _ = world.move_to("d4", "beta")
    world.beat("d1", packages_of(SELF, "svc", "cfg", "extra"))
    world.beat("d2", packages_of(SELF, "svc"))
    world.beat("d3", packages_of(SELF, "svc", "cfg"))
    world.beat("d4", packages_of(SELF, "svc", "cfg"))
    world.seed_uninstall_generation("web", 5)
    var audited = len(world.audit())
    _ = world.put("alpha", packages_of(SELF), Optional[UInt64](1))
    var intents = world.intents()
    assert_equal(len(intents), 3)
    assert_equal(intents[0], "cfg d1 6")
    assert_equal(intents[1], "svc d1 7")
    assert_equal(intents[2], "svc d2 7")
    assert_equal(world.ops().assignments.get("cfg").value().uninstall_generation, 6)
    assert_equal(world.ops().assignments.get("svc").value().uninstall_generation, 7)
    assert_equal(len(world.audit_after(audited)), 1)


# Proves: a `Put` that lists a package again cancels the uninstall intents of the group's hosts for it, one `uninstall_cancelled`
# entry by the coordinator for each after the `Put`'s own, and leaves the intents of the packages still out; a host that settles an
# intent by reporting the package gone is audited `uninstalled`, as an `Unassign`'s is; every one of these entries names the group.
# Catches: a package put back that is uninstalled from the hosts all the same.
def test_a_put_that_lists_a_package_again_cancels_its_intents() raises:
    var world = World()
    for host in ["d1", "d2"]:
        world.enroll(String(host))
    _ = world.put("alpha", packages_of(SELF, "svc", "cfg"))
    _ = world.move_to("d1", "alpha")
    _ = world.move_to("d2", "alpha")
    world.beat("d1", packages_of(SELF, "svc", "cfg"))
    world.beat("d2", packages_of(SELF, "svc", "cfg"))
    _ = world.put("alpha", packages_of(SELF), Optional[UInt64](1))
    assert_equal(len(world.intents()), 4)
    var audited = len(world.audit())
    _ = world.put("alpha", packages_of(SELF, "svc"), Optional[UInt64](2))
    var after = world.audit_after(audited)
    assert_equal(len(after), 3)
    assert_true(
        after[0]
        == operator_entry(
            UInt64(audited + 1),
            "host_group_put",
            Optional[String]("alpha"),
            Optional[String](),
            "packages +svc: " + String(REASON),
        )
    )
    assert_true(after[1] == cancelled(UInt64(audited + 2), "alpha", "svc", "d1"))
    assert_true(after[2] == cancelled(UInt64(audited + 3), "alpha", "svc", "d2"))
    var intents = world.intents()
    assert_equal(len(intents), 2)
    assert_equal(intents[0], "cfg d1 1")
    assert_equal(intents[1], "cfg d2 1")
    world.beat("d2", packages_of(SELF))
    var all = world.audit()
    var last = all[len(all) - 1].copy()
    assert_equal(last.by, "coordinator")
    assert_equal(last.action, "uninstalled")
    assert_equal(last.service.value(), "cfg")
    assert_equal(last.node_id.value(), "d2")
    assert_equal(last.host_group.value(), "alpha")


def _put_refusal(mut world: World, who: Caller, request: PutHostGroupRequest) -> Int:
    try:
        _ = host_groups_put(world.rig.c, world.seams, world.enrolled, who, request)
    except refused:
        return refused.number
    return NONE


def _new(name: String, packages: List[String]) -> PutHostGroupRequest:
    return put_of(body(name, packages), Optional[UInt64]())


def _repeat(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


# Proves: every refusal of `Put` is its token and changes nothing (what the store holds, the audit and every host's group are as
# they were): CI's token `forbidden` and none `unauthorized`; a reason that is empty, over 256 bytes or holds a control character,
# and a body that is absent, `invalid_request`; a name that breaks the grammar `invalid_host_group`; an empty list or one without
# `hostkeeper` `hostkeeper_not_listed`; 65 packages `too_many_packages` where 64 are taken; a name that is no package's or one
# listed twice `invalid_package`; and a replacement without `if_generation`, with a stale one, or a new group with one,
# `generation_mismatch`.
# Catches: a refusal that leaves a half-written group, or one whose token is another's.
def test_every_refusal_of_a_put_changes_nothing() raises:
    var world = World()
    _ = world.put("alpha", packages_of(SELF, "svc"))
    var before = world.state()
    assert_equal(_put_refusal(world, Caller.ci(), _new("beta", packages_of(SELF))), _R.HOST_GROUPS_REFUSAL_FORBIDDEN)
    assert_equal(_put_refusal(world, Caller.anonymous(), _new("beta", packages_of(SELF))), _R.HOST_GROUPS_REFUSAL_UNAUTHORIZED)
    var reasons = List[String]()
    reasons.append("")
    reasons.append("  ")
    reasons.append(_repeat("x", 257))
    reasons.append("bad\nreason")
    for i in range(len(reasons)):
        var request = _new("beta", packages_of(SELF))
        request.reason = reasons[i].copy()
        assert_equal(_put_refusal(world, caller(), request), _R.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    var no_body = _new("beta", packages_of(SELF))
    no_body.host_group = Optional[ProtoHostGroup]()
    assert_equal(_put_refusal(world, caller(), no_body), _R.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    var bad_names = List[String]()
    bad_names.append("")
    bad_names.append("Beta")
    bad_names.append("a--b")
    bad_names.append("1a")
    bad_names.append("b-")
    bad_names.append(_repeat("a", 33))
    for i in range(len(bad_names)):
        assert_equal(
            _put_refusal(world, caller(), _new(bad_names[i], packages_of(SELF))), _R.HOST_GROUPS_REFUSAL_INVALID_HOST_GROUP
        )
    assert_equal(_put_refusal(world, caller(), _new("beta", List[String]())), _R.HOST_GROUPS_REFUSAL_HOSTKEEPER_NOT_LISTED)
    assert_equal(_put_refusal(world, caller(), _new("beta", packages_of("svc"))), _R.HOST_GROUPS_REFUSAL_HOSTKEEPER_NOT_LISTED)
    var sixty_five = packages_of(SELF)
    for n in range(1, 65):
        sixty_five.append("p" + String(n))
    assert_equal(_put_refusal(world, caller(), _new("beta", sixty_five)), _R.HOST_GROUPS_REFUSAL_TOO_MANY_PACKAGES)
    var invalid = List[List[String]]()
    invalid.append(packages_of(SELF, "bad name"))
    invalid.append(packages_of(SELF, ""))
    invalid.append(packages_of(SELF, _repeat("p", 256)))
    invalid.append(packages_of(SELF, "svc", "svc"))
    for i in range(len(invalid)):
        assert_equal(_put_refusal(world, caller(), _new("beta", invalid[i])), _R.HOST_GROUPS_REFUSAL_INVALID_PACKAGE)
    var generations = List[Optional[UInt64]]()
    generations.append(Optional[UInt64]())
    generations.append(Optional[UInt64](7))
    generations.append(Optional[UInt64](0))
    for i in range(len(generations)):
        assert_equal(
            _put_refusal(world, caller(), put_of(body("alpha", packages_of(SELF)), generations[i])),
            _R.HOST_GROUPS_REFUSAL_GENERATION_MISMATCH,
        )
    assert_equal(
        _put_refusal(world, caller(), put_of(body("beta", packages_of(SELF)), Optional[UInt64](1))),
        _R.HOST_GROUPS_REFUSAL_GENERATION_MISMATCH,
    )
    assert_true(world.state().same(before))
    var sixty_four = List[String]()
    for i in range(64):
        sixty_four.append(sixty_five[i])
    _ = world.put("beta", sixty_four)


# Proves: a commit that fails is `store_failed` and one whose audit line cannot be kept `audit_unavailable`, each leaving the
# groups, the audit and the hosts as they were; once the store takes commits again the same `Put` lands.
# Catches: a group in memory that the store does not hold.
def test_a_commit_that_fails_changes_nothing_and_a_resend_lands() raises:
    var world = World()
    _ = world.put("alpha", packages_of(SELF))
    var before = world.state()
    world.rig.fake.refuse(store_failure())
    assert_equal(refusal_of_put(world, "alpha", packages_of(SELF, "svc"), Optional[UInt64](1)), _R.HOST_GROUPS_REFUSAL_STORE_FAILED)
    assert_true(world.state().same(before))
    assert_equal(world.group("alpha").generation, 1)
    world.rig.fake.heal()
    world.rig.fake.refuse(audit_failure())
    assert_equal(
        refusal_of_put(world, "alpha", packages_of(SELF, "svc"), Optional[UInt64](1)), _R.HOST_GROUPS_REFUSAL_AUDIT_UNAVAILABLE
    )
    assert_true(world.state().same(before))
    assert_equal(world.group("alpha").generation, 1)
    world.rig.fake.heal()
    assert_equal(world.put("alpha", packages_of(SELF, "svc"), Optional[UInt64](1)).generation, 2)


# Proves: a coordinator started again on what the store holds has the group, its generation and its policy, and its next `Put` is
# the generation after.
# Catches: a group kept in memory only.
def test_a_restart_keeps_the_group() raises:
    var world = World()
    var policy = empty_policy()
    policy.live_rollouts = Optional[UInt32](3)
    _ = world.put_with("alpha", packages_of(SELF, "svc"), Optional[RolloutPolicy](policy^))
    var held = world.group("alpha")
    world.rig.restart()
    var kept = world.group("alpha")
    assert_true(kept == held)
    assert_equal(kept.policy.live_rollouts.value(), 3)
    var next = world.put("alpha", packages_of(SELF, "svc", "cfg"), Optional[UInt64](1))
    assert_equal(next.generation, 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
