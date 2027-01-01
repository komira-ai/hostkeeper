# =============================================================================
# test_maintenance_schedule.mojo -- `Maintenance.Schedule`: which hosts a run takes and which it leaves out (maintenance_schedule.mojo).
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/maintenance_service_tests.rs that are about the hosts a run holds:
# a_group_run_has_a_row_for_each_host_with_something_due, a_run_of_hosts_keeps_the_ids_as_named_and_its_rows_by_id,
# the_kinds_of_a_row_are_the_due_kinds_once_and_of_those_asked, the_update_button_is_a_schedule_of_every_due_kind_with_the_groups_batch,
# a_window_batch_and_drain_deadline_are_stored_as_given, a_run_may_take_a_groups_last_host_only_when_told,
# a_daemon_without_maintenance_v1_is_skipped_and_an_unheard_host_is_not_in_the_run, a_held_or_excluded_host_is_skipped_with_its_reason
# and a_hold_by_group_or_role_skips_and_a_run_of_skipped_hosts_has_nothing_due. The refusals are test_maintenance_schedule_refusals.mojo's.
# Differences: the world is the groups' world over the fleet's fake clock (the wall clock reads 1_900_000_000); a host is heard by a real
# heartbeat of the fleet, its report settled into the kept reports first.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintenanceKind
from hostkeeper_proto.operator_maintenance import MaintenanceHost, MaintenanceRefusal, MaintenanceState

from hostkeeper_coordinator_store.holds import HoldScope
from hostkeeper_coordinator_store.maintenance_runs import Kind, RunHost, Skip, Step

from hostkeeper_coordinator_groups.testing_host_groups import World

from hostkeeper_coordinator_maintenance.maintenance_effective import effective
from hostkeeper_coordinator_maintenance.maintenance_service import host_proto, run_proto
from hostkeeper_coordinator_maintenance.testing_calls import (
    FIRST,
    GROUP,
    HostDue,
    MaintRig,
    NONE,
    UNIX,
    asking,
    batch_policy,
    group_request,
    hold_host,
    hosts,
    hosts_request,
    ids,
    kinds,
    linux,
    linux_reboot,
    macos,
    macos_linux,
    naming,
    none,
    of_kinds,
    one_host,
    run_of,
    same_proto,
    same_runs,
    schedule_refusal,
    seed_exclusion,
    seed_hold,
    skipped,
    taking_last,
    waiting,
)
from hostkeeper_wire import Platform

comptime _R = MaintenanceRefusal


def _rows(*held: RunHost) -> List[RunHost]:
    var out = List[RunHost]()
    for h in held:
        out.append(h.copy())
    return out^


def _same_hosts(got: List[MaintenanceHost], wanted: List[RunHost]) raises -> Bool:
    if len(got) != len(wanted):
        return False
    for i in range(len(got)):
        if not same_proto(got[i], host_proto(wanted[i])):
            return False
    return True


# Proves: a `Schedule` of a group with two hosts that have something due and one with nothing due stores one run with exactly two
# host rows (each waiting, since 0, its group, and the kinds its report lists due), none for the third, and answers the run as stored:
# its id, `running`, two hosts, and the run's fields as the request gave them.
# Catches: a run that holds a row for a host with nothing due, or rows whose kinds are not the host's own.
def test_a_group_run_has_a_row_for_each_host_with_something_due() raises:
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("d1", macos()), HostDue("d2", linux_reboot()), HostDue("d3", none())))

    var response = rig.schedule(group_request(GROUP))

    var rows = _rows(
        waiting("d1", GROUP, of_kinds(Kind.MACOS)), waiting("d2", GROUP, of_kinds(Kind.LINUX, Kind.REBOOT))
    )
    var stored = rig.runs()
    assert_equal(len(stored), 1)
    assert_true(stored[0] == run_of(FIRST, rows.copy()))
    assert_true(_same_hosts(response.hosts, rows))
    var run = response.run.value().copy()
    assert_true(same_proto(run, run_proto(stored[0], UNIX)))
    assert_equal(run.id, FIRST)
    assert_equal(run.state.value, MaintenanceState.MAINTENANCE_STATE_RUNNING)
    assert_equal(run.host_count, 2)
    assert_equal(run.host_group, GROUP)
    assert_equal(run.scheduled_unix, UNIX)
    assert_equal(run.by_name, "operator")
    assert_equal(run.reason, "for the tests")
    assert_true(Bool(response.entry))


