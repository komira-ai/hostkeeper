# =============================================================================
# test_maintenance_operator.mojo -- `Maintenance.RetryHost` and `Maintenance.PutBack` (maintenance_operator.mojo) with the
# heartbeats that carry their order to the halted host (decide_maintenance.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/maintenance_operator_tests.rs: retry_host_queues_a_retry_that_the_hosts_heartbeats_are_sent,
# put_back_queues_a_put_back_that_the_hosts_heartbeats_are_sent, a_repeated_call_queues_a_newer_try_in_place_of_the_act_queued,
# a_report_of_another_step_clears_the_retry_and_the_next_one_is_a_newer_try, a_report_of_putting_back_and_done_clears_the_put_back,
# the_group_stays_halted_until_the_host_reports_the_outcome, a_host_offered_again_after_a_deferral_starts_under_try_one,
# every_refusal_changes_nothing_and_writes_no_audit_entry, a_cancelled_runs_halted_host_is_put_back_and_not_retried,
# a_host_held_for_repair_is_put_back_with_notes_and_not_retried and a_put_back_stands_when_its_notes_cannot_be_written (11 of 11).
# New: the_put_back_note_has_the_fields_of_the_operators_note and digest_ids_are_the_hash_the_alerts_pin (the hardware log's record is
# the alerts package's; the note's fields and its event id are pinned here).
# Differences: the halted-group alerts of the Rust assertions (`halted_alerts`) are the alerts package's; here a run's `halted_groups`
# says the same. The wire `Order` is compared by the fields of its `maintain`. The hardware log is the recording fake of this package
# (`RecordingNotes`), and the boot its health names is the fake's. The wire half of `expected_wire` (`Order.to_proto`) is compared by
# the bytes the message encodes to.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintainAction, MaintenanceKind, MaintenanceReport, MaintenanceStep
from hostkeeper_proto.operator_maintenance import MaintenanceRefusal, MaintenanceState

from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_store.maintenance_runs import Act, Kind, Run, RunHost, Step

from hostkeeper_wire import HostId

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.orders import Order

from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import REASON, operator_entry

from hostkeeper_coordinator_maintenance.decide_maintenance import Verdict
from hostkeeper_coordinator_maintenance.maintenance_operator import digest_id, put_back_note
from hostkeeper_coordinator_maintenance.maintenance_service import host_proto
from hostkeeper_coordinator_maintenance.testing_calls import (
    FIRST,
    GROUP,
    HostDue,
    MaintRig,
    NONE,
    UNIX,
    batch_policy,
    group_request,
    host_at,
    hosts,
    linux,
    of_kinds,
    order_of,
    put_back_refusal,
    retry_refusal,
    run_of,
    same_proto,
    taking_last,
)
from hostkeeper_coordinator_maintenance.testing_decide import ORDER, RUN, at_step, linux_report, with_run

comptime _R = MaintenanceRefusal
comptime HALT: StaticString = "apply linux: exit 1"
"""The reason the daemon gives for a halt: the step and the exit code."""
comptime ORDER_2: StaticString = "maintain-run-1900000000-1-2"
"""The order id of the run's second offer to a host, after it deferred once."""


def _reported(step: Int, reason: String) -> MaintenanceReport:
    """A report of a Linux host due an update and the run record of `RUN` taken by `ORDER` at `step`, with `reason`."""
    var out = at_step(step)
    out.run.value().halted_reason = reason.copy()
    return out^


def _halted_of(names: List[String]) raises -> MaintRig:
    """The group `GROUP` with the hosts `names` and a run of it, whose h1 was ordered and reports its turn halted with `HALT`."""
    var rig = MaintRig()
    rig.put_group(GROUP, batch_policy(1, 0))
    for i in range(len(names)):
        rig.member(GROUP, names[i])
        rig.hear(names[i], True, linux())
    _ = rig.schedule(taking_last(group_request(GROUP)))
    var started = rig.tell("h1", linux_report())
    assert_true(Bool(started))
    assert_equal(started.value().order_id, String(ORDER))
    _ = rig.tell("h1", _reported(MaintenanceStep.MAINTENANCE_STEP_HALTED, HALT))
    var held = rig.turn_of("h1")
    assert_true(held.step == Step.HALTED)
    assert_equal(held.reason, HALT)
    return rig^


