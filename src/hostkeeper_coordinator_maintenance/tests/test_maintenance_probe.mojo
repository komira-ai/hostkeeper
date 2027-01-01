# =============================================================================
# test_maintenance_probe.mojo -- a run of `probe` (maintenance_schedule.mojo, decide_maintenance.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/maintenance_probe_tests.rs: a_probe_holds_each_host_named_that_lists_it_and_no_other,
# a_probe_of_hosts_that_list_none_is_nothing_due, a_probe_is_named_alone_for_hosts, the_update_button_never_takes_a_probe and
# a_probe_turn_starts_only_while_the_report_lists_it (5 of 5). A probe is named alone, for hosts named; it holds each host named whose
# kept report lists `probe` on demand, and no other; the Update button and a report that lists `probe` as due never take it; and a
# host's turn of it starts only while its report lists it.
# Differences: a heartbeat that is "answered" is decided by the maintenance rules over the state the coordinator holds (`MaintRig.tell`),
# as the heartbeat engine (service_maintain.mojo) decides it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintenanceKind, MaintenanceReport
from hostkeeper_proto.operator_maintenance import MaintenanceRefusal, ScheduleMaintenanceRequest

from hostkeeper_coordinator_store.maintenance_runs import Kind, RunHost, Skip, Step

from hostkeeper_coordinator_maintenance.maintenance_service import host_proto
from hostkeeper_coordinator_maintenance.testing_calls import (
    FIRST,
    GROUP,
    MaintRig,
    asking,
    batch_policy,
    group_request,
    hosts_request,
    ids,
    kinds,
    linux,
    macos,
    none,
    of_kinds,
    one_host,
    report_of,
    run_of,
    same_proto,
    schedule_refusal,
    skipped,
    taking_last,
    waiting,
)
from hostkeeper_coordinator_maintenance.testing_decide import ORDER, RUN

comptime _R = MaintenanceRefusal


def _probe_report(due: List[MaintenanceKind], on_demand: Bool) -> MaintenanceReport:
    """A report that lists `due`, and `probe` on demand when `on_demand`."""
    var out = report_of(due)
    if on_demand:
        out.on_demand.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_PROBE))
    return out^


def _world() raises -> MaintRig:
    """The group `GROUP` (batch 1, `min_serving` 0): `m1` a Mac whose daemon lists `probe` on demand with nothing due, `m2` the same
    with a macOS update due, `l1` a host whose daemon lists nothing on demand with a Linux update due, and `o1` a host whose daemon
    does not announce `maintenance-v1`."""
    var rig = MaintRig()
    rig.put_group(GROUP, batch_policy(1, 0))
    for host in ["m1", "m2", "l1", "o1"]:
        rig.member(GROUP, String(host))
    rig.hear_report("m1", True, _probe_report(none(), True))
    rig.hear_report("m2", True, _probe_report(macos(), True))
    rig.hear_report("l1", True, _probe_report(linux(), False))
    rig.hear("o1", False, none())
    return rig^


def _probe_of(names: List[String]) -> ScheduleMaintenanceRequest:
    """A `Schedule` of `probe` alone for the hosts `names`, confirmed."""
    var request = hosts_request(names)
    request.kinds = kinds(MaintenanceKind.MAINTENANCE_KIND_PROBE)
    return request^


