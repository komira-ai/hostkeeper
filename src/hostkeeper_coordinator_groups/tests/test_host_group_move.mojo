# =============================================================================
# test_host_group_move.mojo -- `HostGroups.Move`: the host's record, the uninstalls ordered and the intents cancelled, the audit
# entry, the host's node in the fleet, a second move, and each refusal and failure with nothing changed.
# =============================================================================
#
# Ports twelve of the thirteen tests of crates/hostkeeper-coordinator/src/host_group_move_tests.rs. Not ported:
# `a_record_that_fails_to_read_or_write_changes_nothing` as its table of six steps of the Rust enrollment's records (the read of the
# host, the lock, the read, the deny row, the commit): the port has the two steps its seam has, the read and the write, in
# `a_record_that_fails_to_read_or_write_changes_nothing`. Differences: the host's whole record (`pb::Host`) is the
# `EnrolledHost` of the seam, so the facts generation field of the record is not compared (moving_facts is tested with the
# facts); the group a host moves from is written as `alpha <- ` text by the world's `membership`; the commit that fails is the
# fake's refused commit; the host a move is refused for is `d2`, denied. Not a Rust test: `a_change_that_cannot_be_opened_puts_the_hosts_record_back`
# (the begin of the operations state's change that fails, which the Rust files backend reports as the same `store_failed`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import HostGroupsRefusal, MoveHostRequest
from proto_codec import encode_json
from hostkeeper_wire import HostId

from hostkeeper_coordinator_fleet.caller import Caller, entry_proto

from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_store.maintenance_runs import Step

from hostkeeper_coordinator_groups.host_move import host_groups_move
from hostkeeper_coordinator_groups.seams import NoEnrollment
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import (
    NONE,
    REASON,
    SELF,
    World,
    cancelled,
    move_of,
    operator_entry,
    packages_of,
    refusal_of_move,
)

comptime _R = HostGroupsRefusal


def _refusal(mut world: World, who: Caller, request: MoveHostRequest) -> Int:
    try:
        _ = host_groups_move(world.rig.c, world.seams, world.enrolled, who, request)
    except refused:
        return refused.number
    return NONE


def _role_of(world: World, host: String) raises -> String:
    """The role the fleet records for the host `host`."""
    return world.rig.c.core.fleet_state().fleet.node(HostId.parse(host)).value().role


def _has_node(world: World, host: String) raises -> Bool:
    return Bool(world.rig.c.core.fleet_state().fleet.node(HostId.parse(host)))


# Proves: a host in no group moves into one: the answer names no group it came from, the audit entry is `host_move` about the host
# and the new group with the reason `into alpha: ...`, the host's record names the new group and the empty group it moves from (so
# it is moving); no intent is written for a host with no group to leave.
# Catches: a record whose move is not marked, or a record field written that nothing reads.
def test_a_host_in_no_group_moves_into_its_first() raises:
    var world = World()
    world.enroll("d1")
    _ = world.put("alpha", packages_of(SELF, "svc"))
    world.beat("d1", packages_of(SELF, "svc"))
    var audited = len(world.audit())
    var moved = world.move_to("d1", "alpha")
    var wanted = operator_entry(
        UInt64(audited + 1), "host_move", Optional[String]("alpha"), Optional[String]("d1"), "into alpha: " + String(REASON)
    )
    assert_equal(encode_json(moved.entry.value()), encode_json(entry_proto(wanted)))
    assert_equal(moved.from_host_group, "")
    var after = world.audit_after(audited)
    assert_equal(len(after), 1)
    assert_true(after[0] == wanted)
    assert_equal(world.membership("d1"), "alpha <- ")
    assert_equal(len(world.intents()), 0)