# Proves: a `Schedule` of hosts keeps the ids as named in the run and puts one row for each host that has something due, by host id,
# each in the group it is enrolled in; a host named with nothing due has no row; the run names no group.
# Catches: ids that are sorted or dropped in the run's `host_ids`, or rows in the order named.
def test_a_run_of_hosts_keeps_the_ids_as_named_and_its_rows_by_id() raises:
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("d1", macos()), HostDue("d2", linux()), HostDue("d3", none())))

    var response = rig.schedule(hosts_request(ids("d2", "d1", "d3")))

    var wanted = run_of(FIRST, _rows(waiting("d1", GROUP, of_kinds(Kind.MACOS)), waiting("d2", GROUP, of_kinds(Kind.LINUX))))
    wanted.host_ids = ids("d2", "d1", "d3")
    wanted.host_group = String()
    var stored = rig.runs()
    assert_equal(len(stored), 1)
    assert_true(stored[0] == wanted)
    assert_equal(len(response.hosts), 2)


# Proves: a report that lists a kind twice, or in another order, gives the kind once and in the order of the kinds; a `Schedule` that
# names kinds takes the due kinds of those alone, and a host with none of them due is not in the run; when no host has one the run is
# `nothing_due`.
# Catches: a row whose kinds repeat, or a run of kinds the request did not ask for.
def test_the_kinds_of_a_row_are_the_due_kinds_once_and_of_those_asked() raises:
    var rig = MaintRig()
    var reboot_linux = kinds(
        MaintenanceKind.MAINTENANCE_KIND_REBOOT, MaintenanceKind.MAINTENANCE_KIND_LINUX, MaintenanceKind.MAINTENANCE_KIND_LINUX
    )
    rig.alpha(hosts(HostDue("d1", linux()), HostDue("d2", reboot_linux^), HostDue("d3", none())))
    var before = rig.snapshot()

    var every = rig.schedule(asking(group_request(GROUP)))
    assert_true(
        _same_hosts(
            every.hosts,
            _rows(waiting("d1", GROUP, of_kinds(Kind.LINUX)), waiting("d2", GROUP, of_kinds(Kind.LINUX, Kind.REBOOT))),
        )
    )
    var reboot = rig.schedule(
        asking(naming(group_request(GROUP), kinds(MaintenanceKind.MAINTENANCE_KIND_REBOOT)))
    )
    assert_true(_same_hosts(reboot.hosts, _rows(waiting("d2", GROUP, of_kinds(Kind.REBOOT)))))
    assert_equal(
        schedule_refusal(rig, naming(group_request(GROUP), kinds(MaintenanceKind.MAINTENANCE_KIND_MACOS))),
        _R.MAINTENANCE_REFUSAL_NOTHING_DUE,
    )
    assert_true(rig.snapshot().same(before))


# Proves: the Update button, a `Schedule` that names no kind, no window, no batch and no drain deadline, takes the same hosts with the
# same kinds as a `Schedule` that names every due kind; it stores a running run of no kinds and window 0 whose batch and drain
# deadline are absent, which means each group's, and the batch that applies is the group's (3, as the group's policy says).
# Catches: an Update button that stores a batch or drain deadline of its own, or one that takes other hosts than naming the kinds does.
def test_the_update_button_is_a_schedule_of_every_due_kind_with_the_groups_batch() raises:
    var rig = MaintRig()
    rig.alpha(
        hosts(
            HostDue("d1", macos()),
            HostDue("d2", linux_reboot()),
            HostDue("d3", macos_linux()),
            HostDue("d4", none()),
        )
    )
    var every = kinds(
        MaintenanceKind.MAINTENANCE_KIND_MACOS, MaintenanceKind.MAINTENANCE_KIND_LINUX, MaintenanceKind.MAINTENANCE_KIND_REBOOT
    )
    var named = rig.schedule(asking(naming(group_request(GROUP), every^)))
    assert_equal(named.run.value().id, "")

    var button = rig.schedule(group_request(GROUP))

    assert_equal(len(button.hosts), 3)
    assert_equal(len(named.hosts), 3)
    for i in range(3):
        assert_true(same_proto(button.hosts[i], named.hosts[i]))
    var stored = rig.runs()
    assert_equal(len(stored), 1)
    assert_equal(len(stored[0].kinds), 0)
    assert_false(Bool(stored[0].batch))
    assert_false(Bool(stored[0].drain_deadline_secs))
    assert_equal(stored[0].window_start_unix, 0)
    assert_equal(stored[0].window_end_unix, 0)
    assert_false(stored[0].take_last_host)
    var shown = button.run.value().copy()
    assert_equal(shown.state.value, MaintenanceState.MAINTENANCE_STATE_RUNNING)
    assert_false(Bool(shown.batch))
    assert_false(Bool(shown.drain_deadline_secs))
    assert_equal(len(shown.kinds), 0)
    var group = rig.farm.world.group(GROUP)
    assert_equal(effective(group, Platform.LINUX_X86_64).batch, 3)


