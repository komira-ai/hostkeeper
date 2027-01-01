# =============================================================================
# test_maintenance_schedule_refusals.mojo -- every refusal of `Maintenance.Schedule`, and a request that is only asked about
# (maintenance_schedule.mojo, maintenance_service.mojo `asked`).
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/maintenance_service_tests.rs that are about what a `Schedule` refuses:
# each_rule_of_the_request_is_invalid_request, the_other_refusals_of_a_schedule_change_nothing,
# a_host_waiting_in_an_earlier_run_is_in_maintenance, a_schedule_without_confirm_stores_nothing,
# an_enrollment_store_that_fails_is_store_failed, a_host_in_a_group_that_is_not_a_name_is_taken_as_recorded,
# the_largest_time_is_taken_and_one_more_second_is_not, a_host_waiting_in_another_run_is_refused_asked_or_confirmed and
# the_last_host_is_refused_before_a_host_in_maintenance.
# Differences: the Rust test of the failing enrollment counts the reads of its records and fails each in turn; the fake enrollment here
# fails every read (`break_reads`) and then reads again (`mend`), which tests the same two answers (`store_failed` for a read that
# fails, `last_host` once it reads) without counting reads.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintenanceKind
from hostkeeper_proto.operator_maintenance import MaintenanceRefusal, MaintenanceState, ScheduleMaintenanceRequest

from hostkeeper_coordinator_fleet.caller import Caller

from hostkeeper_coordinator_groups.testing_host_groups import empty_policy

from hostkeeper_coordinator_maintenance.maintenance_service import MAX_SECS, host_proto
from hostkeeper_coordinator_maintenance.testing_calls import (
    FIRST,
    GROUP,
    HostDue,
    MaintRig,
    UNIX,
    asking,
    group_request,
    hosts,
    hosts_request,
    ids,
    kinds,
    linux,
    macos,
    naming,
    none,
    of_kinds,
    same_proto,
    schedule_refusal,
    schedule_refusal_as,
    hold_host,
    taking_last,
    waiting,
)
from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_store.maintenance_runs import Kind

comptime _R = MaintenanceRefusal
comptime _INVALID = MaintenanceRefusal.MAINTENANCE_REFUSAL_INVALID_REQUEST


def _named(count: Int) -> List[String]:
    var out = List[String]()
    for n in range(1, count + 1):
        out.append("x" + String(n))
    return out^


def _raw(*values: Int) -> List[MaintenanceKind]:
    var out = List[MaintenanceKind]()
    for v in values:
        out.append(MaintenanceKind(v))
    return out^


def _group_with_kinds(values: List[MaintenanceKind]) -> ScheduleMaintenanceRequest:
    var request = group_request(GROUP)
    request.kinds = values.copy()
    return request^


def _reasoned(reason: String, asked: Bool = False) -> ScheduleMaintenanceRequest:
    var request = group_request(GROUP)
    request.reason = reason.copy()
    if asked:
        request.confirm = False
    return request^


def _windowed(start: UInt64, end: UInt64) -> ScheduleMaintenanceRequest:
    var request = group_request(GROUP)
    request.window_start_unix = start
    request.window_end_unix = end
    return request^


def _invalid(mut rig: MaintRig, var request: ScheduleMaintenanceRequest, label: String) raises:
    assert_equal(schedule_refusal(rig, request^), _INVALID, label)