# Proves: a host moved from one group to another is ordered to uninstall the packages of the old group it listed at its last
# heartbeat that the new group does not list, the one listed last first, none of a package both groups list nor of one it ran that
# the old group never listed; the entry says `from alpha to beta`, the answer names `alpha`, and the host's record names `alpha` as
# the group it moves from; the host's node in the fleet is placed in `beta`.
# Catches: a package both groups list uninstalled and installed again, a hand-installed package ordered off the host, or a config
# package uninstalled after the service it configures.
def test_a_move_orders_the_uninstall_of_what_the_new_group_does_not_list() raises:
    var world = World()
    world.enroll("d1")
    _ = world.put("alpha", packages_of(SELF, "svc", "cfg", "shared"))
    _ = world.put("beta", packages_of(SELF, "shared", "fresh"))
    _ = world.move_to("d1", "alpha")
    world.beat("d1", packages_of(SELF, "svc", "cfg", "shared", "extra"))
    var audited = len(world.audit())
    var moved = world.move_to("d1", "beta")
    assert_equal(moved.from_host_group, "alpha")
    var after = world.audit_after(audited)
    assert_equal(len(after), 1)
    assert_true(
        after[0]
        == operator_entry(
            UInt64(audited + 1),
            "host_move",
            Optional[String]("beta"),
            Optional[String]("d1"),
            "from alpha to beta: " + String(REASON),
        )
    )
    assert_equal(world.membership("d1"), "beta <- alpha")
    var intents = world.intents()
    assert_equal(len(intents), 2)
    assert_equal(intents[0], "cfg d1 1")
    assert_equal(intents[1], "svc d1 2")
    assert_equal(_role_of(world, "d1"), "beta")


# Proves: a second move replaces the target: the host's record names the group it was moved into by the first as the group it moves
# from, the intents the first wrote for packages the third group lists are cancelled (one `uninstall_cancelled` entry each, after
# the move's), the intents for packages of the second group the third does not list are ordered above every generation given, and
# the ones for packages neither lists stay.
# Catches: a host moved on that still uninstalls what its new group lists.
def test_a_second_move_cancels_the_intents_of_what_the_new_group_lists() raises:
    var world = World()
    world.enroll("d1")
    _ = world.put("alpha", packages_of(SELF, "svc", "cfg", "shared"))
    _ = world.put("beta", packages_of(SELF, "shared", "fresh"))
    _ = world.put("gamma", packages_of(SELF, "svc"))
    _ = world.move_to("d1", "alpha")
    world.beat("d1", packages_of(SELF, "svc", "cfg", "shared", "fresh"))
    _ = world.move_to("d1", "beta")
    var first = world.intents()
    assert_equal(len(first), 2)
    assert_equal(first[0], "cfg d1 1")
    assert_equal(first[1], "svc d1 2")
    var audited = len(world.audit())
    var moved = world.move_to("d1", "gamma")
    assert_equal(moved.from_host_group, "beta")
    assert_equal(world.membership("d1"), "gamma <- beta")
    var after = world.audit_after(audited)
    assert_equal(len(after), 2)
    assert_true(
        after[0]
        == operator_entry(
            UInt64(audited + 1),
            "host_move",
            Optional[String]("gamma"),
            Optional[String]("d1"),
            "from beta to gamma: " + String(REASON),
        )
    )
    assert_true(after[1] == cancelled(UInt64(audited + 2), "gamma", "svc", "d1"))
    var intents = world.intents()
    assert_equal(len(intents), 3)
    assert_equal(intents[0], "cfg d1 1")
    assert_equal(intents[1], "fresh d1 3")
    assert_equal(intents[2], "shared d1 4")


# Proves: a host the fleet has not heard from is moved all the same (its record changes, no intent is written, no node is made), and
# a host that is moved while another is not heard from leaves the other's group alone.
# Catches: a move that needs a heartbeat, or one that makes a node of a host that never spoke.
def test_a_host_never_heard_from_is_moved_without_a_node() raises:
    var world = World()
    world.enroll("d1")
    world.enroll("d2")
    _ = world.put("alpha", packages_of(SELF))
    _ = world.move_to("d1", "alpha")
    assert_equal(world.membership("d1"), "alpha <- ")
    assert_equal(world.membership("d2"), "")
    assert_false(_has_node(world, "d1"))


def _bad_requests() -> List[MoveHostRequest]:
    var out = List[MoveHostRequest]()
    out.append(move_of("", "alpha"))
    out.append(move_of("Bad_Id", "alpha"))
    out.append(move_of("d1", "Alpha"))
    var empty = move_of("d1", "alpha")
    empty.reason = String()
    out.append(empty^)
    var long = move_of("d1", "alpha")
    for _ in range(257):
        long.reason += "x"
    out.append(long^)
    var control = move_of("d1", "alpha")
    control.reason = "a\nb"
    out.append(control^)
    return out^