# Proves: a window, a batch and a drain deadline of 0 are stored as given (the run is `scheduled` while its window has not opened and
# ends at no time yet), the largest batch 10000 and the smallest 1 are taken, and a call that is only asked about answers the same run
# with no id.
# Catches: a batch or drain deadline that is replaced by the group's at schedule time, or a window that is dropped.
def test_a_window_batch_and_drain_deadline_are_stored_as_given() raises:
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("d1", macos()), HostDue("d2", none())))
    for batch in [UInt32(1), UInt32(10_000)]:
        var edge = group_request(GROUP)
        edge.batch = Optional[UInt32](batch)
        _ = rig.schedule(asking(edge^))

    var request = group_request(GROUP)
    request.window_start_unix = UNIX + 100
    request.window_end_unix = UNIX + 1_000
    request.batch = Optional[UInt32](5)
    request.drain_deadline_secs = Optional[UInt64](0)
    var response = rig.schedule(request^)

    var wanted = run_of(FIRST, _rows(waiting("d1", GROUP, of_kinds(Kind.MACOS))))
    wanted.window_start_unix = UNIX + 100
    wanted.window_end_unix = UNIX + 1_000
    wanted.batch = Optional[UInt32](5)
    wanted.drain_deadline_secs = Optional[UInt64](0)
    var stored = rig.runs()
    assert_equal(len(stored), 1)
    assert_true(stored[0] == wanted)
    var run = response.run.value().copy()
    assert_equal(run.state.value, MaintenanceState.MAINTENANCE_STATE_SCHEDULED)
    assert_equal(run.ended_unix, 0)
    assert_equal(run.window_start_unix, UNIX + 100)
    assert_equal(run.window_end_unix, UNIX + 1_000)
    assert_equal(run.batch.value(), 5)
    assert_equal(run.drain_deadline_secs.value(), 0)


# Proves: a group of one host is refused `last_host` without `take_last_host` and stored with it (the run says it took the last host);
# a group of three whose three hosts are due is refused `last_host` by group and by naming the three hosts, and asking with
# `take_last_host` is answered; a group of three with two due is taken; each refusal changes nothing.
# Catches: a run that takes every host of a group without being told it may.
def test_a_run_may_take_a_groups_last_host_only_when_told() raises:
    var rig = MaintRig()
    rig.fleet("solo", hosts(HostDue("d1", macos())))
    rig.fleet("trio", hosts(HostDue("d2", macos()), HostDue("d3", linux()), HostDue("d4", linux_reboot())))
    rig.fleet("pair", hosts(HostDue("d5", macos()), HostDue("d6", macos()), HostDue("d7", none())))
    var before = rig.snapshot()

    assert_equal(schedule_refusal(rig, group_request("solo")), _R.MAINTENANCE_REFUSAL_LAST_HOST)
    assert_equal(schedule_refusal(rig, group_request("trio")), _R.MAINTENANCE_REFUSAL_LAST_HOST)
    assert_equal(schedule_refusal(rig, hosts_request(ids("d2", "d3", "d4"))), _R.MAINTENANCE_REFUSAL_LAST_HOST)
    assert_true(rig.snapshot().same(before))
    _ = rig.schedule(taking_last(asking(group_request("trio"))))
    assert_true(rig.snapshot().same(before))

    _ = rig.schedule(group_request("pair"))
    var response = rig.schedule(taking_last(group_request("solo")))

    var stored = rig.runs()
    assert_equal(len(stored), 2)
    assert_false(stored[0].take_last_host)
    assert_true(stored[1].take_last_host)
    assert_equal(stored[1].host_group, "solo")
    assert_true(response.run.value().take_last_host)


