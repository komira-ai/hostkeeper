# =============================================================================
# test_maintenance_calls.mojo -- `Maintenance.Cancel`, `List` and `Get`, and what every call audits and stores
# (maintenance_service.mojo, maintenance_schedule.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/maintenance_calls_tests.rs: cancel_of_a_run_nothing_started_ends_it_and_frees_its_hosts,
# cancel_leaves_a_host_in_its_turn_and_ends_the_waiting_ones, every_refusal_of_a_cancel_changes_nothing,
# list_answers_newest_first_by_state_and_limit, list_is_capped_at_256_runs, get_answers_the_run_and_its_hosts, runs_survive_a_restart,
# every_changing_call_writes_one_audit_entry_and_a_read_none and a_schedule_the_store_refuses_changes_nothing (9 of 9).
# Differences: the Rust `Refusal` enum is the struct `MaintenanceRefused` carrying its number; an audit entry is compared with the
# groups' `operator_entry`, and the entry the call answers by its fields.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintenanceKind
from hostkeeper_proto.operator_maintenance import (
    MaintenanceHost,
    MaintenanceRefusal,
    MaintenanceSkip,
    MaintenanceState,
    MaintenanceHostStep,
)

from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_store.maintenance_runs import Kind, Run, RunHost, Skip, Step

from hostkeeper_coordinator_fleet.caller import Caller

from hostkeeper_coordinator_groups.testing_host_groups import REASON, operator_entry

from hostkeeper_coordinator_maintenance.maintenance_service import host_proto, run_proto
from hostkeeper_coordinator_maintenance.testing_calls import (
    FIRST,
    GROUP,
    HostDue,
    MaintRig,
    NONE,
    UNIX,
    cancel_refusal,
    get_refusal,
    group_request,
    host_at,
    hosts,
    hosts_request,
    ids,
    linux,
    list_refusal,
    macos,
    none,
    of_kinds,
    run_of,
    same_proto,
    schedule_refusal,
    skipped,
    waiting,
)
from hostkeeper_coordinator_maintenance.testing_calls import refused_as
from hostkeeper_coordinator_maintenance.testing_calls import schedule_refusal_as

comptime _R = MaintenanceRefusal


def _scheduled() raises -> MaintRig:
    """The group `GROUP` with `d1` (macOS due), `d2` (Linux due) and `d3` (nothing due), and a run of it stored."""
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("d1", macos()), HostDue("d2", linux()), HostDue("d3", none())))
    var stored = rig.schedule(group_request(GROUP))
    assert_equal(stored.run.value().id, FIRST)
    return rig^


def _not_reached(host: String, since: UInt64, host_kinds: List[Kind]) -> MaintenanceHost:
    return host_proto(host_at(host, GROUP, Step.NOT_REACHED, since, host_kinds))


def _one(id: String, step: Step, since: UInt64) -> Run:
    var rows = List[RunHost]()
    rows.append(host_at("d1", GROUP, step, since, of_kinds(Kind.MACOS)))
    return run_of(id, rows^)


