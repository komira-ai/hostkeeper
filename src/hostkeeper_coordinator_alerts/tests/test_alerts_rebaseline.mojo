# =============================================================================
# test_alerts_rebaseline.mojo -- `Alerts.Rebaseline` over a coordinator, and the failures of the audit, the hardware event log and the
# baseline store under both calls: a rebaseline that ends the open capacity assertion and confirms the baseline, one that has nothing open,
# a host with no capacity report, the audit that cannot be appended, a log that cannot be written and a baseline store that fails.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_rebaseline_tests.rs: a_rebaseline_ends_the_open_capacity_assertion_and_confirms_the_baseline,
# a_rebaseline_with_nothing_open_confirms_the_baseline_and_is_about_no_record, a_host_with_no_capacity_report_is_unknown_to_a_rebaseline,
# both_calls_are_audit_unavailable_when_the_audit_cannot_be_appended, a_log_that_cannot_be_written_is_store_failed_and_the_audit_entry_stands
# and a_baseline_store_that_fails_is_store_failed_and_one_that_loses_the_host_is_unknown (6 of 6). The helpers are those of
# test_alerts_notes.mojo (testing_notes.mojo).
#
# Differences: the audit file that takes no lines is the fake store refusing the audit's lines (`refuse_lines`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import AlertKind, AlertsRefusal

from hostkeeper_coordinator_store.fake import audit_failure

from hostkeeper_coordinator_alerts.baseline import HostBaseline, Open
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.log_records import digest_id
from hostkeeper_coordinator_alerts.testing_alerts import one_record
from hostkeeper_coordinator_alerts.testing_notes import (
    FINDING,
    NOTES,
    NOW,
    NoteRig,
    capacity_of,
    dimm,
    short_baseline,
    short_record,
    same_entry,
)

comptime _R = AlertsRefusal
comptime _NONE = -1
comptime _SHORT = "capacity_short/memory"


# Proves: a rebaseline of a host with an open `capacity_short` audits `alert_rebaseline` (one entry, answered as the ring holds it),
# replaces the baseline by the last report and confirms it, keeps the installed memory, ends the open assertion with a record about it,
# writes one note (about the assertion it ended, raw `rebaseline`, component `memory`, every other field as an acknowledgement's), and the
# `capacity_regressed` alert is gone.
# Catches: a rebaseline that leaves the assertion open, one that loses the installed memory, a note about no assertion, and an alert that
# stands after its condition was accepted.
def test_a_rebaseline_ends_the_open_capacity_assertion_and_confirms_the_baseline() raises:
    var rig = NoteRig()
    rig.write("d1", one_record(short_record()))
    rig.baselines.put("d1", short_baseline())
    assert_true(Bool(rig.alert_of(AlertKind.ALERT_KIND_CAPACITY_REGRESSED, _SHORT)))

    var done = rig.rebaselined("d1", NOTES)

    var entries = rig.audited()
    assert_equal(len(entries), 1)
    assert_true(same_entry(done.entry, entries[0]))
    assert_equal(entries[0].action, "alert_rebaseline")
    assert_equal(entries[0].by, "operator")
    assert_equal(entries[0].node_id.value(), "d1")
    assert_equal(entries[0].reason.value(), NOTES)
    var stored = rig.baselines.get("d1")
    var held = stored.take()
    assert_true(held.confirmed)
    assert_true(held.high == capacity_of(251_543_660))
    assert_true(held.last == capacity_of(251_543_660))
    assert_equal(len(held.open), 0)
    assert_equal(held.installed_memory_bytes, 274_877_906_944)
    assert_equal(held.memory_modules, 16)
    var ended = False
    var records = rig.records_of("d1")
    for i in range(len(records)):
        if records[i].state == "deasserted" and records[i].about == "baseline:short":
            ended = True
    assert_true(ended)
    var want = Record()
    want.host_id = "d1"
    var parts = List[String]()
    parts.append("d1")
    parts.append("")
    parts.append("rebaseline")
    parts.append(String(NOW))
    parts.append("operator")
    parts.append(String(NOTES))
    want.event_id = digest_id("note", parts)
    want.time_unix = NOW
    want.observed_unix = NOW
    want.component = "memory"
    want.severity = "info"
    want.state = "event"
    want.source = "operator"
    want.code = "note"
    want.message = String(NOTES)
    want.raw = "rebaseline"
    want.about = "baseline:short"
    want.by = "operator"
    assert_equal(rig.notes(), one_record(want^))
    assert_false(Bool(rig.alert_of(AlertKind.ALERT_KIND_CAPACITY_REGRESSED, _SHORT)))


# Proves: a rebaseline of a host with nothing open confirms its baseline and writes a note about no record.
# Catches: a rebaseline that needs an open assertion, and a note about a record that is not there.
def test_a_rebaseline_with_nothing_open_confirms_the_baseline_and_is_about_no_record() raises:
    var rig = NoteRig()
    var quiet = short_baseline()
    quiet.open = List[Open]()
    rig.baselines.put("d1", quiet)

    _ = rig.rebaselined("d1", NOTES)

    assert_true(rig.baselines.get("d1").value().confirmed)
    var written = rig.notes()
    assert_equal(len(written), 1)
    assert_equal(written[0].about, "")
    assert_equal(written[0].raw, "rebaseline")