# Proves: a run of `probe` for hosts named holds each host whose report lists `probe` on demand, waiting with the kind `probe` alone
# though something else is due there; a host whose daemon lists nothing on demand is not in the run, as one with nothing due is not; a
# host whose daemon does not announce `maintenance-v1` is left out with that reason; the run's kinds are `probe`.
# Catches: a probe ordered to a daemon that has none (its hook would halt the host drained with `unsupported_kind`), or a probe run
# that also applies what is due.
def test_a_probe_holds_each_host_named_that_lists_it_and_no_other() raises:
    var rig = _world()
    var response = rig.schedule(_probe_of(ids("m1", "m2", "l1", "o1")))

    var rows = List[RunHost]()
    rows.append(waiting("m1", GROUP, of_kinds(Kind.PROBE)))
    rows.append(waiting("m2", GROUP, of_kinds(Kind.PROBE)))
    rows.append(skipped("o1", GROUP, of_kinds(Kind.PROBE), Skip.NO_MAINTENANCE_V1))
    var wanted = run_of(FIRST, rows^)
    wanted.kinds = of_kinds(Kind.PROBE)
    wanted.host_ids = ids("m1", "m2", "l1", "o1")
    wanted.host_group = String()
    var stored = rig.runs()
    assert_equal(len(stored), 1)
    assert_true(stored[0] == wanted)
    var shown = response.run.value().kinds.copy()
    assert_equal(len(shown), 1)
    assert_equal(shown[0].value, MaintenanceKind.MAINTENANCE_KIND_PROBE)


# Proves: a run of `probe` whose hosts named all list nothing on demand is refused `nothing_due`, and changes nothing.
# Catches: a stored run that can never start a host.
def test_a_probe_of_hosts_that_list_none_is_nothing_due() raises:
    var rig = _world()
    var before = rig.snapshot()
    assert_equal(schedule_refusal(rig, _probe_of(ids("l1"))), _R.MAINTENANCE_REFUSAL_NOTHING_DUE)
    assert_true(rig.snapshot().same(before))


# Proves: `probe` named with another kind, or for a host group, is refused `invalid_request`, and changes nothing.
# Catches: a probe ordered beside an update (the run would drain, install and restart, then probe), or a probe of a whole group by
# mistake.
def test_a_probe_is_named_alone_for_hosts() raises:
    var rig = _world()
    var before = rig.snapshot()
    var with_macos = _probe_of(ids("m2"))
    with_macos.kinds.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS))
    var of_group = taking_last(group_request(GROUP))
    of_group.kinds = kinds(MaintenanceKind.MAINTENANCE_KIND_PROBE)
    assert_equal(schedule_refusal(rig, with_macos^), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_equal(schedule_refusal(rig, of_group^), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_true(rig.snapshot().same(before))


# Proves: the Update button (no kinds) never takes `probe`: a host that lists it on demand and has nothing due is not in the run, and
# one with a macOS update due waits for that alone; a report that lists a `probe` item as due does not make it due.
# Catches: every Mac of a group drained for a probe nobody asked for at each Update.
def test_the_update_button_never_takes_a_probe() raises:
    var rig = _world()
    rig.hear_report("m1", True, _probe_report(kinds(MaintenanceKind.MAINTENANCE_KIND_PROBE), True))
    var update = asking(hosts_request(ids("m1", "m2")))

    var asked = rig.schedule(update^)

    assert_equal(len(asked.hosts), 1)
    assert_true(same_proto(asked.hosts[0], host_proto(waiting("m2", GROUP, of_kinds(Kind.MACOS)))))


# Proves: a host's turn of `probe` starts at a heartbeat whose report lists `probe` on demand, with a `maintain` of the kind `probe`
# alone; at a heartbeat whose report no longer lists it (its daemon replaced by one without it) it is not started, and waits.
# Catches: a daemon sent a kind it does not know, which it refuses, leaving the host's turn stored as staging while nothing runs.
def test_a_probe_turn_starts_only_while_the_report_lists_it() raises:
    var rig = _world()
    _ = rig.schedule(_probe_of(ids("m1")))

    var held = rig.tell("m1", _probe_report(none(), False))
    assert_false(Bool(held))
    assert_true(rig.turn_of("m1").step == Step.WAITING)
    var started = rig.tell("m1", _probe_report(none(), True))
    assert_true(Bool(started))
    assert_equal(started.value().order_id, String(ORDER))
    var sent = started.value().maintain.value().kinds.copy()
    assert_equal(len(sent), 1)
    assert_equal(sent[0].value, MaintenanceKind.MAINTENANCE_KIND_PROBE)
    assert_equal(rig.runs()[0].id, String(RUN))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