# Proves: each rule of the request is `invalid_request` and changes nothing and writes no audit entry: a kind unspecified, unknown,
# `repair` (the coordinator's own) or named twice; both or neither of the hosts and the group; 33 host ids, a host id twice, a host id
# that is not one; a group name that is not one; a window start without an end, an end equal to or before its start, an end or a drain
# deadline above the largest time a database keeps (2^63 - 1 seconds); a batch of 0 or 10001; a reason that is missing, has a control
# character or is over 256 bytes when the call is confirmed, and one with a control character when it is not; the rules do not refuse
# 32 host ids (they are not enrolled), a missing reason when only asking, or the batches 1 and 10000.
# Catches: a request that breaks a rule and is read all the same, or a rule that refuses a request at its bound.
def test_each_rule_of_the_request_is_invalid_request() raises:
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("d1", macos()), HostDue("d2", macos()), HostDue("d3", none())))
    var before = rig.snapshot()

    _invalid(rig, _group_with_kinds(_raw(0)), "kind unspecified")
    _invalid(rig, _group_with_kinds(_raw(99)), "kind unknown")
    _invalid(rig, _group_with_kinds(_raw(MaintenanceKind.MAINTENANCE_KIND_REPAIR)), "kind repair, the coordinator's own")
    _invalid(rig, _group_with_kinds(_raw(1, 3, 1)), "kind twice")
    var neither = group_request(GROUP)
    neither.host_group = String()
    _invalid(rig, neither^, "neither target")
    var both = group_request(GROUP)
    both.host_ids = ids("d1")
    _invalid(rig, both^, "both targets")
    var many = group_request(GROUP)
    many.host_group = String()
    many.host_ids = _named(33)
    _invalid(rig, many^, "33 host ids")
    _invalid(rig, hosts_request(ids("d1", "d2", "d1")), "a host id twice")
    _invalid(rig, hosts_request(ids("d1", "not a host")), "a bad host id")
    _invalid(rig, group_request("Bad Name"), "a bad group name")
    _invalid(rig, _windowed(UNIX + 10, 0), "start without end")
    _invalid(rig, _windowed(UNIX + 10, UNIX + 10), "end equal to start")
    _invalid(rig, _windowed(UNIX + 10, UNIX + 5), "end before start")
    _invalid(rig, _windowed(0, MAX_SECS + 1), "end above the largest time")
    var drain = group_request(GROUP)
    drain.drain_deadline_secs = Optional[UInt64](MAX_SECS + 1)
    _invalid(rig, drain^, "drain deadline above the largest time")
    var batch_zero = group_request(GROUP)
    batch_zero.batch = Optional[UInt32](0)
    _invalid(rig, batch_zero^, "batch 0")
    var batch_over = group_request(GROUP)
    batch_over.batch = Optional[UInt32](10_001)
    _invalid(rig, batch_over^, "batch 10001")
    _invalid(rig, _reasoned(""), "no reason")
    _invalid(rig, _reasoned("  "), "a blank reason")
    _invalid(rig, _reasoned("a\x07b"), "a control character")
    _invalid(rig, _reasoned("x" * 257), "a long reason")
    _invalid(rig, _reasoned("a\x07b", True), "a control character, asked")
    assert_true(rig.snapshot().same(before))

    var thirty_two = group_request(GROUP)
    thirty_two.host_group = String()
    thirty_two.host_ids = _named(32)
    assert_equal(schedule_refusal(rig, thirty_two^), _R.MAINTENANCE_REFUSAL_UNKNOWN_HOST)
    var asked = rig.schedule(_reasoned("", True))
    assert_equal(asked.run.value().reason, "")
    assert_true(rig.snapshot().same(before))


# Proves: CI's token is `forbidden` and none `unauthorized`; a window that ended (its end is now or before) is `window_ended`; a group
# no one made is `unknown_group`; a host not enrolled is `unknown_host`, wherever it is in the list; a group whose hosts have nothing
# due, a group with no host and a call that names kinds no host has due are `nothing_due`; each changes nothing and writes no audit
# entry.
# Catches: a refusal that leaves a run behind, or one answered for the wrong reason because rules are checked in another order.
def test_the_other_refusals_of_a_schedule_change_nothing() raises:
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("d1", macos()), HostDue("d2", macos()), HostDue("d3", none())))
    rig.fleet("idle", hosts(HostDue("d4", none()), HostDue("d5", none())))
    rig.put_group("empty", empty_policy())
    var before = rig.snapshot()

    assert_equal(schedule_refusal_as(rig, Caller.ci(), group_request(GROUP)), _R.MAINTENANCE_REFUSAL_FORBIDDEN)
    assert_equal(schedule_refusal_as(rig, Caller.anonymous(), group_request(GROUP)), _R.MAINTENANCE_REFUSAL_UNAUTHORIZED)
    # The caller is read before the request.
    assert_equal(schedule_refusal_as(rig, Caller.anonymous(), group_request("Bad Name")), _R.MAINTENANCE_REFUSAL_UNAUTHORIZED)
    assert_equal(schedule_refusal(rig, _windowed(0, UNIX)), _R.MAINTENANCE_REFUSAL_WINDOW_ENDED)
    assert_equal(schedule_refusal(rig, _windowed(0, UNIX - 1)), _R.MAINTENANCE_REFUSAL_WINDOW_ENDED)
    assert_equal(schedule_refusal(rig, _windowed(UNIX - 100, UNIX - 1)), _R.MAINTENANCE_REFUSAL_WINDOW_ENDED)
    assert_equal(schedule_refusal(rig, group_request("beta")), _R.MAINTENANCE_REFUSAL_UNKNOWN_GROUP)
    assert_equal(schedule_refusal(rig, hosts_request(ids("nobody"))), _R.MAINTENANCE_REFUSAL_UNKNOWN_HOST)
    assert_equal(schedule_refusal(rig, hosts_request(ids("d1", "nobody"))), _R.MAINTENANCE_REFUSAL_UNKNOWN_HOST)
    assert_equal(schedule_refusal(rig, hosts_request(ids("nobody", "d1"))), _R.MAINTENANCE_REFUSAL_UNKNOWN_HOST)
    assert_equal(schedule_refusal(rig, group_request("idle")), _R.MAINTENANCE_REFUSAL_NOTHING_DUE)
    assert_equal(schedule_refusal(rig, group_request("empty")), _R.MAINTENANCE_REFUSAL_NOTHING_DUE)
    assert_equal(
        schedule_refusal(rig, naming(group_request(GROUP), kinds(MaintenanceKind.MAINTENANCE_KIND_LINUX))),
        _R.MAINTENANCE_REFUSAL_NOTHING_DUE,
    )
    assert_true(rig.snapshot().same(before))