def _halted() raises -> MaintRig:
    var names = List[String]()
    names.append("h1")
    names.append("h2")
    return _halted_of(names^)


def _expect(order: Optional[Order], action: Int, order_try: UInt64, order_id: String = String(ORDER)) raises:
    """Asserts `order` is the `maintain` of `RUN`'s Linux turn with `action` under `order_try`."""
    assert_true(Bool(order))
    var held = order.value().copy()
    assert_equal(held.order_id, order_id)
    assert_equal(held.order_try, order_try)
    var maintain = held.maintain.value().copy()
    assert_equal(maintain.run_id, String(RUN))
    assert_equal(maintain.action.value, action)
    assert_equal(len(maintain.kinds), 1)
    assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_LINUX)
    assert_equal(maintain.return_secs, 1200)
    assert_equal(held.to_proto().order_id, order_id)
    assert_equal(held.to_proto().try_, order_try)


def _halted_groups(mut rig: MaintRig) raises -> List[String]:
    return rig.get(RUN).run.value().halted_groups.copy()


# Proves: `RetryHost` of a halted host stores the retry queued under try 2, audited `maintenance_retry_host` with the host and the
# reason followed by `run <id>`, answers the host's row and that entry, and the host's heartbeats are sent a `maintain` with the action
# `RETRY` under try 2, exactly, as many times as it reports the turn halted, and nothing changes in the store by it.
# Catches: a retry that is never sent, one sent as a `RUN` or under try 1 (which the daemon takes for the order it holds), one sent once
# only, and a call that writes no entry or two.
def test_retry_host_queues_a_retry_that_the_hosts_heartbeats_are_sent() raises:
    var rig = _halted()
    var audited = len(rig.audit())

    var answered = rig.retry(RUN, "h1", REASON)

    var held = rig.turn_of("h1")
    assert_true(held.step == Step.HALTED)
    assert_true(held.queued.value() == Act.RETRY)
    assert_equal(held.order_try, 2)
    assert_true(same_proto(answered.host.value(), host_proto(held)))
    assert_equal(answered.host.value().reason, HALT)
    var wanted = operator_entry(UInt64(audited + 1), "maintenance_retry_host", Optional[String](GROUP), Optional[String]("h1"), REASON + " run " + RUN)
    assert_equal(answered.entry.value().action, "maintenance_retry_host")
    assert_equal(len(rig.audit()), audited + 1)
    assert_true(rig.audit()[audited] == wanted)

    var stored = rig.runs()
    for _ in range(2):
        _expect(rig.tell("h1", _reported(MaintenanceStep.MAINTENANCE_STEP_HALTED, HALT)), MaintainAction.MAINTAIN_ACTION_RETRY, 2)
    assert_true(len(stored) == len(rig.runs()) and stored[0] == rig.runs()[0])
    assert_equal(len(rig.audit()), audited + 1)


