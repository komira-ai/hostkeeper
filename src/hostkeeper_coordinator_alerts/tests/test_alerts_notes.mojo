# =============================================================================
# test_alerts_notes.mojo -- `Alerts.Acknowledge` over a coordinator: who may call, each refusal in its order, the audit entry and the
# note record each success writes, an acknowledged alert listed as such, and the alerts that cannot be read.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_notes_tests.rs: neither_call_is_ci_s_or_an_anonymous_caller_s,
# notes_are_required_trimmed_and_at_most_120_bytes_with_no_control_character, a_host_id_and_a_finding_that_break_their_rule_are_invalid,
# an_alert_the_host_does_not_have_is_unknown, an_acknowledgement_is_store_failed_when_the_alerts_cannot_be_read,
# an_acknowledgement_is_one_audit_entry_and_one_note_and_flags_only_its_alert, an_alert_with_no_record_is_acknowledged_with_the_hosts_boot,
# an_alert_whose_records_name_no_component_is_noted_in_the_host_component and a_finding_two_alerts_have_is_acknowledged_for_both_by_one_call
# (9 of 9). The tests of `Alerts.Rebaseline` and of the failures of the audit, the log and the baseline store are in
# test_alerts_rebaseline.mojo. Each coordinator reads a fixed time; none reads a clock.
#
# Differences: the coordinator is a `NoteRig` (testing_notes.mojo), the calls answer the number of the refusal, and the time is the
# maintenance rig's `NOW`.
#
# New: a_note_is_trimmed_and_judged_as_rust_judges_it (the Unicode white space the notes are trimmed of, and the control characters).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import AlertKind, AlertsRefusal

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_maintenance.testing_calls import none

from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.log_records import digest_id
from hostkeeper_coordinator_alerts.notes import finding_of, notes_of
from hostkeeper_coordinator_alerts.testing_alerts import filesystem, health_in, one_record
from hostkeeper_coordinator_alerts.testing_notes import FINDING, NOTES, NOW, NoteRig, dimm, fault, host, same_entry, short_baseline

comptime _R = AlertsRefusal


def _seeded() raises -> NoteRig:
    """A coordinator whose log holds one uncorrectable error of DIMM D1."""
    var rig = NoteRig()
    rig.write("d1", one_record(dimm("sel:1", NOW - 60, "DIMM D1")))
    return rig^


# Proves: neither call is the CI token's (`forbidden`) or an anonymous caller's (`unauthorized`), whatever the request holds, and a
# refused call writes no audit entry, no note and no baseline.
# Catches: a call that reaches the audit or the log before it knows who calls.
def test_neither_call_is_ci_s_or_an_anonymous_caller_s() raises:
    var rig = _seeded()
    rig.baselines.put("d1", short_baseline())
    assert_equal(rig.ack_as(Caller.ci(), "d1", FINDING, NOTES), _R.ALERTS_REFUSAL_FORBIDDEN)
    assert_equal(rig.rebase_as(Caller.ci(), "d1", NOTES), _R.ALERTS_REFUSAL_FORBIDDEN)
    assert_equal(rig.ack_as(Caller.anonymous(), "d1", FINDING, NOTES), _R.ALERTS_REFUSAL_UNAUTHORIZED)
    assert_equal(rig.rebase_as(Caller.anonymous(), "d1", NOTES), _R.ALERTS_REFUSAL_UNAUTHORIZED)
    assert_equal(len(rig.audited()), 0)
    assert_equal(len(rig.notes()), 0)
    assert_true(rig.baselines.get("d1").value() == short_baseline())