# Proves: a host whose daemon does not announce `maintenance-v1` is in the run, skipped `no_maintenance_v1`, with the kinds the request
# named (none when it named none) and since 0; a host the coordinator never heard is not in the run; a host with nothing due is not
# either; the host that is due waits.
# Catches: an old daemon that gets an order it cannot read, or one that is silently left out of the run so that the operator is not
# told.
def test_a_daemon_without_maintenance_v1_is_skipped_and_an_unheard_host_is_not_in_the_run() raises:
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("d1", macos()), HostDue("d4", none())))
    rig.member(GROUP, "d2")
    rig.hear("d2", False, none())
    rig.member(GROUP, "d3")

    var named = naming(group_request(GROUP), kinds(MaintenanceKind.MAINTENANCE_KIND_MACOS))
    var response = rig.schedule(named^)

    var rows = _rows(
        waiting("d1", GROUP, of_kinds(Kind.MACOS)), skipped("d2", GROUP, of_kinds(Kind.MACOS), Skip.NO_MAINTENANCE_V1)
    )
    var wanted = run_of(FIRST, rows.copy())
    wanted.kinds = of_kinds(Kind.MACOS)
    var stored = rig.runs()
    assert_equal(len(stored), 1)
    assert_true(stored[0] == wanted)
    assert_true(_same_hosts(response.hosts, rows))

    var other = MaintRig()
    other.alpha(hosts(HostDue("d1", macos()), HostDue("d4", none())))
    other.member(GROUP, "d2")
    other.hear("d2", False, none())
    var asked = other.schedule(asking(group_request(GROUP)))
    assert_true(
        _same_hosts(
            asked.hosts,
            _rows(waiting("d1", GROUP, of_kinds(Kind.MACOS)), skipped("d2", GROUP, List[Kind](), Skip.NO_MAINTENANCE_V1)),
        )
    )


# Proves: a host a hold stands on (a `Services.Hold` of one host, or a hold of a host recorded on another package) is skipped `held`,
# and one excluded from a package skipped `excluded`, each for any package; a host both held and excluded is `held`; the other hosts
# wait.
# Catches: a held or excluded host that is ordered, or one left out without the reason.
def test_a_held_or_excluded_host_is_skipped_with_its_reason() raises:
    var rig = MaintRig()
    rig.alpha(
        hosts(
            HostDue("d1", macos()),
            HostDue("d2", macos()),
            HostDue("d3", macos()),
            HostDue("d4", macos()),
            HostDue("d5", macos()),
            HostDue("d6", none()),
        )
    )
    hold_host(rig, "web", "d2")
    seed_exclusion(rig, "db", "d2")
    seed_exclusion(rig, "db", "d3")
    seed_hold(rig, "db", HoldScope.host("d4"))

    _ = rig.schedule(group_request(GROUP))

    var macos_only = of_kinds(Kind.MACOS)
    var wanted = run_of(
        FIRST,
        _rows(
            waiting("d1", GROUP, macos_only),
            skipped("d2", GROUP, macos_only, Skip.HELD),
            skipped("d3", GROUP, macos_only, Skip.EXCLUDED),
            skipped("d4", GROUP, macos_only, Skip.HELD),
            waiting("d5", GROUP, macos_only),
        ),
    )
    var stored = rig.runs()
    assert_equal(len(stored), 1)
    assert_true(stored[0] == wanted)


# Proves: a hold of a group's name covers a host in that group and a hold of a role covers a host in no group of that role, each
# skipped `held`; a call whose every due host is skipped is `nothing_due` and changes nothing.
# Catches: a role hold read against a host that is in a group, or a run with only skipped hosts.
def test_a_hold_by_group_or_role_skips_and_a_run_of_skipped_hosts_has_nothing_due() raises:
    var rig = MaintRig()
    # d9 is heard before any group exists, so its role is the certificate's, `storage`; a host heard once the coordinator holds a
    # group has the name of its group as its role.
    rig.farm.world.enroll("d9")
    rig.hear("d9", True, macos())
    rig.alpha(hosts(HostDue("d1", macos()), HostDue("d2", none())))
    seed_hold(rig, "db", HoldScope.role("storage"))
    var before = rig.snapshot()
    assert_equal(schedule_refusal(rig, hosts_request(ids("d9"))), _R.MAINTENANCE_REFUSAL_NOTHING_DUE)
    var grouped = rig.schedule(asking(hosts_request(ids("d1"))))
    assert_true(_same_hosts(grouped.hosts, _rows(waiting("d1", GROUP, of_kinds(Kind.MACOS)))))
    assert_true(rig.snapshot().same(before))

    seed_hold(rig, "db", HoldScope.role(GROUP))
    var after = rig.snapshot()
    assert_equal(schedule_refusal(rig, group_request(GROUP)), _R.MAINTENANCE_REFUSAL_NOTHING_DUE)
    assert_true(rig.snapshot().same(after))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