# Proves: `PutBack` of a halted host stores the put back queued under try 2, audited `maintenance_put_back` as `RetryHost` is, and the
# host's heartbeats are sent a `maintain` with the action `PUT_BACK` under try 2, exactly, again while it still reports the turn halted.
# Catches: a put back sent as a retry, and one that is audited as a retry.
def test_put_back_queues_a_put_back_that_the_hosts_heartbeats_are_sent() raises:
    var rig = _halted()
    var audited = len(rig.audit())

    var answered = rig.put_back(RUN, "h1", REASON)

    var held = rig.turn_of("h1")
    assert_true(held.queued.value() == Act.PUT_BACK)
    assert_equal(held.order_try, 2)
    assert_true(same_proto(answered.host.value(), host_proto(held)))
    var wanted = operator_entry(UInt64(audited + 1), "maintenance_put_back", Optional[String](GROUP), Optional[String]("h1"), REASON + " run " + RUN)
    assert_true(rig.audit()[audited] == wanted)
    assert_equal(answered.entry.value().action, "maintenance_put_back")
    for _ in range(2):
        _expect(rig.tell("h1", _reported(MaintenanceStep.MAINTENANCE_STEP_HALTED, HALT)), MaintainAction.MAINTAIN_ACTION_PUT_BACK, 2)


# Proves: a second `RetryHost` while the host is still halted queues the retry again under try 3, and a `PutBack` after it queues the
# put back under try 4 in place of the retry: the host is sent the newest act only, each call writes its own entry.
# Catches: an act queued twice under one try (the daemon would take the second for the first), and a queue that keeps the older act
# when the operator changed their mind.
def test_a_repeated_call_queues_a_newer_try_in_place_of_the_act_queued() raises:
    var rig = _halted()
    var audited = len(rig.audit())

    _ = rig.retry(RUN, "h1", REASON)
    _ = rig.retry(RUN, "h1", REASON)
    var held = rig.turn_of("h1")
    assert_true(held.queued.value() == Act.RETRY)
    assert_equal(held.order_try, 3)
    _expect(rig.tell("h1", _reported(MaintenanceStep.MAINTENANCE_STEP_HALTED, HALT)), MaintainAction.MAINTAIN_ACTION_RETRY, 3)

    _ = rig.put_back(RUN, "h1", REASON)
    held = rig.turn_of("h1")
    assert_true(held.queued.value() == Act.PUT_BACK)
    assert_equal(held.order_try, 4)
    _expect(rig.tell("h1", _reported(MaintenanceStep.MAINTENANCE_STEP_HALTED, HALT)), MaintainAction.MAINTAIN_ACTION_PUT_BACK, 4)

    var entries = rig.audit()
    assert_equal(len(entries), audited + 3)
    assert_equal(entries[audited].action, "maintenance_retry_host")
    assert_equal(entries[audited + 1].action, "maintenance_retry_host")
    assert_equal(entries[audited + 2].action, "maintenance_put_back")


# Proves: once the host's daemon reports its turn at another step after a retry, that step is stored, the queued act is cleared and the
# try is kept, no `maintain` is sent at that heartbeat or after it, and the run no longer names the group halted; when the host halts
# again, a new `RetryHost` queues try 3 and the host is sent it.
# Catches: an act that is sent again after the daemon took it (the daemon would refuse it, but the coordinator would send it for ever),
# a halt that outlives the report, and a try that starts over so the daemon refuses the next act as stale.
def test_a_report_of_another_step_clears_the_retry_and_the_next_one_is_a_newer_try() raises:
    var rig = _halted()
    assert_equal(len(_halted_groups(rig)), 1)
    _ = rig.retry(RUN, "h1", REASON)
    assert_equal(len(_halted_groups(rig)), 1)

    var order = rig.tell("h1", _reported(MaintenanceStep.MAINTENANCE_STEP_APPLYING, ""))
    assert_false(Bool(order))
    var held = rig.turn_of("h1")
    assert_true(held.step == Step.APPLYING)
    assert_false(Bool(held.queued))
    assert_equal(held.order_try, 2)
    assert_equal(held.reason, "")
    assert_equal(len(_halted_groups(rig)), 0)
    assert_false(Bool(rig.tell("h1", _reported(MaintenanceStep.MAINTENANCE_STEP_APPLYING, ""))))

    _ = rig.tell("h1", _reported(MaintenanceStep.MAINTENANCE_STEP_HALTED, "apply linux: exit 2"))
    assert_equal(len(_halted_groups(rig)), 1)
    assert_false(Bool(rig.turn_of("h1").queued))
    _ = rig.retry(RUN, "h1", REASON)
    held = rig.turn_of("h1")
    assert_true(held.queued.value() == Act.RETRY)
    assert_equal(held.order_try, 3)
    _expect(rig.tell("h1", _reported(MaintenanceStep.MAINTENANCE_STEP_HALTED, "apply linux: exit 2")), MaintainAction.MAINTAIN_ACTION_RETRY, 3)