# Proves: a host that waits in an earlier run that has not ended cannot be in another: `host_in_maintenance` for a run of the host, a
# run of its group, and nothing is changed; a host the earlier run left out (skipped) is free; once the earlier run ended (its window
# ended with no host in its turn) the host can be taken again.
# Catches: two runs that order the same host.
def test_a_host_waiting_in_an_earlier_run_is_in_maintenance() raises:
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("d1", macos()), HostDue("d2", macos()), HostDue("d3", none()), HostDue("d4", none())))
    hold_host(rig, "web", "d2")
    _ = rig.schedule(group_request(GROUP))
    var before = rig.snapshot()

    assert_equal(schedule_refusal(rig, hosts_request(ids("d1"))), _R.MAINTENANCE_REFUSAL_HOST_IN_MAINTENANCE)
    assert_equal(schedule_refusal(rig, group_request(GROUP)), _R.MAINTENANCE_REFUSAL_HOST_IN_MAINTENANCE)
    assert_true(rig.snapshot().same(before))
    # d2 is held: skipped, so it waits for no turn.
    assert_equal(schedule_refusal(rig, hosts_request(ids("d2"))), _R.MAINTENANCE_REFUSAL_NOTHING_DUE)

    var held = rig.runs()
    held[0].window_end_unix = UNIX - 1
    rig.store_runs(held^)
    var again = rig.schedule(group_request(GROUP))
    assert_equal(again.run.value().id, "run-1900000000-2")


# Proves: a `Schedule` without `confirm` answers the run and its hosts as a confirmed one would (state, host count, reason, kinds) with
# an empty id and no audit entry, and stores nothing, commits nothing and writes no audit entry; the same call confirmed afterwards
# stores the first id.
# Catches: a call that is only asked about that stores a run, uses an id, or audits.
def test_a_schedule_without_confirm_stores_nothing() raises:
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("d1", macos()), HostDue("d2", linux()), HostDue("d3", none())))
    var before = rig.snapshot()
    var commits = rig.farm.world.rig.fake.commits()

    var asked = rig.schedule(asking(group_request(GROUP)))

    var run = asked.run.value().copy()
    assert_equal(run.id, "")
    assert_equal(run.state.value, MaintenanceState.MAINTENANCE_STATE_RUNNING)
    assert_equal(run.host_count, 2)
    assert_equal(run.reason, "for the tests")
    assert_equal(len(asked.hosts), 2)
    assert_false(Bool(asked.entry))
    assert_true(rig.snapshot().same(before))
    assert_equal(rig.farm.world.rig.fake.commits(), commits)
    assert_equal(len(rig.runs()), 0)
    var stored = rig.schedule(group_request(GROUP))
    assert_equal(stored.run.value().id, FIRST)
    assert_equal(len(stored.hosts), len(asked.hosts))
    for i in range(len(asked.hosts)):
        assert_true(same_proto(stored.hosts[i], asked.hosts[i]))


# Proves: when the enrollment store cannot be read the call is `store_failed` and changes nothing: reading a group's hosts and reading
# a named host; once it reads again the same call is `last_host`.
# Catches: a failed read taken for a host that is not there, or for a group with room to spare.
def test_an_enrollment_store_that_fails_is_store_failed() raises:
    var rig = MaintRig()
    rig.fleet("solo", hosts(HostDue("d1", macos())))
    var before = rig.snapshot()

    rig.farm.world.enrolled.break_reads()
    assert_equal(schedule_refusal(rig, group_request("solo")), _R.MAINTENANCE_REFUSAL_STORE_FAILED)
    assert_equal(schedule_refusal(rig, hosts_request(ids("d1"))), _R.MAINTENANCE_REFUSAL_STORE_FAILED)
    rig.farm.world.enrolled.mend()
    assert_equal(schedule_refusal(rig, group_request("solo")), _R.MAINTENANCE_REFUSAL_LAST_HOST)
    assert_true(rig.snapshot().same(before))


# Proves: a host whose record names a group that is not a group name (a record another release wrote) is in a run of hosts with that
# name in its row, and does not make it a last host.
# Catches: a run refused or a crash on a record whose group cannot be named.
def test_a_host_in_a_group_that_is_not_a_name_is_taken_as_recorded() raises:
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("d1", macos())))
    _ = rig.farm.world.enrolled.set_membership("d1", "Not A Group", Optional[String]())

    var response = rig.schedule(hosts_request(ids("d1")))

    assert_equal(len(response.hosts), 1)
    assert_true(same_proto(response.hosts[0], host_proto(waiting("d1", "Not A Group", of_kinds(Kind.MACOS)))))
    assert_equal(len(rig.runs()), 1)


