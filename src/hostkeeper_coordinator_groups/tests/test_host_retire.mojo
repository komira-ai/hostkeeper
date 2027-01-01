# =============================================================================
# test_host_retire.mojo -- `Hosts.Retire` as an operator call.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/enrollment/tests/retire.rs: a retired host's own service assignments are dropped, its
# update slot is freed only once its update is final, the first retirement is audited once, every refusal audits and changes
# nothing, and a retirement cut short by a failed write is finished by asking again.
# Not ported (the transport is step H10): the refusal of a retired host's heartbeat before its body is read and of its `Renew`,
# in `a_retired_host_is_refused_at_handshake_and_renew_and_its_assignments_are_dropped`, and the refusal of the host's
# heartbeats, and the heartbeat that reports its update final and makes its deny row final, in
# `a_host_retired_mid_update_keeps_its_slot_until_its_update_is_final`. What is ported of those two is the retirement itself: the
# answer, the entry, the assignments dropped, the deny row, and the slot held while the update is in flight.
# Differences: the enrollment store is the fake that holds each host's deny row; a store whose write fails is the fake's
# `break_writes`; an audit line that cannot be appended is the backend's refusal of audit lines (the deny row is written first).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import HostsRefusal, RetireRequest, RetireResponse
from hostkeeper_wire import ServiceBeat, ServiceReply, Version
from hostkeeper_wire.names import RoleName

from hostkeeper_coordinator_store.audit import AuditEntry, Named
from hostkeeper_coordinator_store.fake import audit_failure

from hostkeeper_decide.testing import id, role, version

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.testing import runs

from hostkeeper_coordinator_groups.assign import assign_host
from hostkeeper_coordinator_groups.hosts import ACTION_RETIRE, retire_host
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused
from hostkeeper_coordinator_groups.seams import NoEnrollment
from hostkeeper_coordinator_groups.testing import caller, entries
from hostkeeper_coordinator_groups.testing_assign import WEB, beats, order_to, serviced, set_service, told, update_reply
from hostkeeper_coordinator_groups.testing_host_groups import NONE, World

comptime _H = HostsRefusal
comptime ONE_STAGE = "stages = [100]"


def _retire(mut world: World, host: String, reason: String) raises OperatorRefused -> RetireResponse:
    """`Hosts.Retire` of `host` by the operator."""
    return retire_host(world.rig.c, world.seams, world.enrolled, caller(), RetireRequest(host.copy(), reason.copy()))


def _refusal_of(mut world: World, host: String, reason: String) -> Int:
    """The number of the refusal of a retirement, or `NONE`."""
    try:
        _ = _retire(world, host, reason)
    except refused:
        return refused.number
    return NONE


def _assign(mut world: World, host: String) raises:
    """`web` assigned to `host` by the operator's own entry (`Services.Assign` of the host)."""
    var services = List[String]()
    services.append(String(WEB))
    _ = assign_host(world.rig.c, world.seams, Named("operator"), id(host), Optional[RoleName](role("storage")), services)


def _names(world: World, host: String) -> Bool:
    """Whether the operator's assignments hold an entry of `host`."""
    var all = world.rig.c.core.ops.state().assignments.copy()
    for i in range(len(all)):
        var one = all.value_at(i).copy()
        if one.hosts.contains(host) or one.host_min_versions.contains(host) or one.uninstall.contains(host):
            return True
    return False


def _retirements(world: World, skip: Int) raises -> String:
    """The `host_retire` entries of the audit log after the first `skip` entries, as `node:reason` each followed by `;`."""
    var out = String()
    var log = world.audit_after(skip)
    for i in range(len(log)):
        if log[i].action == String(ACTION_RETIRE):
            out += log[i].node_id.value() + ":" + log[i].reason.or_else("") + ";"
    return out^


def _enrolled_world() raises -> World:
    var world = serviced()
    world.enrolled.enroll("s1", "storage", "")
    world.enrolled.enroll("s2", "storage", "")
    return world^


# Proves: `Hosts.Retire` of an enrolled host with no update in flight answers its `host_retire` entry and no update in flight;
# the audit log gains exactly that entry (by the operator, about the host, with the operator's reason); the host's own assignment
# of `web` is gone while another host's stays; and its deny row is final at once.
# Catches: a retired host kept as enrolled, a deny row left retiring for a host that holds no slot (its heartbeats would be read
# forever), a retirement that leaves its assignments or drops another host's, and a retirement with no audit entry.
def test_a_retired_host_is_denied_and_its_assignments_are_dropped() raises:
    var world = _enrolled_world()
    _assign(world, "s1")
    _assign(world, "s2")
    var skip = len(world.audit())
    var answer = _retire(world, "s1", "board failed")
    assert_false(answer.update_in_flight)
    var entry = answer.entry.value().copy()
    assert_equal(entry.action, String(ACTION_RETIRE))
    assert_equal(entry.node_id.value(), "s1")
    assert_equal(entry.reason.value(), "board failed")
    var log = world.audit_after(skip)
    assert_equal(len(log), 1)
    assert_equal(log[0].by, "operator")
    assert_equal(log[0].action, String(ACTION_RETIRE))
    assert_equal(log[0].node_id.value(), "s1")
    assert_equal(log[0].reason.value(), "board failed")
    assert_false(_names(world, "s1"), "the host's own assignment is gone")
    assert_true(_names(world, "s2"), "another host's stays")
    assert_true(world.enrolled.is_denied("s1"))
    assert_false(world.enrolled.is_retiring("s1"), "final")


