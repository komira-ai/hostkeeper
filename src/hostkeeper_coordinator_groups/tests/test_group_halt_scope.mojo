# =============================================================================
# test_group_halt_scope.mojo -- whom a halt holds in a host group, and the operator's clear of it.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/group_halt_scope_tests.rs and group_local_halt_tests.rs that run over the whole
# coordinator: a_new_version_is_ordered_to_the_group_and_the_halt_keeps_its_host, a_second_halt_at_the_new_version_holds_the_group_again,
# the_halted_version_desired_again_holds_the_group_again, an_operators_halt_holds_the_group_across_a_new_version,
# the_clear_orders_the_halted_host_the_new_version and a_clear_in_a_group_issues_past_a_hosts_own_halt.
#
# Not ported: a_scope_holds_every_host_at_a_halted_version_and_its_hosts_after (hostkeeper_decide's test_fleet_marks.mojo holds it)
# and a_clear_issues_one_past_the_generation_issued_and_the_one_held (the fleet package's test_halt_clear.mojo). Not ported in two
# of the tests above, for the step that raises the alerts (H12): the lines that read the `halt` alert of the farm, which is
# `ListAlerts` over the halts: the alert's host, version and text in a_new_version_is_ordered_to_the_group_and_the_halt_keeps_its_host,
# and that no alert stands after the clear in the_clear_orders_the_halted_host_the_new_version. The halts themselves, their marks
# and the orders are asserted as the Rust does.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import HaltRequest
from hostkeeper_wire import LocalHalt, Phase, ServiceBeat, ServiceReply, Token

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.testing import beat_of, new_daemon, runs
from hostkeeper_coordinator_groups.operator_calls import halt
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_farm import clear_web_halt, operate_json
from hostkeeper_coordinator_groups.testing_group_farm import (
    ask_group,
    failed_beat,
    group_with,
    host_in,
    marks_in,
    new_farm,
    one_stage,
    group_of,
    pairs,
    tell,
    tell_with,
    want,
    assert_why,
    reply_text,
)
from hostkeeper_coordinator_groups.testing_host_groups import SELF, World

comptime GROUP: StaticString = "mac"
comptime PACKAGE: StaticString = "js"


def _halted_farm() raises -> World:
    """A group of four hosts, `m1` to `m4`, that wants `js` 2.0 in one stage with every host updating at once, and `m1` reporting
    the hook's halt of its update to 2.0. The group pauses self-healing, which would retry the halt of `m1` once a newer version is
    desired: the halt stands narrowed to its host, as these tests read it."""
    var world = new_farm()
    group_with(world, String(GROUP), String(PACKAGE), one_stage(Optional[UInt32](UInt32(4)), True))
    var hosts = List[String]()
    hosts.append(String("m1"))
    hosts.append(String("m2"))
    hosts.append(String("m3"))
    hosts.append(String("m4"))
    for i in range(len(hosts)):
        host_in(world, hosts[i], String(GROUP))
    want(world, String(GROUP), String(PACKAGE), "2.0")
    assert_equal(reply_text(_halt_report(world, "m1", "2.0")), "nothing")
    return world^


def _halt_report(mut world: World, host: String, target: String) raises -> ServiceReply:
    """The reply to the heartbeat of `host` reporting that the hook halted its update of `js` to `target`."""
    var listed = List[ServiceBeat]()
    listed.append(runs(String(SELF), "1.0"))
    listed.append(failed_beat(String(PACKAGE), "1.0", target, Phase.HALT))
    return tell_with(world, host, listed^)


def _behind(mut world: World, host: String) raises -> ServiceReply:
    """The reply to a heartbeat of `host` running `js` 1.0."""
    return tell(world, host, pairs((String(PACKAGE), "1.0")))


# Proves: while the group wants the version `m1` halted at, no host of the group is ordered (each is held `halted`); once it wants
# 3.0, `m2`, `m3` and `m4` are each ordered 3.0, `m1` is still held `halted` and told nothing, and the group's halt stands as it was
# (host, check, version).
# Catches: one host's halt holding the whole group across a new desired version, so that no other host takes the release that would
# mend it; and a fix that frees the group by dropping the halt, or ordering the halted host as well.
def test_a_new_version_is_ordered_to_the_group_and_the_halt_keeps_its_host() raises:
    var world = _halted_farm()
    var others = List[String]()
    others.append(String("m2"))
    others.append(String("m3"))
    others.append(String("m4"))
    for i in range(len(others)):
        assert_equal(reply_text(_behind(world, others[i])), "nothing", others[i])
        assert_why(world, String(PACKAGE), others[i], "halted")

    want(world, String(GROUP), String(PACKAGE), "3.0")
    for i in range(len(others)):
        assert_equal(reply_text(_behind(world, others[i])), "update js 3.0", others[i])
    assert_equal(reply_text(_halt_report(world, "m1", "2.0")), "nothing")
    assert_why(world, String(PACKAGE), "m1", "halted")

    var marks = marks_in(world, String(GROUP), String(PACKAGE))
    var held = marks.halt.value().copy()
    assert_equal(held.node_id, "m1")
    assert_equal(held.check, "unspecified")
    assert_true(held.target == version("2.0"))
    assert_equal(Int(marks.halt_generation), 0)