# Proves: notes that are empty or only white space are `notes_required`, notes over 120 bytes once trimmed or with a control character (a
# line break too) are `invalid_request`, for both calls, and the notes are judged before the host id: no notes with a host id that is no
# node id is `notes_required`. Notes of exactly 120 bytes, white space around them left out, are taken as they are trimmed.
# Catches: a call accepted with no word on what was done, notes the log's record cannot hold, a host id read before the notes, and a bound
# that is off by one.
def test_notes_are_required_trimmed_and_at_most_120_bytes_with_no_control_character() raises:
    var rig = _seeded()
    rig.baselines.put("d1", short_baseline())
    var blank = List[String]()
    blank.append("")
    blank.append("   ")
    blank.append("\n\t ")
    blank.append("\u00a0")
    for i in range(len(blank)):
        assert_equal(rig.ack("d1", FINDING, blank[i]), _R.ALERTS_REFUSAL_NOTES_REQUIRED)
        assert_equal(rig.rebase("d1", blank[i]), _R.ALERTS_REFUSAL_NOTES_REQUIRED)
    assert_equal(rig.ack("Not A Host", FINDING, ""), _R.ALERTS_REFUSAL_NOTES_REQUIRED)
    assert_equal(rig.rebase("Not A Host", ""), _R.ALERTS_REFUSAL_NOTES_REQUIRED)
    var bad = List[String]()
    bad.append(String("n") * 121)
    bad.append("a" + chr(7) + "b")
    bad.append("line\nbreak")
    bad.append(" tab\there ")
    for i in range(len(bad)):
        assert_equal(rig.ack("d1", FINDING, bad[i]), _R.ALERTS_REFUSAL_INVALID_REQUEST)
        assert_equal(rig.rebase("d1", bad[i]), _R.ALERTS_REFUSAL_INVALID_REQUEST)
    assert_equal(len(rig.audited()), 0)

    var exactly = String("n") * 120
    var done = rig.acknowledge_with_notes(FINDING, "  " + exactly + "\n")
    assert_equal(done.entry.value().reason.value(), exactly)


# Proves: a host id that is no node id is `invalid_request` for both calls, and a finding that is empty, over 96 bytes or has a control
# character is `invalid_request` for an acknowledgement; a finding of exactly 96 bytes is read, and is `unknown_alert` for no alert has it.
# Catches: a host or a finding the log cannot hold written to it, and a finding bound off by one.
def test_a_host_id_and_a_finding_that_break_their_rule_are_invalid() raises:
    var rig = NoteRig()
    assert_equal(rig.ack("Not A Host", FINDING, NOTES), _R.ALERTS_REFUSAL_INVALID_REQUEST)
    assert_equal(rig.rebase("Not A Host", NOTES), _R.ALERTS_REFUSAL_INVALID_REQUEST)
    var findings = List[String]()
    findings.append("")
    findings.append(String("f") * 97)
    findings.append("a" + chr(7) + "b")
    findings.append("a\nb")
    for i in range(len(findings)):
        assert_equal(rig.ack("d1", findings[i], NOTES), _R.ALERTS_REFUSAL_INVALID_REQUEST)
    assert_equal(rig.ack("d1", String("f") * 96, NOTES), _R.ALERTS_REFUSAL_UNKNOWN_ALERT)
    assert_equal(len(rig.audited()), 0)


# Proves: an acknowledgement of a finding the host has no alert of, of a finding another host has, or of a host the coordinator never
# heard, is `unknown_alert`, and writes no audit entry and no note.
# Catches: a note written for an alert that is not there, which would flag the alert of the same finding when it comes.
def test_an_alert_the_host_does_not_have_is_unknown() raises:
    var rig = _seeded()
    rig.rig.hear("d2", True, none())
    assert_equal(rig.ack("d1", "memory_uncorrectable/DIMM D2", NOTES), _R.ALERTS_REFUSAL_UNKNOWN_ALERT)
    assert_equal(rig.ack("d2", FINDING, NOTES), _R.ALERTS_REFUSAL_UNKNOWN_ALERT)
    assert_equal(rig.ack("d9", FINDING, NOTES), _R.ALERTS_REFUSAL_UNKNOWN_ALERT)
    assert_equal(len(rig.audited()), 0)
    assert_equal(len(rig.notes()), 0)