# Proves: a host retired while it updates is answered with its update in flight and no reason in its entry; its slot stays held,
# so the other host of the role is ordered nothing, and its deny row stays retiring; dropping the host's own assignment does not
# free the slot early.
# Catches: a retirement that frees the slot of an update still running (two live updates).
def test_a_host_retired_mid_update_keeps_its_slot() raises:
    var world = serviced(ONE_STAGE)
    set_service(world, WEB, "2.0", 1, 1)
    world.enrolled.enroll("s1", "daemon", "")
    world.enrolled.enroll("s2", "daemon", "")
    _assign(world, "s1")
    assert_true(told(world, "s1", beats(runs(WEB, "1.0"))).reply == update_reply(WEB, "2.0"))
    var running = runs(WEB, "1.0")
    running.updating = Optional[Version](version("2.0"))
    _ = order_to(world, "s1", beats(running^))

    var answer = _retire(world, "s1", "")
    assert_true(answer.update_in_flight, "the update holds its slot")
    assert_false(Bool(answer.entry.value().reason), "no reason was given")
    assert_false(_names(world, "s1"))
    assert_true(told(world, "s2", beats(runs(WEB, "1.0"))).reply == ServiceReply.nothing(), "the slot is held")
    assert_true(world.enrolled.is_retiring("s1"))


# Proves: a second `Retire` of a retired host succeeds with no entry, no update in flight, and the audit log still holds one
# `host_retire`; and `Retire` refuses, auditing and changing nothing: no token (`unauthorized`), CI (`forbidden`), a node id or a
# reason that breaks its rule (`invalid_request`), a host id no host was enrolled as (`unknown_host`), on a coordinator with
# enrollment and on one without; and a store whose write fails (`store_failed`).
# Catches: a repeat that audits twice, a retirement reachable without the operator token, an unknown host answered as retired (a
# deny row for a host id nobody holds), and a failed deny answered as success.
def test_retire_is_audited_once_and_refuses_what_it_cannot_retire() raises:
    var world = _enrolled_world()
    var skip = len(world.audit())
    _ = _retire(world, "s1", "lost")
    var again = _retire(world, "s1", "lost")
    assert_false(Bool(again.entry))
    assert_false(again.update_in_flight, "a repeat is answered as retired")
    assert_equal(_retirements(world, skip), "s1:lost;")

    var before = len(world.audit())
    var refused = NONE
    try:
        _ = retire_host(world.rig.c, world.seams, world.enrolled, Caller.anonymous(), RetireRequest("s9", ""))
    except why:
        refused = why.number
    assert_equal(refused, _H.HOSTS_REFUSAL_UNAUTHORIZED)
    refused = NONE
    try:
        _ = retire_host(world.rig.c, world.seams, world.enrolled, Caller.ci(), RetireRequest("s9", ""))
    except why:
        refused = why.number
    assert_equal(refused, _H.HOSTS_REFUSAL_FORBIDDEN)
    assert_equal(_refusal_of(world, "S1!", ""), _H.HOSTS_REFUSAL_INVALID_REQUEST)
    assert_equal(_refusal_of(world, "s9", "line\nbreak"), _H.HOSTS_REFUSAL_INVALID_REQUEST)
    assert_equal(_refusal_of(world, "s9", ""), _H.HOSTS_REFUSAL_UNKNOWN_HOST)
    assert_equal(len(world.audit()), before, "nothing is audited")
    assert_false(world.enrolled.is_denied("s9"), "no row for s9")

    var without = NoEnrollment()
    var unknown = NONE
    try:
        _ = retire_host(world.rig.c, world.seams, without, caller(), RetireRequest("s1", ""))
    except why:
        unknown = why.number
    assert_equal(unknown, _H.HOSTS_REFUSAL_UNKNOWN_HOST)

    var faulty = _enrolled_world()
    faulty.enrolled.break_writes()
    assert_equal(_refusal_of(faulty, "s1", ""), _H.HOSTS_REFUSAL_STORE_FAILED)
    assert_false(faulty.enrolled.is_denied("s1"), "nothing was denied")


# Proves: a `Retire` whose audit line cannot be appended is refused `audit_unavailable`, with the host denied (the deny row is
# written first) and its assignment kept, unaudited; asking again once the audit takes lines drops the assignment and audits the
# retirement, once. The same holds for a host with no assignment at all, whose repeat finds nothing to drop: it is audited once,
# and a third call audits nothing.
# Catches: a retirement cut short that a repeat answers as done, leaving the host's assignments or no audit entry (whether or not
# the host had assignments), and an assignment dropped with no audit line.
def test_a_retirement_whose_audit_fails_is_finished_by_asking_again() raises:
    var world = _enrolled_world()
    _assign(world, "s1")
    var skip = len(world.audit())
    world.rig.fake.refuse_lines(audit_failure())
    assert_equal(_refusal_of(world, "s1", "lost"), _H.HOSTS_REFUSAL_AUDIT_UNAVAILABLE)
    assert_true(world.enrolled.is_denied("s1"), "denied first")
    assert_true(_names(world, "s1"), "the assignment is kept")
    assert_equal(_refusal_of(world, "s2", "dead"), _H.HOSTS_REFUSAL_AUDIT_UNAVAILABLE)
    assert_false(_names(world, "s2"), "s2 has no assignment")
    assert_equal(_retirements(world, skip), "")

    world.rig.fake.heal()
    var finished = _retire(world, "s1", "lost")
    var log = world.audit()
    assert_equal(finished.entry.value().seq, log[len(log) - 1].seq, "the answer is the entry written")
    assert_false(_names(world, "s1"), "the assignment is dropped")
    var second = _retire(world, "s2", "dead")
    assert_true(Bool(second.entry), "a host with no assignment is audited too")
    var third = _retire(world, "s2", "dead")
    assert_false(Bool(third.entry), "and only once")
    assert_equal(_retirements(world, skip), "s1:lost;s2:dead;")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