# Proves: after the group wants 3.0, a second host that halts at 3.0 holds the group again: `m3`, which was not ordered yet, is told
# nothing and held `halted`, and so are `m1` and `m2`; the first halt is still the one that stands, and the second report is kept
# with it.
# Catches: a halt narrowed to its hosts for good, so that a new version that halts host after host is rolled to the whole group.
def test_a_second_halt_at_the_new_version_holds_the_group_again() raises:
    var world = _halted_farm()
    want(world, String(GROUP), String(PACKAGE), "3.0")
    assert_equal(reply_text(_behind(world, "m2")), "update js 3.0")
    assert_equal(reply_text(_halt_report(world, "m2", "3.0")), "nothing")

    assert_equal(reply_text(_behind(world, "m3")), "nothing")
    var hosts = List[String]()
    hosts.append(String("m1"))
    hosts.append(String("m2"))
    hosts.append(String("m3"))
    for i in range(len(hosts)):
        assert_why(world, String(PACKAGE), hosts[i], "halted")
    var marks = marks_in(world, String(GROUP), String(PACKAGE))
    assert_equal(marks.halt.value().node_id, "m1")
    assert_equal(len(marks.halt_seen), 1)
    assert_equal(marks.halt_seen[0].node_id, "m2")
    assert_true(marks.halt_seen[0].target == version("3.0"))


# Proves: a group set back to the version the halt was reported at is held whole again: after 3.0, which `m2` is ordered, then 2.0
# once more, `m2` is told nothing and held `halted`.
# Catches: a halt whose hold of the group ends for good once the desired version first moves.
def test_the_halted_version_desired_again_holds_the_group_again() raises:
    var world = _halted_farm()
    want(world, String(GROUP), String(PACKAGE), "3.0")
    assert_equal(reply_text(_behind(world, "m2")), "update js 3.0")
    want(world, String(GROUP), String(PACKAGE), "2.0")
    assert_equal(reply_text(_behind(world, "m2")), "nothing")
    assert_why(world, String(PACKAGE), "m2", "halted")


# Proves: an operator's halt (`Releases.Halt`, which names no host) holds every host of the group whatever version is desired: after
# the group wants 3.0, `m2` is still told nothing and held `halted`.
# Catches: the narrowing of a host's halt applied to an operator's, which has no host to hold.
def test_an_operators_halt_holds_the_group_across_a_new_version() raises:
    var world = new_farm()
    group_with(world, String(GROUP), String(PACKAGE), one_stage())
    host_in(world, "m2", String(GROUP))
    want(world, String(GROUP), String(PACKAGE), "2.0")
    _ = halt(world.rig.c, world.seams, caller(), HaltRequest(String(PACKAGE), String("hold the macs")))

    want(world, String(GROUP), String(PACKAGE), "3.0")
    assert_equal(reply_text(_behind(world, "m2")), "nothing")
    assert_why(world, String(PACKAGE), "m2", "halted")


# Proves: the operator's clear of the halt, once the group wants 3.0, lifts the halted host too: `m1`, still reporting its halt of the
# update to 2.0, is ordered 3.0.
# Catches: a hold of the halted host that outlives the clear.
def test_the_clear_orders_the_halted_host_the_new_version() raises:
    var world = _halted_farm()
    want(world, String(GROUP), String(PACKAGE), "3.0")
    _ = operate_json(
        world, String('{"action":"clear_halt","service":"', PACKAGE, '","reason":"taint cleared"}')
    )

    assert_equal(reply_text(_halt_report(world, "m1", "2.0")), "update js 3.0")


# Proves: in a group whose generation of the package is 0, a host that holds a halt of it under 15 is `stale_halt_here`; the clear,
# with no halt of the group standing, is audited for the group naming no host and issues the group 16; the host, still holding 15,
# is `halted_here`.
# Catches: a clear in group mode refused `not halted`, or counted from the group's own generation, which never reaches the one the
# host holds.
def test_a_clear_in_a_group_issues_past_a_hosts_own_halt() raises:
    var world = new_farm()
    group_of(world, "farm-linux", "tierstore")
    host_in(world, "n1", "farm-linux")
    want(world, "farm-linux", "tierstore", "1.0")
    # Not serving the desired version, or the coordinator would send the host its own halt's generation.
    var held = runs(String("tierstore"), "0.9")
    held.local_halt = Optional[LocalHalt](LocalHalt(Token.parse("disk_tainted"), UInt64(15), Optional[UInt64](UInt64(60))))
    var listed = List[ServiceBeat]()
    listed.append(runs(String(SELF), "1.0"))
    listed.append(held^)
    var beat = beat_of(new_daemon(), listed^)
    _ = ask_group(world, "n1", beat.copy())
    assert_why(world, "tierstore", "n1", "stale_halt_here")

    var entry = operate_json(world, '{"action":"clear_halt","service":"tierstore","reason":"stale hold"}')
    assert_equal(entry.action, "clear_halt")
    assert_equal(entry.host_group.value(), "farm-linux")
    assert_false(Bool(entry.node_id))
    assert_equal(Int(marks_in(world, "farm-linux", "tierstore").halt_generation), 16)
    _ = ask_group(world, "n1", beat^)
    assert_why(world, "tierstore", "n1", "halted_here")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