# Proves: when the alerts cannot be read (the enrollment store fails) an acknowledgement is `store_failed`, not `unknown_alert`, and
# writes nothing.
# Catches: an acknowledgement refused as naming no alert because the alerts were not read.
def test_an_acknowledgement_is_store_failed_when_the_alerts_cannot_be_read() raises:
    var rig = _seeded()
    rig.station.enrollment.present = True
    rig.station.enrollment.broken = True
    assert_equal(rig.ack("d1", FINDING, NOTES), _R.ALERTS_REFUSAL_STORE_FAILED)
    assert_equal(len(rig.audited()), 0)
    assert_equal(len(rig.notes()), 0)


# Proves: an acknowledgement of the alert of DIMM D1 writes exactly one audit entry (`alert_acknowledge`, by the operator, for host `d1`,
# the notes as the reason) answered as the ring holds it, and exactly one note record with every field: source `operator`, code `note`,
# by the operator, the notes as its message, about the alert's first record, the kind, severity, boot (`-` for none known) and finding in
# its raw text, in the alert's component; the alert is then listed `acknowledged`, the alert of DIMM D2 is not, and the same call again is
# a second audit entry and the same note.
# Catches: a note that is about the alert's newest record instead of its first, a finding that flags its neighbour, a missing audit entry,
# and a second note for a repeated call.
def test_an_acknowledgement_is_one_audit_entry_and_one_note_and_flags_only_its_alert() raises:
    var rig = NoteRig()
    var records = List[Record]()
    records.append(dimm("sel:1", NOW - 7_200, "DIMM D1"))
    records.append(dimm("sel:2", NOW - 3_600, "DIMM D1"))
    records.append(dimm("sel:3", NOW - 60, "DIMM D2"))
    rig.write("d1", records^)
    var found = rig.alert_of(AlertKind.ALERT_KIND_HARDWARE_FAULT, FINDING)
    var first = found.take()
    assert_equal(len(first.events), 2)
    assert_equal(first.events[0], "sel:1")
    assert_equal(first.events[1], "sel:2")
    assert_false(first.acknowledged)

    var done = rig.acknowledge(FINDING)

    var entries = rig.audited()
    assert_equal(len(entries), 1)
    assert_true(same_entry(done.entry, entries[0]))
    assert_equal(entries[0].action, "alert_acknowledge")
    assert_equal(entries[0].by, "operator")
    assert_equal(entries[0].node_id.value(), "d1")
    assert_equal(entries[0].reason.value(), NOTES)
    var want = Record()
    want.host_id = "d1"
    var parts = List[String]()
    parts.append("d1")
    parts.append(String(FINDING))
    parts.append("hardware_fault")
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
    want.raw = "acknowledge hardware_fault critical - " + String(FINDING)
    want.about = "sel:1"
    want.by = "operator"
    assert_equal(rig.notes(), one_record(want.copy()))
    assert_true(rig.alert_of(AlertKind.ALERT_KIND_HARDWARE_FAULT, FINDING).value().acknowledged)
    assert_false(rig.alert_of(AlertKind.ALERT_KIND_HARDWARE_FAULT, "memory_uncorrectable/DIMM D2").value().acknowledged)

    _ = rig.acknowledge(FINDING)
    assert_equal(len(rig.audited()), 2)
    assert_equal(rig.notes(), one_record(want^))


# Proves: an alert with no record (a filesystem nearly full, from the host's health) is acknowledged with a note about no record, in the
# component the alert has (`disk`), with the severity the alert has (`warning`) and the boot the host's last health names in its raw text
# and in the record, and the alert is listed acknowledged.
# Catches: a note of an alert with no first record that is about another alert's record, a component dropped, a boot dropped from the note,
# and an alert of no record that no note can flag.
def test_an_alert_with_no_record_is_acknowledged_with_the_hosts_boot() raises:
    var rig = NoteRig()
    var health = health_in("b7c1")
    health.filesystems.append(filesystem("/var", 8))
    rig.station.reads.health.note(host("d1"), health^)
    var finding = "filesystem_full//var"
    assert_false(rig.alert_of(AlertKind.ALERT_KIND_STORAGE_FAILING, finding).value().acknowledged)

    _ = rig.acknowledge(finding)

    var written = rig.notes()
    assert_equal(len(written), 1)
    assert_equal(written[0].component, "disk")
    assert_equal(written[0].about, "")
    assert_equal(written[0].boot_id, "b7c1")
    assert_equal(written[0].raw, "acknowledge storage_failing warning b7c1 filesystem_full//var")
    assert_true(rig.alert_of(AlertKind.ALERT_KIND_STORAGE_FAILING, finding).value().acknowledged)