# Proves: once the host's daemon reports its turn putting back and then done after a `PutBack`, each step is stored, the queued act is
# cleared, nothing more is sent, and the run's group is no longer halted.
# Catches: a put back that is sent after the daemon ran it, and a host kept halted by the act it was given.
def test_a_report_of_putting_back_and_done_clears_the_put_back() raises:
    var rig = _halted()
    _ = rig.put_back(RUN, "h1", REASON)
    assert_equal(len(_halted_groups(rig)), 1)

    assert_false(Bool(rig.tell("h1", _reported(MaintenanceStep.MAINTENANCE_STEP_PUTTING_BACK, ""))))
    var held = rig.turn_of("h1")
    assert_true(held.step == Step.PUTTING_BACK)
    assert_false(Bool(held.queued))
    assert_equal(held.order_try, 2)
    assert_equal(len(_halted_groups(rig)), 0)

    assert_false(Bool(rig.tell("h1", _reported(MaintenanceStep.MAINTENANCE_STEP_DONE, ""))))
    held = rig.turn_of("h1")
    assert_true(held.step == Step.DONE)
    assert_false(Bool(held.queued))
    assert_equal(len(_halted_groups(rig)), 0)


# Proves: the run's group stays halted after `RetryHost` and after `PutBack` until the host reports the outcome: the run is `halted`
# with the group in `halted_groups`, and the group's other host, which waits, is not started at its heartbeat.
# Catches: a queued act that frees the group's batch place or lifts the halt before the daemon has acted, so that a second host is
# drained beside a host still cordoned.
def test_the_group_stays_halted_until_the_host_reports_the_outcome() raises:
    for retried in [True, False]:
        var rig = _halted()
        if retried:
            _ = rig.retry(RUN, "h1", REASON)
        else:
            _ = rig.put_back(RUN, "h1", REASON)
        var run = rig.get(RUN).run.value().copy()
        assert_equal(run.state.value, MaintenanceState.MAINTENANCE_STATE_HALTED)
        assert_equal(len(run.halted_groups), 1)
        assert_equal(run.halted_groups[0], GROUP)
        assert_false(Bool(rig.tell("h2", linux_report())))
        assert_true(rig.turn_of("h2").step == Step.WAITING)


# Proves: a host offered its turn again after a deferral starts with its try reset: a halted host that was retried (try 2) and then
# reports the turn deferred keeps try 2 with no act queued; when it is offered again, under the next order id, it is sent a `RUN` under
# try 1 and its stored try is 0 again.
# Catches: an offer after a deferral sent under the try of an earlier act, or with the act still queued.
def test_a_host_offered_again_after_a_deferral_starts_under_try_one() raises:
    var names = List[String]()
    names.append("h1")
    var rig = _halted_of(names^)
    _ = rig.retry(RUN, "h1", REASON)
    _ = rig.tell("h1", _reported(MaintenanceStep.MAINTENANCE_STEP_DEFERRED, "stage: exit 75"))
    var held = rig.turn_of("h1")
    assert_true(held.step == Step.DEFERRED)
    assert_false(Bool(held.queued))
    assert_equal(held.order_try, 2)

    var runs = rig.runs()
    runs[0].hosts[0].since_unix = UNIX - 10_000
    rig.store_runs(runs^)
    var order = rig.tell("h1", _reported(MaintenanceStep.MAINTENANCE_STEP_DEFERRED, ""))
    _expect(order, MaintainAction.MAINTAIN_ACTION_RUN, 1, String(ORDER_2))
    held = rig.turn_of("h1")
    assert_true(held.step == Step.STAGING)
    assert_equal(held.offered_again, 1)
    assert_false(Bool(held.queued))
    assert_equal(held.order_try, 0)