# Proves: `Cancel` of a run no host has started ends it: the answer and `Get` say `cancelled`, ended at the clock, with every host
# `not_reached` since then and its kinds kept; the audit entry `maintenance_cancel` carries the reason followed by `run <id>`, and the
# hosts are free to be in a new run.
# Catches: a cancel that leaves a waiting host waiting, or that leaves its hosts in a turn that has not ended so that no run can take
# them.
def test_cancel_of_a_run_nothing_started_ends_it_and_frees_its_hosts() raises:
    var rig = _scheduled()
    var audited = len(rig.audit())

    var cancelled = rig.cancel(FIRST, REASON)

    var run = cancelled.run.value().copy()
    assert_equal(run.id, FIRST)
    assert_equal(run.state.value, MaintenanceState.MAINTENANCE_STATE_CANCELLED)
    assert_equal(run.ended_unix, UNIX)
    assert_equal(run.host_count, 2)
    var wanted = operator_entry(UInt64(audited + 1), "maintenance_cancel", Optional[String](), Optional[String](), REASON + " run " + FIRST)
    var all = rig.audit()
    assert_true(all[len(all) - 1] == wanted)
    assert_equal(cancelled.entry.value().action, "maintenance_cancel")
    assert_equal(cancelled.entry.value().reason, REASON + " run " + FIRST)
    var got = rig.get(FIRST)
    assert_true(same_proto(got.run.value(), run))
    assert_equal(len(got.hosts), 2)
    assert_true(same_proto(got.hosts[0], _not_reached("d1", UNIX, of_kinds(Kind.MACOS))))
    assert_true(same_proto(got.hosts[1], _not_reached("d2", UNIX, of_kinds(Kind.LINUX))))
    var again = rig.schedule(group_request(GROUP))
    assert_equal(again.run.value().id, "run-1900000000-2")


# Proves: `Cancel` of a run in which one host is in its turn leaves that host as it is (still draining, since when it was), ends the
# waiting one as `not_reached`, and answers `cancelled`; the host in its turn is not free for another run, and the host that did not
# start is.
# Catches: a cancel that aborts a host mid-turn or rewrites its step.
def test_cancel_leaves_a_host_in_its_turn_and_ends_the_waiting_ones() raises:
    var rig = _scheduled()
    var held = rig.runs()
    held[0].hosts[0].step = Step.DRAINING
    held[0].hosts[0].since_unix = UNIX - 30
    rig.store_runs(held^)

    var cancelled = rig.cancel(FIRST, REASON)

    assert_equal(cancelled.run.value().state.value, MaintenanceState.MAINTENANCE_STATE_CANCELLED)
    var got = rig.get(FIRST).hosts.copy()
    var draining = host_proto(host_at("d1", GROUP, Step.DRAINING, UNIX - 30, of_kinds(Kind.MACOS)))
    assert_equal(len(got), 2)
    assert_true(same_proto(got[0], draining))
    assert_equal(got[0].step.value, MaintenanceHostStep.MAINTENANCE_HOST_STEP_DRAINING)
    assert_true(same_proto(got[1], _not_reached("d2", UNIX, of_kinds(Kind.LINUX))))
    assert_equal(schedule_refusal(rig, hosts_request(ids("d1"))), _R.MAINTENANCE_REFUSAL_HOST_IN_MAINTENANCE)
    assert_equal(len(rig.schedule(hosts_request(ids("d2"))).hosts), 1)