# Proves: a window end and a drain deadline of exactly the largest time a database keeps (`i64::MAX` seconds) are taken: asked about,
# they are answered as given, and confirmed, they are stored as given; one second more of either is `invalid_request` and changes
# nothing.
# Catches: a bound that refuses its own largest value, or a value a database cannot keep that is stored.
def test_the_largest_time_is_taken_and_one_more_second_is_not() raises:
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("d1", macos()), HostDue("d2", macos()), HostDue("d3", none())))
    var before = rig.snapshot()

    var largest = group_request(GROUP)
    largest.window_end_unix = MAX_SECS
    largest.drain_deadline_secs = Optional[UInt64](MAX_SECS)
    var asked = rig.schedule(asking(largest.copy()))
    var run = asked.run.value().copy()
    assert_equal(run.window_end_unix, MAX_SECS)
    assert_equal(run.drain_deadline_secs.value(), MAX_SECS)
    assert_true(rig.snapshot().same(before))
    var over_end = group_request(GROUP)
    over_end.window_end_unix = MAX_SECS + 1
    assert_equal(schedule_refusal(rig, over_end^), _INVALID)
    var over_drain = group_request(GROUP)
    over_drain.drain_deadline_secs = Optional[UInt64](MAX_SECS + 1)
    assert_equal(schedule_refusal(rig, over_drain^), _INVALID)
    assert_true(rig.snapshot().same(before))

    _ = rig.schedule(largest^)
    var stored = rig.runs()
    assert_equal(len(stored), 1)
    assert_equal(stored[0].window_end_unix, MAX_SECS)
    assert_equal(stored[0].drain_deadline_secs.value(), MAX_SECS)


# Proves: a host that waits in a run that has not ended is `host_in_maintenance` for a `Schedule` that is only asked about as well as
# for a confirmed one, which checks it where it stores the run; neither stores a run, commits or audits, and the host's run is as it
# was.
# Catches: a preview that promises a run a confirm would refuse, or a confirm that stores a second run for a host already waiting in
# one.
def test_a_host_waiting_in_another_run_is_refused_asked_or_confirmed() raises:
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("d1", macos()), HostDue("d2", macos()), HostDue("d3", none()), HostDue("d4", none())))
    _ = rig.schedule(hosts_request(ids("d1")))
    var before = rig.snapshot()
    var commits = rig.farm.world.rig.fake.commits()
    var held = rig.runs()

    var busy = _R.MAINTENANCE_REFUSAL_HOST_IN_MAINTENANCE
    assert_equal(schedule_refusal(rig, asking(hosts_request(ids("d1")))), busy)
    assert_equal(schedule_refusal(rig, hosts_request(ids("d1"))), busy)
    assert_equal(schedule_refusal(rig, asking(hosts_request(ids("d1", "d2")))), busy)
    assert_equal(schedule_refusal(rig, hosts_request(ids("d1", "d2"))), busy)
    assert_true(rig.snapshot().same(before))
    assert_equal(rig.farm.world.rig.fake.commits(), commits)
    assert_equal(len(rig.runs()), len(held))
    _ = rig.schedule(hosts_request(ids("d2")))


# Proves: a request that takes every host of a group and names a host that waits in another run is answered `last_host`, asked or
# confirmed, and with `take_last_host` the same request is answered `host_in_maintenance`, asked or confirmed: the last host of a group
# is checked before the hosts in maintenance; nothing is stored by any of them.
# Catches: the two refusals answered in the other order.
def test_the_last_host_is_refused_before_a_host_in_maintenance() raises:
    var rig = MaintRig()
    rig.fleet("pair", hosts(HostDue("d1", macos()), HostDue("d2", macos())))
    _ = rig.schedule(taking_last(group_request("pair")))
    var before = rig.snapshot()

    assert_equal(schedule_refusal(rig, group_request("pair")), _R.MAINTENANCE_REFUSAL_LAST_HOST)
    assert_equal(schedule_refusal(rig, asking(group_request("pair"))), _R.MAINTENANCE_REFUSAL_LAST_HOST)
    assert_equal(schedule_refusal(rig, taking_last(group_request("pair"))), _R.MAINTENANCE_REFUSAL_HOST_IN_MAINTENANCE)
    assert_equal(
        schedule_refusal(rig, asking(taking_last(group_request("pair")))), _R.MAINTENANCE_REFUSAL_HOST_IN_MAINTENANCE
    )
    assert_true(rig.snapshot().same(before))
    assert_equal(len(rig.runs()), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