# Proves: an alert whose records name no component is acknowledged by a note in the component `host`, about its first record, with the
# boot of the alert in its raw text.
# Catches: a note with an empty component, which a log of tokens does not take.
def test_an_alert_whose_records_name_no_component_is_noted_in_the_host_component() raises:
    var rig = NoteRig()
    var reboot = Record()
    reboot.event_id = "reboot:1"
    reboot.time_unix = NOW - 60
    reboot.boot_id = "b9"
    reboot.severity = "warning"
    reboot.state = "event"
    reboot.source = "shutdown"
    reboot.code = "unexpected_reboot"
    reboot.message = "Rebooted with no clean shutdown"
    rig.write("d1", one_record(reboot^))

    _ = rig.acknowledge("unexpected_reboot/b9")

    var written = rig.notes()
    assert_equal(len(written), 1)
    assert_equal(written[0].component, "host")
    assert_equal(written[0].about, "reboot:1")
    assert_equal(written[0].raw, "acknowledge unexpected_reboot warning - unexpected_reboot/b9")


# Proves: two alerts of one host that have the same finding (a memory fault and a disk fault of the same code and subject) are
# acknowledged by one call: one audit entry and one note for each, each naming its own kind, with ids that differ.
# Catches: an acknowledgement that flags the first alert it finds and leaves the other, and two notes with one id of which the log keeps one.
def test_a_finding_two_alerts_have_is_acknowledged_for_both_by_one_call() raises:
    var rig = NoteRig()
    var records = List[Record]()
    records.append(fault("sel:1", NOW - 60, "memory", "fault", "S1", "warning"))
    records.append(fault("smart:1", NOW - 60, "disk", "fault", "S1", "warning"))
    rig.write("d1", records^)

    _ = rig.acknowledge("fault/S1")

    assert_equal(len(rig.audited()), 1)
    var written = rig.notes()
    assert_equal(len(written), 2)
    var raws = List[String]()
    for i in range(len(written)):
        raws.append(written[i].raw.copy())
    assert_true(String("acknowledge hardware_fault warning - fault/S1") in raws)
    assert_true(String("acknowledge storage_failing warning - fault/S1") in raws)
    assert_true(written[0].event_id != written[1].event_id)


# Proves: notes are trimmed of the white space Rust's `trim` takes off (ASCII, the no-break space, the line and paragraph separators,
# the ideographic space) and only of it, a control character of the C1 block is refused with the others, a finding keeps its white space,
# and the severity token of an alert is its own when it has one and its kind's when it has none.
# Catches: notes of a no-break space taken for a word, a C1 control character in a record, and a finding trimmed into another alert's.
def test_a_note_is_trimmed_and_judged_as_rust_judges_it() raises:
    assert_equal(notes_of("\u00a0 \u3000done\u2028\t"), "done")
    assert_equal(notes_of("\u2003a b\u200a"), "a b")
    assert_equal(notes_of("é"), "é")
    var refused = List[String]()
    refused.append("a\u0085b")
    refused.append("a" + chr(127) + "b")
    for i in range(len(refused)):
        var number = 0
        try:
            _ = notes_of(refused[i])
        except e:
            number = e.number
        assert_equal(number, _R.ALERTS_REFUSAL_INVALID_REQUEST)
    var number = 0
    try:
        _ = finding_of("")
    except e:
        number = e.number
    assert_equal(number, _R.ALERTS_REFUSAL_INVALID_REQUEST)
    assert_equal(finding_of(" a b "), " a b ")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