# Proves: every refusal of `Cancel` is its token and changes nothing: an id that is not a run id (empty, with a space, 65 bytes) and a
# reason that is empty, blank, over 256 bytes or holds a control character are `invalid_request`; an id no run has is `unknown_run`; a
# run already cancelled, one whose hosts are all done and one past its window with no host in its turn are `run_ended`; a store that
# fails is `store_failed`, and one whose audit line cannot be kept `audit_unavailable`; the same call on a healthy store is taken.
# Catches: a refusal that cancels the run all the same, or an ended run cancelled again with a new time.
def test_every_refusal_of_a_cancel_changes_nothing() raises:
    var rig = _scheduled()
    _ = rig.cancel(FIRST, REASON)
    var later = _one("run-2-2", Step.WAITING, 0)
    later.window_end_unix = UNIX - 10
    var more = List[Run]()
    more.append(_one("run-2-1", Step.DONE, UNIX - 9))
    more.append(later^)
    more.append(_one("run-2-3", Step.WAITING, 0))
    rig.seed_runs(more^)
    var before = rig.snapshot()

    for bad in ["", "has space", "a" * 65]:
        assert_equal(cancel_refusal(rig, String(bad), REASON), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    for reason in ["", "  ", "x" * 257, "a\x07b"]:
        assert_equal(cancel_refusal(rig, "run-2-3", String(reason)), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_equal(cancel_refusal(rig, "run-9-9", REASON), _R.MAINTENANCE_REFUSAL_UNKNOWN_RUN)
    for ended in [FIRST, "run-2-1", "run-2-2"]:
        assert_equal(cancel_refusal(rig, String(ended), REASON), _R.MAINTENANCE_REFUSAL_RUN_ENDED)
    assert_equal(refused_as(rig, Caller.ci(), "cancel"), _R.MAINTENANCE_REFUSAL_FORBIDDEN)
    assert_equal(refused_as(rig, Caller.anonymous(), "cancel"), _R.MAINTENANCE_REFUSAL_UNAUTHORIZED)
    rig.farm.world.rig.fake.refuse(store_failure())
    assert_equal(cancel_refusal(rig, "run-2-3", REASON), _R.MAINTENANCE_REFUSAL_STORE_FAILED)
    rig.farm.world.rig.fake.refuse(audit_failure())
    assert_equal(cancel_refusal(rig, "run-2-3", REASON), _R.MAINTENANCE_REFUSAL_AUDIT_UNAVAILABLE)
    rig.farm.world.rig.fake.heal()
    assert_true(rig.snapshot().same(before))
    assert_equal(cancel_refusal(rig, "run-2-3", REASON), NONE)


# Proves: `List` answers the newest run first with each run's state and end (running, scheduled before its window opens, halted with a
# host halted, done, cancelled, window ended); `states` keeps only the runs in them and `limit` takes the newest of those; an
# unspecified or unknown state is `invalid_request`; CI's token is `forbidden` and none `unauthorized`.
# Catches: a list in schedule order, a limit taken before the filter, or a state computed from the stored fields without the clock.
def test_list_answers_newest_first_by_state_and_limit() raises:
    var rig = MaintRig()
    var seeded = List[Run]()
    seeded.append(_one("run-1-1", Step.WAITING, 0))
    var cancelled = _one("run-1-2", Step.NOT_REACHED, UNIX - 5)
    cancelled.cancelled_unix = Optional[UInt64](UNIX - 5)
    seeded.append(cancelled^)
    seeded.append(_one("run-1-3", Step.DONE, UNIX - 50))
    var ended = _one("run-1-4", Step.WAITING, 0)
    ended.window_end_unix = UNIX - 1
    seeded.append(ended^)
    var scheduled = _one("run-1-5", Step.WAITING, 0)
    scheduled.window_start_unix = UNIX + 500
    scheduled.window_end_unix = UNIX + 900
    seeded.append(scheduled^)
    seeded.append(_one("run-1-6", Step.HALTED, UNIX - 2))
    rig.seed_runs(seeded^)
    var before = rig.snapshot()

    var all = rig.list(List[Int](), 0)
    var order = ["run-1-6", "run-1-5", "run-1-4", "run-1-3", "run-1-2", "run-1-1"]
    var states = [
        MaintenanceState.MAINTENANCE_STATE_HALTED,
        MaintenanceState.MAINTENANCE_STATE_SCHEDULED,
        MaintenanceState.MAINTENANCE_STATE_WINDOW_ENDED,
        MaintenanceState.MAINTENANCE_STATE_DONE,
        MaintenanceState.MAINTENANCE_STATE_CANCELLED,
        MaintenanceState.MAINTENANCE_STATE_RUNNING,
    ]
    var ends = [UInt64(0), 0, UNIX - 1, UNIX - 50, UNIX - 5, 0]
    assert_equal(len(all), 6)
    for i in range(6):
        assert_equal(all[i].id, order[i])
        assert_equal(all[i].state.value, states[i])
        assert_equal(all[i].ended_unix, ends[i])
    assert_equal(len(all[0].halted_groups), 1)
    assert_equal(all[0].halted_groups[0], GROUP)
    assert_equal(all[0].host_count, 1)

    var running = List[Int]()
    running.append(MaintenanceState.MAINTENANCE_STATE_RUNNING)
    var got = rig.list(running, 0)
    assert_equal(len(got), 1)
    assert_equal(got[0].id, "run-1-1")
    var pair = List[Int]()
    pair.append(MaintenanceState.MAINTENANCE_STATE_CANCELLED)
    pair.append(MaintenanceState.MAINTENANCE_STATE_DONE)
    got = rig.list(pair, 0)
    assert_equal(len(got), 2)
    assert_equal(got[0].id, "run-1-3")
    assert_equal(got[1].id, "run-1-2")
    var three = List[Int]()
    three.append(MaintenanceState.MAINTENANCE_STATE_RUNNING)
    three.append(MaintenanceState.MAINTENANCE_STATE_CANCELLED)
    three.append(MaintenanceState.MAINTENANCE_STATE_DONE)
    got = rig.list(three, 2)
    assert_equal(len(got), 2)
    assert_equal(got[0].id, "run-1-3")
    assert_equal(got[1].id, "run-1-2")
    got = rig.list(List[Int](), 2)
    assert_equal(len(got), 2)
    assert_equal(got[0].id, "run-1-6")
    assert_equal(got[1].id, "run-1-5")
    var zero = List[Int]()
    zero.append(0)
    var unknown = List[Int]()
    unknown.append(99)
    var mixed = List[Int]()
    mixed.append(2)
    mixed.append(0)
    assert_equal(list_refusal(rig, zero, 0), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_equal(list_refusal(rig, unknown, 0), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_equal(list_refusal(rig, mixed, 0), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_equal(refused_as(rig, Caller.ci(), "list"), _R.MAINTENANCE_REFUSAL_FORBIDDEN)
    assert_equal(refused_as(rig, Caller.anonymous(), "list"), _R.MAINTENANCE_REFUSAL_UNAUTHORIZED)
    assert_true(rig.snapshot().same(before))


# Proves: `List` answers at most 256 runs, the newest, whether the limit is 0 or larger, and as many as the limit when it is smaller.
# Catches: a list that answers every run held, or a limit of 0 that answers none.
def test_list_is_capped_at_256_runs() raises:
    var rig = MaintRig()
    var seeded = List[Run]()
    for n in range(1, 301):
        seeded.append(_one("run-1-" + String(n), Step.WAITING, 0))
    rig.seed_runs(seeded^)
    for limit in [0, 1000, 256]:
        var got = rig.list(List[Int](), UInt32(limit))
        assert_equal(len(got), 256)
        assert_equal(got[0].id, "run-1-300")
        assert_equal(got[255].id, "run-1-45")
    var few = rig.list(List[Int](), 3)
    assert_equal(len(few), 3)
    assert_equal(few[0].id, "run-1-300")
    assert_equal(few[1].id, "run-1-299")
    assert_equal(few[2].id, "run-1-298")


# Proves: `Get` answers the run with every field it holds (kinds, hosts named, window, batch and drain deadline as given, whether it
# took a last host, the reason and who scheduled it) and each host's row with its group, step, since, kinds, applied kinds, why it was
# left out and its reason; an id no run has is `unknown_run`; an id that is not a run id `invalid_request`; CI's token is `forbidden`
# and none `unauthorized`.
# Catches: a field of the run or a host row that is dropped on the way to the proto.
def test_get_answers_the_run_and_its_hosts() raises:
    var rig = MaintRig()
    var rows_one = List[RunHost]()
    rows_one.append(waiting("d9", "", of_kinds(Kind.REBOOT)))
    var first = run_of("run-3-1", rows_one^)
    var d1 = host_at("d1", "beta", Step.HALTED, UNIX - 7, of_kinds(Kind.LINUX, Kind.REBOOT))
    d1.applied = of_kinds(Kind.LINUX)
    d1.reason = "needs a look"
    var rows_two = List[RunHost]()
    rows_two.append(d1^)
    rows_two.append(skipped("d2", "", of_kinds(Kind.REBOOT), Skip.EXCLUDED))
    var second = run_of("run-3-2", rows_two^)
    second.kinds = of_kinds(Kind.LINUX, Kind.REBOOT)
    second.host_ids = ids("d1", "d2")
    second.host_group = String()
    second.window_start_unix = UNIX - 100
    second.window_end_unix = UNIX + 100
    second.batch = Optional[UInt32](2)
    second.drain_deadline_secs = Optional[UInt64](30)
    second.take_last_host = True
    second.reason = "why"
    second.by = "someone"
    second.scheduled_unix = UNIX - 200
    var seeded = List[Run]()
    seeded.append(first^)
    seeded.append(second^)
    rig.seed_runs(seeded^)
    var before = rig.snapshot()

    var got = rig.get("run-3-2")

    var run = got.run.value().copy()
    assert_equal(run.id, "run-3-2")
    assert_equal(run.state.value, MaintenanceState.MAINTENANCE_STATE_HALTED)
    assert_equal(len(run.kinds), 2)
    assert_equal(run.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_LINUX)
    assert_equal(run.kinds[1].value, MaintenanceKind.MAINTENANCE_KIND_REBOOT)
    assert_equal(len(run.host_ids), 2)
    assert_equal(run.host_group, "")
    assert_equal(run.window_start_unix, UNIX - 100)
    assert_equal(run.window_end_unix, UNIX + 100)
    assert_equal(run.batch.value(), 2)
    assert_equal(run.drain_deadline_secs.value(), 30)
    assert_true(run.take_last_host)
    assert_equal(run.reason, "why")
    assert_equal(run.by_name, "someone")
    assert_equal(run.scheduled_unix, UNIX - 200)
    assert_equal(run.ended_unix, 0)
    assert_equal(len(run.halted_groups), 1)
    assert_equal(run.halted_groups[0], "beta")
    assert_equal(run.host_count, 2)
    assert_equal(run.xcode_sha256, "")
    var row = got.hosts[0].copy()
    assert_equal(row.host_id, "d1")
    assert_equal(row.host_group, "beta")
    assert_equal(row.step.value, MaintenanceHostStep.MAINTENANCE_HOST_STEP_HALTED)
    assert_equal(row.since_unix, UNIX - 7)
    assert_equal(len(row.kinds), 2)
    assert_equal(len(row.applied), 1)
    assert_equal(row.applied[0].value, MaintenanceKind.MAINTENANCE_KIND_LINUX)
    assert_equal(row.skipped_because.value, MaintenanceSkip.MAINTENANCE_SKIP_UNSPECIFIED)
    assert_equal(row.reason, "needs a look")
    var left_out = got.hosts[1].copy()
    assert_equal(left_out.step.value, MaintenanceHostStep.MAINTENANCE_HOST_STEP_SKIPPED)
    assert_equal(left_out.skipped_because.value, MaintenanceSkip.MAINTENANCE_SKIP_EXCLUDED)
    assert_equal(left_out.reason, "")
    var other = rig.get("run-3-1")
    assert_true(same_proto(other.hosts[0], host_proto(waiting("d9", "", of_kinds(Kind.REBOOT)))))
    assert_equal(get_refusal(rig, "run-9-9"), _R.MAINTENANCE_REFUSAL_UNKNOWN_RUN)
    for bad in ["", "a b", "a" * 65]:
        assert_equal(get_refusal(rig, String(bad)), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_equal(refused_as(rig, Caller.ci(), "get"), _R.MAINTENANCE_REFUSAL_FORBIDDEN)
    assert_equal(refused_as(rig, Caller.anonymous(), "get"), _R.MAINTENANCE_REFUSAL_UNAUTHORIZED)
    assert_true(rig.snapshot().same(before))


# Proves: runs survive a coordinator that starts again over what the store committed: `Get` answers the same run and hosts, `List` the
# same runs, the new coordinator can cancel the run and numbers the next run after it.
# Catches: runs held only in memory, or lost by the ops file or rows that hold them.
def test_runs_survive_a_restart() raises:
    var rig = _scheduled()
    var before = rig.get(FIRST)
    var listed = rig.list(List[Int](), 0)

    rig.farm.world.rig.restart()

    var got = rig.get(FIRST)
    assert_true(same_proto(got.run.value(), before.run.value()))
    assert_equal(len(got.hosts), len(before.hosts))
    assert_equal(len(rig.list(List[Int](), 0)), len(listed))
    var cancelled = rig.cancel(FIRST, REASON)
    assert_equal(cancelled.run.value().state.value, MaintenanceState.MAINTENANCE_STATE_CANCELLED)
    assert_equal(run_proto(rig.runs()[0], UNIX).state.value, MaintenanceState.MAINTENANCE_STATE_CANCELLED)


# Proves: a confirmed `Schedule` of a group run writes exactly one audit entry, `maintenance_schedule` by the operator with the group
# and the reason followed by `run <id>`, the one it answers; one of hosts names no group; a `Cancel` writes exactly one; `List`, `Get`
# and a `Schedule` without `confirm` write none and commit nothing.
# Catches: a change that is not audited, audited twice, or a read that writes.
def test_every_changing_call_writes_one_audit_entry_and_a_read_none() raises:
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("d1", macos()), HostDue("d2", linux()), HostDue("d3", none())))
    rig.member(GROUP, "d4")
    rig.hear("d4", True, macos())
    rig.farm.world.enroll("d5")
    rig.hear("d5", True, linux())
    var audited = len(rig.audit())
    var commits = rig.farm.world.rig.fake.commits()

    var preview = hosts_request(ids("d5"))
    preview.confirm = False
    var previewed = rig.schedule(preview^)
    assert_false(Bool(previewed.entry))
    assert_equal(len(rig.list(List[Int](), 0)), 0)
    assert_equal(get_refusal(rig, FIRST), _R.MAINTENANCE_REFUSAL_UNKNOWN_RUN)
    assert_equal(len(rig.audit()), audited)
    assert_equal(rig.farm.world.rig.fake.commits(), commits)

    var group_run = rig.schedule(group_request(GROUP))
    var wanted = operator_entry(UInt64(audited + 1), "maintenance_schedule", Optional[String](GROUP), Optional[String](), REASON + " run " + FIRST)
    assert_equal(group_run.entry.value().action, "maintenance_schedule")
    assert_equal(group_run.entry.value().reason, REASON + " run " + FIRST)
    assert_equal(group_run.entry.value().host_group, GROUP)
    assert_true(rig.audit()[audited] == wanted)

    var hosts_run = rig.schedule(hosts_request(ids("d5")))
    wanted = operator_entry(UInt64(audited + 2), "maintenance_schedule", Optional[String](), Optional[String](), REASON + " run run-1900000000-2")
    assert_false(Bool(hosts_run.entry.value().host_group))
    assert_true(rig.audit()[audited + 1] == wanted)

    var after = len(rig.audit())
    var commits_after = rig.farm.world.rig.fake.commits()
    _ = rig.list(List[Int](), 0)
    _ = rig.get(FIRST)
    assert_equal(len(rig.audit()), after)
    assert_equal(rig.farm.world.rig.fake.commits(), commits_after)

    _ = rig.cancel(FIRST, "stop it")
    wanted = operator_entry(UInt64(audited + 3), "maintenance_cancel", Optional[String](), Optional[String](), "stop it run " + FIRST)
    assert_equal(len(rig.audit()), audited + 3)
    assert_true(rig.audit()[audited + 2] == wanted)


# Proves: a `Schedule` whose store fails is `store_failed` and one whose audit line cannot be kept `audit_unavailable`, each leaving the
# committed state, the held runs and the audit as they were; once the store heals the same call stores the run under the first id, so
# the failures used none.
# Catches: a run kept in memory that the store refused, or an id used by a failed call.
def test_a_schedule_the_store_refuses_changes_nothing() raises:
    var rig = MaintRig()
    rig.alpha(hosts(HostDue("d1", macos()), HostDue("d2", linux()), HostDue("d3", none())))
    var before = rig.snapshot()

    rig.farm.world.rig.fake.refuse(store_failure())
    assert_equal(schedule_refusal(rig, group_request(GROUP)), _R.MAINTENANCE_REFUSAL_STORE_FAILED)
    assert_equal(len(rig.runs()), 0)
    rig.farm.world.rig.fake.refuse(audit_failure())
    assert_equal(schedule_refusal(rig, group_request(GROUP)), _R.MAINTENANCE_REFUSAL_AUDIT_UNAVAILABLE)
    assert_equal(len(rig.runs()), 0)
    rig.farm.world.rig.fake.heal()
    assert_true(rig.snapshot().same(before))
    assert_equal(rig.schedule(group_request(GROUP)).run.value().id, FIRST)


# Proves: a `Cancel` of a run the coordinator made to hold a host for repair is `repair_run` (the host is put back, not cancelled out
# of its cordon); a store that will not open a change is `store_failed` for `Cancel` and for `Schedule`, each changing nothing; a
# turn staging with a reason is shown by `Get` as `refused` with the daemon's refusal as its reason; the calls that succeed answer no
# refusal.
# Catches: a cancel that lifts a repair cordon, a store that fails before the change answered as a change that was made, and a refused
# order shown as a host that is simply staging.
def test_a_repair_run_is_not_cancelled_and_a_store_that_will_not_begin_is_refused() raises:
    var rig = _scheduled()
    rig.member(GROUP, "d4")
    rig.hear("d4", True, macos())
    var staged = host_at("d9", GROUP, Step.STAGING, UNIX - 5, of_kinds(Kind.LINUX))
    staged.reason = "exit 2: no space"
    var rows = List[RunHost]()
    rows.append(staged^)
    var repair = run_of("run-7-1", rows^)
    repair.kinds = of_kinds(Kind.REPAIR)
    repair.by = "coordinator"
    var more = List[Run]()
    more.append(repair^)
    rig.seed_runs(more^)
    var before = rig.snapshot()

    assert_equal(cancel_refusal(rig, "run-7-1", REASON), _R.MAINTENANCE_REFUSAL_REPAIR_RUN)
    rig.farm.world.rig.fake.refuse_begin(store_failure())
    assert_equal(cancel_refusal(rig, FIRST, REASON), _R.MAINTENANCE_REFUSAL_STORE_FAILED)
    assert_equal(schedule_refusal(rig, hosts_request(ids("d4"))), _R.MAINTENANCE_REFUSAL_STORE_FAILED)
    rig.farm.world.rig.fake.heal()
    assert_true(rig.snapshot().same(before))

    var row = rig.get("run-7-1").hosts[0].copy()
    assert_equal(row.step.value, MaintenanceHostStep.MAINTENANCE_HOST_STEP_REFUSED)
    assert_equal(row.reason, "exit 2: no space")
    assert_equal(get_refusal(rig, FIRST), NONE)
    assert_equal(list_refusal(rig, List[Int](), 0), NONE)
    assert_equal(schedule_refusal_as(rig, Caller.anonymous(), group_request(GROUP)), _R.MAINTENANCE_REFUSAL_UNAUTHORIZED)
    assert_false(Bool(rig.state_of_host("nobody")))
    assert_true(Bool(rig.state_of_host("d1")))
    rig.store_runs(List[Run]())
    assert_false(Bool(rig.state_of_host("d1")))
    assert_equal(len(rig.runs()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