# Proves: every refusal of `Move` is its token and changes nothing (the store, the audit and every host's group are as they were):
# CI's token `forbidden` and none `unauthorized`; a node id or a group name that breaks its grammar and a reason that is empty, too
# long or holds a control character `invalid_request`; a host never enrolled, a host denied and any host of a coordinator without
# enrollment `unknown_host`; a group not held `unknown_host_group`; the group the host is in `same_host_group`.
# Catches: a refusal that writes the host's record, or reports another token.
def test_every_refusal_of_a_move_changes_nothing() raises:
    var world = World()
    world.enroll("d1")
    world.enroll("d2")
    _ = world.put("alpha", packages_of(SELF))
    _ = world.move_to("d1", "alpha")
    world.enrolled.deny("d2")
    var before = world.state()
    assert_equal(_refusal(world, Caller.ci(), move_of("d1", "alpha")), _R.HOST_GROUPS_REFUSAL_FORBIDDEN)
    assert_equal(_refusal(world, Caller.anonymous(), move_of("d1", "alpha")), _R.HOST_GROUPS_REFUSAL_UNAUTHORIZED)
    var bad = _bad_requests()
    for i in range(len(bad)):
        assert_equal(_refusal(world, caller(), bad[i]), _R.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    for host in ["ghost", "d2"]:
        assert_equal(_refusal(world, caller(), move_of(String(host), "alpha")), _R.HOST_GROUPS_REFUSAL_UNKNOWN_HOST)
    assert_equal(_refusal(world, caller(), move_of("d1", "nowhere")), _R.HOST_GROUPS_REFUSAL_UNKNOWN_HOST_GROUP)
    assert_equal(_refusal(world, caller(), move_of("d1", "alpha")), _R.HOST_GROUPS_REFUSAL_SAME_HOST_GROUP)
    assert_equal(_refusal(world, caller(), move_of("d1", "all")), _R.HOST_GROUPS_REFUSAL_UNKNOWN_HOST_GROUP)
    assert_equal(_refusal(world, caller(), move_of("d3", "")), _R.HOST_GROUPS_REFUSAL_UNKNOWN_HOST)
    assert_true(world.state().same(before))
    var none = NoEnrollment()
    var refused = NONE
    try:
        _ = host_groups_move(world.rig.c, world.seams, none, caller(), move_of("d1", "alpha"))
    except e:
        refused = e.number
    assert_equal(refused, _R.HOST_GROUPS_REFUSAL_UNKNOWN_HOST)


# Proves: a commit that fails after the host's record was written is `store_failed`, and one whose audit line cannot be kept
# `audit_unavailable`, and either puts the host's old record back: the group and the move it had, the intents and the audit as they
# were; once the store takes commits again the same move lands.
# Catches: a host left in a group no audit line says it was moved to.
def test_a_commit_that_fails_puts_the_hosts_record_back() raises:
    var world = World()
    world.enroll("d1")
    _ = world.put("alpha", packages_of(SELF, "svc"))
    _ = world.put("beta", packages_of(SELF))
    _ = world.move_to("d1", "alpha")
    # The host is behind alpha's version of `svc`, so its move is not over at its heartbeat.
    world.deploy("alpha", "svc", "2.0", 1)
    world.beat("d1", packages_of(SELF, "svc"))
    var before = world.state()
    world.rig.fake.refuse(store_failure())
    assert_equal(refusal_of_move(world, "d1", "beta"), _R.HOST_GROUPS_REFUSAL_STORE_FAILED)
    assert_true(world.state().same(before))
    assert_equal(world.membership("d1"), "alpha <- ")
    world.rig.fake.heal()
    world.rig.fake.refuse(audit_failure())
    assert_equal(refusal_of_move(world, "d1", "beta"), _R.HOST_GROUPS_REFUSAL_AUDIT_UNAVAILABLE)
    assert_true(world.state().same(before))
    assert_equal(world.membership("d1"), "alpha <- ")
    world.rig.fake.heal()
    _ = world.move_to("d1", "beta")
    assert_equal(world.membership("d1"), "beta <- alpha")


# Proves: a change of the operations state that cannot be opened is `store_failed`, and puts the host's record back: the group and
# the move it had, the intents and the audit as they were; once the store opens changes again the same move lands.
# Catches: a host left in a group the operations state never heard of.
def test_a_change_that_cannot_be_opened_puts_the_hosts_record_back() raises:
    var world = World()
    world.enroll("d1")
    _ = world.put("alpha", packages_of(SELF, "svc"))
    _ = world.put("beta", packages_of(SELF))
    _ = world.move_to("d1", "alpha")
    var before = world.state()
    world.rig.fake.refuse_begin(store_failure())
    assert_equal(refusal_of_move(world, "d1", "beta"), _R.HOST_GROUPS_REFUSAL_STORE_FAILED)
    assert_true(world.state().same(before))
    assert_equal(world.membership("d1"), "alpha <- ")
    world.rig.fake.heal()
    _ = world.move_to("d1", "beta")
    assert_equal(world.membership("d1"), "beta <- alpha")


# Proves: when the old record cannot be written back either, the call is still refused with the token of the commit that failed, and
# the host stays in the group it was moved to.
# Catches: a refusal that hides the failure of the commit behind the failure of the rollback.
def test_a_record_that_cannot_be_put_back_leaves_the_host_where_it_was_moved() raises:
    var world = World()
    world.enroll("d1")
    _ = world.put("alpha", packages_of(SELF))
    _ = world.put("beta", packages_of(SELF))
    _ = world.move_to("d1", "alpha")
    world.rig.fake.refuse(audit_failure())
    # The write of the move succeeds, and the write back is the next, which fails.
    world.enrolled.break_writes_after(1)
    assert_equal(refusal_of_move(world, "d1", "beta"), _R.HOST_GROUPS_REFUSAL_AUDIT_UNAVAILABLE)
    world.enrolled.mend()
    assert_equal(world.membership("d1"), "beta <- alpha")


# Proves: a record that cannot be read or written is `store_failed`, and nothing of the host or of the operations state changes.
# Catches: a failed read taken for a host that is not enrolled.
def test_a_record_that_fails_to_read_or_write_changes_nothing() raises:
    var world = World()
    world.enroll("d1")
    _ = world.put("alpha", packages_of(SELF))
    _ = world.put("beta", packages_of(SELF))
    _ = world.move_to("d1", "alpha")
    var before = world.state()
    world.enrolled.break_reads()
    assert_equal(refusal_of_move(world, "d1", "beta"), _R.HOST_GROUPS_REFUSAL_STORE_FAILED)
    world.enrolled.mend()
    world.enrolled.break_writes()
    assert_equal(refusal_of_move(world, "d1", "beta"), _R.HOST_GROUPS_REFUSAL_STORE_FAILED)
    world.enrolled.mend()
    assert_true(world.state().same(before))


# Proves: a move with an empty group takes a host out of its group into none: the answer names the group it left, the audit entry
# is `host_move` about the host with no group and the reason `from alpha to no group: ...`, the record has no group and no move
# under way, the host's node is placed in no group, no uninstall is ordered (the host keeps what it runs), and the move under way
# into alpha is dropped.
# Catches: a host left moving into a group it left, an unassigned host ordered an uninstall, or an audit entry that names a group.
def test_a_move_to_no_group_leaves_the_host_unassigned_and_orders_no_uninstall() raises:
    var world = World()
    world.enroll("d1")
    _ = world.put("alpha", packages_of(SELF, "svc", "cfg"))
    _ = world.move_to("d1", "alpha")
    world.beat("d1", packages_of(SELF, "svc", "cfg", "extra"))
    var audited = len(world.audit())
    var moved = world.move_to("d1", "")
    assert_equal(moved.from_host_group, "alpha")
    var after = world.audit_after(audited)
    assert_equal(len(after), 1)
    assert_true(
        after[0]
        == operator_entry(
            UInt64(audited + 1),
            "host_move",
            Optional[String](),
            Optional[String]("d1"),
            "from alpha to no group: " + String(REASON),
        )
    )
    assert_equal(world.membership("d1"), "")
    assert_equal(len(world.intents()), 0)
    assert_equal(_role_of(world, "d1"), "")
    assert_false(world.rig.c.core.fleet_state().fleet.is_moving(HostId.parse("d1")))


# Proves: a move to no group drops the uninstall intents an earlier move left for the host, one `uninstall_cancelled` entry naming
# no group each after the move's, so an unassigned host is ordered nothing.
# Catches: an unassigned host that is still ordered an uninstall from an earlier move.
def test_a_move_to_no_group_cancels_the_uninstalls_an_earlier_move_left() raises:
    var world = World()
    world.enroll("d1")
    _ = world.put("alpha", packages_of(SELF, "svc", "cfg"))
    _ = world.put("beta", packages_of(SELF))
    _ = world.move_to("d1", "alpha")
    world.beat("d1", packages_of(SELF, "svc", "cfg"))
    _ = world.move_to("d1", "beta")
    assert_equal(len(world.intents()), 2)
    var audited = len(world.audit())
    _ = world.move_to("d1", "")
    var after = world.audit_after(audited)
    assert_equal(len(after), 3)
    assert_true(
        after[0]
        == operator_entry(
            UInt64(audited + 1),
            "host_move",
            Optional[String](),
            Optional[String]("d1"),
            "from beta to no group: " + String(REASON),
        )
    )
    var first = cancelled(UInt64(audited + 2), "", "cfg", "d1")
    first.host_group = Optional[String]()
    var second = cancelled(UInt64(audited + 3), "", "svc", "d1")
    second.host_group = Optional[String]()
    assert_true(after[1] == first)
    assert_true(after[2] == second)
    assert_equal(len(world.intents()), 0)


# Proves: a host in no group is refused a move to none as `same_host_group`, and a move from none into a group orders no uninstall.
# Catches: an audit entry for a move that changes nothing, or an uninstall ordered for a host that was in no group.
def test_a_host_in_no_group_is_refused_a_move_to_none_and_moves_in_without_uninstalls() raises:
    var world = World()
    world.enroll("d1")
    _ = world.put("alpha", packages_of(SELF, "svc"))
    assert_equal(refusal_of_move(world, "d1", ""), _R.HOST_GROUPS_REFUSAL_SAME_HOST_GROUP)
    world.beat("d1", packages_of(SELF, "svc", "extra"))
    _ = world.move_to("d1", "alpha")
    assert_equal(len(world.intents()), 0)


# Proves: a host whose row in a maintenance run stands at a step of its turn (staging, draining, applying, rebooting, checking,
# putting back, halted, not back) is refused a move as `host_in_maintenance`, with its record, the operations state and the audit as
# they were; a host whose row waits, is done, deferred, not reached or skipped is moved.
# Catches: a host's group changed under the update it is being given (its drained services put back by the wrong group's rules), or
# a host refused a move while it only waits for its turn.
def test_a_host_in_its_turn_is_refused_host_in_maintenance() raises:
    var world = World()
    world.enroll("d1")
    _ = world.put("alpha", packages_of(SELF))
    _ = world.put("beta", packages_of(SELF))
    _ = world.move_to("d1", "alpha")
    var turns = List[Step]()
    turns.append(Step.STAGING)
    turns.append(Step.DRAINING)
    turns.append(Step.APPLYING)
    turns.append(Step.REBOOTING)
    turns.append(Step.CHECKING)
    turns.append(Step.PUTTING_BACK)
    turns.append(Step.HALTED)
    turns.append(Step.NOT_BACK)
    for i in range(len(turns)):
        world.seed_run("d1", "alpha", turns[i])
        var kept = world.state()
        assert_equal(refusal_of_move(world, "d1", "beta"), _R.HOST_GROUPS_REFUSAL_HOST_IN_MAINTENANCE, String(turns[i]))
        assert_true(world.state().same(kept), String(turns[i]))
    var waiting = List[Step]()
    waiting.append(Step.WAITING)
    waiting.append(Step.DONE)
    waiting.append(Step.DEFERRED)
    waiting.append(Step.NOT_REACHED)
    waiting.append(Step.SKIPPED)
    for i in range(len(waiting)):
        world.seed_run("d1", "alpha", waiting[i])
        _ = world.move_to("d1", "beta")
        assert_equal(world.membership("d1"), "beta <- alpha", String(waiting[i]))
        _ = world.move_to("d1", "alpha")


# Proves: a turn that starts after the call read the operations state, before its change is applied, still refuses the move as
# `host_in_maintenance`: the host's record is written back as it was and no `host_move` entry is audited.
# Catches: a move checked only on an early read, which a heartbeat of another coordinator starting the host's turn in between would
# pass.
def test_a_turn_started_before_the_change_is_applied_refuses_the_move() raises:
    var world = World()
    world.enroll("d1")
    _ = world.put("alpha", packages_of(SELF))
    _ = world.put("beta", packages_of(SELF))
    _ = world.move_to("d1", "alpha")
    var group = world.membership("d1")
    var audited = len(world.audit())
    world.interleave_run("d1", "alpha", Step.STAGING)
    assert_equal(refusal_of_move(world, "d1", "beta"), _R.HOST_GROUPS_REFUSAL_HOST_IN_MAINTENANCE)
    assert_equal(world.membership("d1"), group)
    assert_equal(len(world.audit()), audited)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