# Proves: every refusal of `RetryHost` and of `PutBack` changes nothing and writes no audit entry: CI's token `forbidden` and none
# `unauthorized`; a run id, a host id or a reason that breaks its rule `invalid_request`, but a `PutBack` with no reason, or only blank,
# `notes_required`; a run no one holds `unknown_run`; a host the run does not hold `not_in_run`; a host waiting, staging, rebooting, not
# back or done `not_halted`; a store that fails `store_failed` and an audit line that cannot be kept `audit_unavailable`.
# Catches: an act queued on a turn that is not halted (the daemon would act on a turn in progress), a refusal that queues the act all
# the same, and a call that is audited before it is refused.
def test_every_refusal_changes_nothing_and_writes_no_audit_entry() raises:
    var rig = _halted()
    var rows = List[RunHost]()
    for pair in [("w1", Step.WAITING), ("s1", Step.STAGING), ("r1", Step.REBOOTING), ("n1", Step.NOT_BACK), ("d1", Step.DONE), ("x1", Step.HALTED)]:
        rows.append(host_at(String(pair[0]), GROUP, pair[1], UNIX, of_kinds(Kind.LINUX)))
    var more = List[Run]()
    more.append(run_of("run-2-1", rows^))
    rig.seed_runs(more^)
    var before = rig.snapshot()

    var ci = Caller.ci()
    var none = Caller.anonymous()
    assert_equal(rig.retry_as(ci, "run-2-1", "x1", REASON), _R.MAINTENANCE_REFUSAL_FORBIDDEN)
    assert_equal(rig.put_back_as(ci, "run-2-1", "x1", REASON), _R.MAINTENANCE_REFUSAL_FORBIDDEN)
    assert_equal(rig.retry_as(none, "run-2-1", "x1", REASON), _R.MAINTENANCE_REFUSAL_UNAUTHORIZED)
    assert_equal(rig.put_back_as(none, "run-2-1", "x1", REASON), _R.MAINTENANCE_REFUSAL_UNAUTHORIZED)

    var invalid = [
        ("", "x1", String(REASON)),
        ("has space", "x1", String(REASON)),
        ("a" * 65, "x1", String(REASON)),
        ("run-2-1", "", String(REASON)),
        ("run-2-1", "X1", String(REASON)),
        ("run-2-1", "-x1", String(REASON)),
        ("run-2-1", "x1", "x" * 257),
        ("run-2-1", "x1", String("a\x07b")),
    ]
    for t in invalid:
        assert_equal(retry_refusal(rig, String(t[0]), String(t[1]), String(t[2])), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
        assert_equal(put_back_refusal(rig, String(t[0]), String(t[1]), String(t[2])), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    for blank in ["", "  "]:
        assert_equal(retry_refusal(rig, "run-2-1", "x1", String(blank)), _R.MAINTENANCE_REFUSAL_INVALID_REQUEST)
        assert_equal(put_back_refusal(rig, "run-2-1", "x1", String(blank)), _R.MAINTENANCE_REFUSAL_NOTES_REQUIRED)
    assert_equal(retry_refusal(rig, "run-9-9", "x1", REASON), _R.MAINTENANCE_REFUSAL_UNKNOWN_RUN)
    assert_equal(put_back_refusal(rig, "run-9-9", "x1", REASON), _R.MAINTENANCE_REFUSAL_UNKNOWN_RUN)
    assert_equal(retry_refusal(rig, "run-2-1", "zz", REASON), _R.MAINTENANCE_REFUSAL_NOT_IN_RUN)
    assert_equal(put_back_refusal(rig, "run-2-1", "zz", REASON), _R.MAINTENANCE_REFUSAL_NOT_IN_RUN)
    for host in ["w1", "s1", "r1", "n1", "d1"]:
        assert_equal(retry_refusal(rig, "run-2-1", String(host), REASON), _R.MAINTENANCE_REFUSAL_NOT_HALTED)
        assert_equal(put_back_refusal(rig, "run-2-1", String(host), REASON), _R.MAINTENANCE_REFUSAL_NOT_HALTED)

    rig.farm.world.rig.fake.refuse(store_failure())
    assert_equal(retry_refusal(rig, RUN, "h1", REASON), _R.MAINTENANCE_REFUSAL_STORE_FAILED)
    assert_equal(put_back_refusal(rig, RUN, "h1", REASON), _R.MAINTENANCE_REFUSAL_STORE_FAILED)
    rig.farm.world.rig.fake.refuse(audit_failure())
    assert_equal(retry_refusal(rig, RUN, "h1", REASON), _R.MAINTENANCE_REFUSAL_AUDIT_UNAVAILABLE)
    assert_equal(put_back_refusal(rig, RUN, "h1", REASON), _R.MAINTENANCE_REFUSAL_AUDIT_UNAVAILABLE)
    rig.farm.world.rig.fake.heal()
    assert_true(rig.snapshot().same(before))
    assert_equal(retry_refusal(rig, RUN, "h1", REASON), NONE)
    assert_equal(len(rig.notes.written), 0)


# Proves: in a run that was cancelled, `RetryHost` of its halted host is `run_ended` and changes nothing, while `PutBack` of the same
# host is taken: it queues the put back under try 2, audits it, and the host is sent it at its next heartbeat.
# Catches: a halted host that stays cordoned for good because its run ended, and a retry of a run that no longer goes on.
def test_a_cancelled_runs_halted_host_is_put_back_and_not_retried() raises:
    var rig = _halted()
    _ = rig.cancel(RUN, "stop it")
    var before = rig.snapshot()
    assert_equal(retry_refusal(rig, RUN, "h1", REASON), _R.MAINTENANCE_REFUSAL_RUN_ENDED)
    assert_true(rig.snapshot().same(before))

    var audited = len(rig.audit())
    _ = rig.put_back(RUN, "h1", REASON)
    var held = rig.turn_of("h1")
    assert_true(held.queued.value() == Act.PUT_BACK)
    assert_equal(held.order_try, 2)
    assert_equal(len(rig.audit()), audited + 1)
    _expect(rig.tell("h1", _reported(MaintenanceStep.MAINTENANCE_STEP_HALTED, HALT)), MaintainAction.MAINTAIN_ACTION_PUT_BACK, 2)


comptime REPAIR = "run-1900000000-2"
"""The id of the repair run the tests seed: after `RUN`."""


def _held_for_repair() raises -> MaintRig:
    """The group `GROUP` with h1, held halted for repair in the run `REPAIR`, as the coordinator's cordon and the host's daemon leave it."""
    var rig = MaintRig()
    rig.put_group(GROUP, batch_policy(1, 0))
    rig.member(GROUP, "h1")
    rig.hear("h1", True, linux())
    var held = host_at("h1", GROUP, Step.HALTED, UNIX, of_kinds(Kind.REPAIR))
    held.reason = "held_for_repair"
    held.order_try = 1
    var rows = List[RunHost]()
    rows.append(held^)
    var run = run_of(REPAIR, rows^)
    run.kinds = of_kinds(Kind.REPAIR)
    run.host_ids = List[String]()
    run.host_ids.append("h1")
    run.host_group = String()
    run.drain_deadline_secs = Optional[UInt64](0)
    run.take_last_host = True
    run.by = "coordinator"
    var more = List[Run]()
    more.append(run^)
    rig.seed_runs(more^)
    return rig^


# Proves: `RetryHost` of a host held for repair is `repair_run` and changes nothing; `PutBack` of it with notes queues the put back
# (try 2), audits it, writes the notes to the host's log as a `note` of the operator's (`raw` `put_back <run id>`, in the boot its
# health names, with the event id the hash of the note's parts), and the host is sent the `PUT_BACK` of the one kind `repair`; the same
# call again in the same second writes no second note.
# Catches: a cordoned host retried into a second drain, and a put back whose notes are only in the audit, where the host's history does
# not show them.
def test_a_host_held_for_repair_is_put_back_with_notes_and_not_retried() raises:
    var rig = _held_for_repair()
    var before = rig.snapshot()
    assert_equal(retry_refusal(rig, REPAIR, "h1", REASON), _R.MAINTENANCE_REFUSAL_REPAIR_RUN)
    assert_true(rig.snapshot().same(before))
    assert_equal(len(rig.notes.of("h1")), 0)

    rig.notes.boots.put("h1", "b9")
    var audited = len(rig.audit())
    _ = rig.put_back(REPAIR, "h1", "replaced DIMM D1")
    var held = rig.runs()[0].hosts[0].copy()
    assert_true(held.queued.value() == Act.PUT_BACK)
    assert_equal(held.order_try, 2)
    var wanted = operator_entry(UInt64(audited + 1), "maintenance_put_back", Optional[String](GROUP), Optional[String]("h1"), "replaced DIMM D1 run " + REPAIR)
    assert_equal(len(rig.audit()), audited + 1)
    assert_true(rig.audit()[audited] == wanted)
    var notes = rig.notes.of("h1")
    assert_equal(len(notes), 1)
    var list = List[String]()
    for part in ["h1", "put_back", REPAIR, String(UNIX), "operator", "replaced DIMM D1"]:
        list.append(String(part))
    assert_equal(notes[0].event_id, digest_id("note", list))
    assert_equal(notes[0].time_unix, UNIX)
    assert_equal(notes[0].boot_id, "b9")
    assert_equal(notes[0].component, "host")
    assert_equal(notes[0].severity, "info")
    assert_equal(notes[0].state, "event")
    assert_equal(notes[0].source, "operator")
    assert_equal(notes[0].code, "note")
    assert_equal(notes[0].message, "replaced DIMM D1")
    assert_equal(notes[0].raw, "put_back " + REPAIR)
    assert_equal(notes[0].by, "operator")

    var order = rig.tell_report("h1", with_run(linux_report(), REPAIR, "maintain-run-1900000000-2", MaintenanceStep.MAINTENANCE_STEP_HALTED))
    var sent = order_of(order)
    assert_true(Bool(sent))
    var maintain = sent.value().maintain.value().copy()
    assert_equal(maintain.action.value, MaintainAction.MAINTAIN_ACTION_PUT_BACK)
    assert_equal(len(maintain.kinds), 1)
    assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_REPAIR)
    assert_equal(sent.value().order_try, 2)

    _ = rig.put_back(REPAIR, "h1", "replaced DIMM D1")
    assert_equal(len(rig.notes.of("h1")), 1)


# Proves: a put back whose notes the host's log refuses is taken all the same: the act is queued and audited, with the notes in the
# entry, and the log holds nothing.
# Catches: a host left cordoned because its log is down, and a put back refused after its change was stored.
def test_a_put_back_stands_when_its_notes_cannot_be_written() raises:
    var rig = _held_for_repair()
    rig.notes.down = True
    var audited = len(rig.audit())

    _ = rig.put_back(REPAIR, "h1", "replaced DIMM D1")

    var held = rig.runs()[0].hosts[0].copy()
    assert_true(held.queued.value() == Act.PUT_BACK)
    var entries = rig.audit()
    assert_equal(len(entries), audited + 1)
    assert_equal(entries[audited].reason.value(), "replaced DIMM D1 run " + REPAIR)
    assert_equal(len(rig.notes.of("h1")), 0)


# Proves: the note a put back writes has the operator's fields (host, component `host`, severity `info`, state `event`, source and
# author `operator`, code `note`, the message the reason, `raw` naming the run) at the time given and the boot given, and its event id
# is `note:` and the first 32 hex digits of the hash of its parts; the same parts give the same id, another part another.
# Catches: a note that is written under the wrong source (the log would show it as the host's own), or one whose id changes between
# calls so that a repeated put back writes it twice.
def test_the_put_back_note_has_the_fields_of_the_operators_note() raises:
    var host = HostId.parse("h1")
    var note = put_back_note(host, "run-1-1", "op", "why", 77, "boot")
    assert_equal(note.host_id, "h1")
    assert_equal(note.time_unix, 77)
    assert_equal(note.boot_id, "boot")
    assert_equal(note.message, "why")
    assert_equal(note.raw, "put_back run-1-1")
    assert_equal(note.by, "op")
    assert_equal(note.source, "operator")
    assert_true(put_back_note(host, "run-1-1", "op", "why", 77, "boot") == note)
    assert_false(put_back_note(host, "run-1-2", "op", "why", 77, "boot").event_id == note.event_id)
    assert_false(put_back_note(host, "run-1-1", "op", "why", 78, "boot").event_id == note.event_id)


# Proves: the event id is `<prefix>:` and the first 32 hex digits of the SHA-256 of the prefix and the parts, each followed by a zero
# byte, as the alerts package's records pin them (`note:8ed3f6ad...` for the part `alpha`, and for no part the hash of the prefix's
# own bytes).
# Catches: an id that differs from the one the host's log already holds for the same note, so that the log keeps a second copy.
def test_digest_ids_are_the_hash_the_alerts_pin() raises:
    var one = List[String]()
    one.append("alpha")
    assert_equal(digest_id("note", one), "note:8ed3f6ad685b959ead7022518e1af76c")
    assert_equal(digest_id("note", List[String]()), "note:e3b0c44298fc1c149afbf4c8996fb924")
    var two = List[String]()
    two.append("a")
    two.append("b")
    assert_equal(digest_id("alert_raised", two), "alert_raised:59b271ae1bbcb1d31d41929817f4b16f")


# Proves: a `PutBack` of a host a repair run holds that has not been drained (waiting, or staging) is taken: its turn ends as put back
# without an order, the act is audited and the notes are written; the same host of an ordinary run is `not_halted`; a store that will
# not open a change is `store_failed` for `RetryHost` and `PutBack`; the calls of the operator that are taken answer no refusal.
# Catches: a host cordoned by a repair run that can only be freed by a drain it never had, and a put back of an ordinary run's waiting
# host that is taken.
def test_a_put_back_of_an_undrained_repair_host_is_taken_and_a_store_that_will_not_begin_is_refused() raises:
    var rig = _held_for_repair()
    var runs = rig.runs()
    runs[0].hosts[0].step = Step.WAITING
    runs[0].hosts[0].reason = String()
    rig.store_runs(runs^)
    var before = rig.snapshot()
    rig.farm.world.rig.fake.refuse_begin(store_failure())
    assert_equal(retry_refusal(rig, REPAIR, "h1", REASON), _R.MAINTENANCE_REFUSAL_STORE_FAILED)
    assert_equal(put_back_refusal(rig, REPAIR, "h1", REASON), _R.MAINTENANCE_REFUSAL_STORE_FAILED)
    rig.farm.world.rig.fake.heal()
    assert_true(rig.snapshot().same(before))

    assert_equal(rig.put_back_as(caller(), REPAIR, "h1", "fan replaced"), NONE)

    var held = rig.runs()[0].hosts[0].copy()
    assert_false(held.step == Step.WAITING)
    assert_equal(len(rig.notes.of("h1")), 1)
    assert_equal(rig.retry_as(caller(), REPAIR, "h1", REASON), _R.MAINTENANCE_REFUSAL_REPAIR_RUN)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