# Proves: a host the coordinator holds no baseline of, and one whose baseline holds no capacity report (only the installed memory its
# inventory record gave), is `unknown_host`, and a refused call writes no audit entry and no note.
# Catches: a baseline of nothing confirmed by a call, which would judge every later report against an empty one.
def test_a_host_with_no_capacity_report_is_unknown_to_a_rebaseline() raises:
    var rig = NoteRig()
    assert_equal(rig.rebase("d1", NOTES), _R.ALERTS_REFUSAL_UNKNOWN_HOST)
    var seeded = HostBaseline()
    seeded.installed_memory_bytes = 274_877_906_944
    seeded.memory_modules = 16
    rig.baselines.put("d1", seeded)
    assert_equal(rig.rebase("d1", NOTES), _R.ALERTS_REFUSAL_UNKNOWN_HOST)
    assert_equal(len(rig.audited()), 0)
    assert_equal(len(rig.notes()), 0)
    assert_true(rig.baselines.get("d1").value() == seeded)


# Proves: with the audit taking no lines, an acknowledgement and a rebaseline are `audit_unavailable` and change nothing (no note, the
# baseline as it was, no entry); once the audit takes lines again the same calls are made.
# Catches: a note or a rebaseline that stands with no audit line of who made it, and a refusal reported as `store_failed`.
def test_both_calls_are_audit_unavailable_when_the_audit_cannot_be_appended() raises:
    var rig = NoteRig()
    rig.write("d1", one_record(dimm("sel:1", NOW - 60, "DIMM D1")))
    rig.baselines.put("d1", short_baseline())
    rig.rig.farm.world.rig.fake.refuse_lines(audit_failure())

    assert_equal(rig.ack("d1", FINDING, NOTES), _R.ALERTS_REFUSAL_AUDIT_UNAVAILABLE)
    assert_equal(rig.rebase("d1", NOTES), _R.ALERTS_REFUSAL_AUDIT_UNAVAILABLE)
    assert_equal(len(rig.notes()), 0)
    assert_true(rig.baselines.get("d1").value() == short_baseline())

    rig.rig.farm.world.rig.fake.heal()
    assert_equal(rig.ack("d1", FINDING, NOTES), _NONE)
    assert_equal(rig.rebase("d1", NOTES), _NONE)
    assert_equal(len(rig.notes()), 2)


# Proves: when the log cannot be written an acknowledgement is `store_failed`, with its audit entry standing and no note; once the log
# takes records again the same call writes the note; a rebaseline that cannot write its note is `store_failed` with the baseline already
# confirmed and its entry standing.
# Catches: a failed log write reported as done, and a retry that cannot write the note the failed call owed.
def test_a_log_that_cannot_be_written_is_store_failed_and_the_audit_entry_stands() raises:
    var rig = NoteRig()
    rig.write("d1", one_record(dimm("sel:1", NOW - 60, "DIMM D1")))
    var quiet = short_baseline()
    quiet.open = List[Open]()
    rig.baselines.put("d1", quiet)
    rig.station.log.fail_writes(True)

    assert_equal(rig.ack("d1", FINDING, NOTES), _R.ALERTS_REFUSAL_STORE_FAILED)
    assert_equal(len(rig.audited()), 1)
    assert_equal(len(rig.notes()), 0)
    assert_equal(rig.rebase("d1", NOTES), _R.ALERTS_REFUSAL_STORE_FAILED)
    assert_equal(len(rig.audited()), 2)
    assert_true(rig.baselines.get("d1").value().confirmed)

    rig.station.log.fail_writes(False)
    _ = rig.acknowledge(FINDING)
    assert_equal(len(rig.notes()), 1)


# Proves: a baseline store that cannot be read is `store_failed` for a rebaseline before any audit entry is written; one that cannot be
# written is `store_failed` after the entry, with the baseline as it was; and one that loses the host between the check and the rebaseline
# is `unknown_host`.
# Catches: a rebaseline answered done over a baseline that was not replaced, and a store failure answered as an unknown host.
def test_a_baseline_store_that_fails_is_store_failed_and_one_that_loses_the_host_is_unknown() raises:
    var rig = NoteRig()
    rig.write("d1", one_record(short_record()))
    rig.baselines.put("d1", short_baseline())

    rig.baselines.reads_fail()
    assert_equal(rig.rebase("d1", NOTES), _R.ALERTS_REFUSAL_STORE_FAILED)
    assert_equal(len(rig.audited()), 0)

    rig.baselines.writes_fail()
    assert_equal(rig.rebase("d1", NOTES), _R.ALERTS_REFUSAL_STORE_FAILED)
    assert_equal(len(rig.audited()), 1)
    assert_equal(len(rig.notes()), 0)
    rig.baselines.whole()
    assert_true(rig.baselines.get("d1").value() == short_baseline())

    rig.baselines.vanishes_after(1)
    assert_equal(rig.rebase("d1", NOTES), _R.ALERTS_REFUSAL_UNKNOWN_HOST)
    assert_equal(len(rig.audited()), 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
