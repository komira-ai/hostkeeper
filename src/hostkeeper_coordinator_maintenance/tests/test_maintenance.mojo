# =============================================================================
# test_maintenance.mojo -- the maintenance report a host's daemon sends: which reports are kept, how a heartbeat is settled
# before it is answered, and how a kept report is shown (maintenance.mojo).
# =============================================================================
#
# Ports the six tests of crates/hostkeeper-coordinator/src/maintenance_tests.rs: the_feature_is_advertised,
# a_report_is_kept_only_when_it_is_announced_and_whole, a_report_is_due_when_it_lists_or_leaves_out_an_item,
# a_heartbeat_keeps_the_last_report_that_was_whole, a_kept_report_is_shown_with_its_age_and_whether_it_is_stale and
# nothing_is_shown_without_a_kept_report. Not ported: the helper `maintenance_v1_is_acted_on`, which the Rust tests of the
# heartbeat routes call (the same two beats are asserted in a_heartbeat_keeps_the_last_report_that_was_whole).
# Differences: the Rust test sends JSON heartbeats through the route and reads the fleet's node; here the heartbeat is the
# `Heartbeat` the route reads and `settle_report` is called on it, with the reports kept in a `KeptReports` (the decision's
# `Node` has none), and the dropped fact is read from the core's counts (`extras_dropped`). komira's protobuf encoder writes a
# scalar field at its default (prost leaves it out), so the text of a report is not the bytes the Rust writes for it, and is the same
# report when read: the test asserts the reading both ways.
# New: a_report_encodes_to_base64_the_rust_reads_back (the bytes prost writes read as the report, and the text reads back), the lists of
# `on_demand` (`lists_probe`, `lists_repair`), and reports kept per host.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from encoding import base64_encode
from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.agent_maintenance import MaintenanceKind, MaintenanceReport
from hostkeeper_proto.operator import Host

from hostkeeper_wire import Heartbeat

from hostkeeper_decide.testing import beat, id

from hostkeeper_coordinator_fleet.features import FEATURES
from hostkeeper_coordinator_fleet.testing import web_rig, who

from hostkeeper_daemon_maintenance.collect_proto import new_report

from hostkeeper_coordinator_maintenance.maintenance import (
    AHEAD_SECS,
    FACT,
    FEATURE,
    STALE_AFTER_SECS,
    Kept,
    KeptReports,
    decode,
    kept_of,
    lists_probe,
    lists_repair,
    same_report,
    settle_report,
    show_maintenance,
    text_of,
)
from hostkeeper_coordinator_maintenance.testing import report

comptime _NOW: UInt64 = 1_800_000_000
"""The coordinator's Unix time in the display tests."""


def _heartbeat(features: List[String], maintenance: Optional[String]) raises -> Heartbeat:
    """A heartbeat of an agent that announces `features` and carries the text `maintenance`."""
    var out = beat("1.0")
    out.agent_features = features.copy()
    out.maintenance = maintenance.copy()
    return out^


def _announcing() -> List[String]:
    var out: List[String] = [String(FEATURE)]
    return out^


def _text(text: String) -> Optional[String]:
    return Optional[String](text.copy())


def _kept_is(kept: KeptReports, host: String, want: Optional[MaintenanceReport]) raises -> Bool:
    """Whether the report kept of `host` is `want` (none: none is kept)."""
    var found = kept.get(id(host))
    if not found:
        return not want
    if not want:
        return False
    return same_report(found.value().report, want.value())


# Proves: the feature's name is `maintenance-v1` and the coordinator advertises it, so a daemon's announcement is agreed.
# Catches: a feature read and kept but not advertised, which no daemon would then announce.
def test_the_feature_is_advertised() raises:
    assert_equal(String(FEATURE), "maintenance-v1")
    var names = FEATURES()
    var listed = False
    for i in range(len(names)):
        if names[i] == String(FEATURE):
            listed = True
    assert_true(listed)


# Proves: only a report that decodes and keeps every bound, from an agent that announces the feature, is kept: no
# announcement, no report, text that is not base64, base64 that is not a report, and a report over a bound (13 due items) are
# each none; the text a report is sent as reads back as the same report. Catches: a report kept from an agent that did not
# announce the feature, one that breaks a bound kept, and an encoding that does not read back.
def test_a_report_is_kept_only_when_it_is_announced_and_whole() raises:
    var whole = report(2, _NOW)
    var text = text_of(whole)
    var read = decode(text)
    assert_true(read)
    assert_true(same_report(read.value().report, whole))
    var kept = kept_of(_heartbeat(_announcing(), _text(text)))
    assert_true(kept)
    assert_true(same_report(kept.value().report, whole))
    var others: List[String] = ["halt-v1"]
    assert_false(Bool(kept_of(_heartbeat(others, _text(text)))))
    assert_false(Bool(kept_of(_heartbeat(_announcing(), Optional[String]()))))
    assert_false(Bool(kept_of(_heartbeat(_announcing(), _text("not base64!")))))
    var bad: List[UInt8] = [UInt8(0xFF)]
    var no_report = base64_encode(Span(bad))
    assert_false(Bool(kept_of(_heartbeat(_announcing(), _text(no_report)))))
    assert_false(Bool(kept_of(_heartbeat(_announcing(), _text(text_of(report(13, _NOW)))))))
    assert_true(Bool(kept_of(_heartbeat(_announcing(), _text(text_of(report(12, _NOW)))))))


# Proves: a report is due when it lists an item or the daemon found more than it listed, and not otherwise; the kept report
# says its text as the heartbeat carries it. Catches: a host with 20 updates due, 12 listed and 8 left out, read as due only by
# its list, and an empty report read as due.
def test_a_report_is_due_when_it_lists_or_leaves_out_an_item() raises:
    assert_false(Kept(report(0, _NOW)).is_due())
    assert_true(Kept(report(1, _NOW)).is_due())
    var left_out = report(0, _NOW)
    left_out.due_left_out = 8
    assert_true(Kept(left_out^).is_due())
    assert_equal(len(Kept(report(1, _NOW)).report.due), 1)
    assert_equal(Kept(report(1, _NOW)).text(), text_of(report(1, _NOW)))


# Proves: a heartbeat is settled before it is answered: a report of an agent that announces the feature is kept; one that does
# not read, or breaks a bound, is counted as the dropped fact `maintenance` and the report kept before stays, and the
# heartbeat is answered with it; a heartbeat with none keeps the last one; one from an agent that does not announce the feature
# carries and keeps none (and counts nothing), and the report is not brought back by a later heartbeat that carries none.
# Catches: a bad report that replaces a good one, a heartbeat without a report that forgets it, a report kept for an agent that
# did not announce the feature, and a bad report not counted.
def test_a_heartbeat_keeps_the_last_report_that_was_whole() raises:
    var rig = web_rig()
    var kept = KeptReports()
    var first = text_of(report(1, _NOW))
    var second = text_of(report(2, _NOW + 60))
    var d1 = who("d1", "storage")

    var b = _heartbeat(_announcing(), _text(first))
    settle_report(rig.core, kept, d1, b)
    assert_equal(b.maintenance.value(), first)
    assert_true(_kept_is(kept, "d1", Optional[MaintenanceReport](report(1, _NOW))))
    assert_equal(rig.core.extras_dropped(String(FACT)), 0)

    b = _heartbeat(_announcing(), Optional[String]())
    settle_report(rig.core, kept, d1, b)
    assert_equal(b.maintenance.value(), first, "a beat with none is answered with the last")
    assert_true(_kept_is(kept, "d1", Optional[MaintenanceReport](report(1, _NOW))))
    assert_equal(rig.core.extras_dropped(String(FACT)), 0)

    b = _heartbeat(_announcing(), _text("not base64!"))
    settle_report(rig.core, kept, d1, b)
    assert_equal(b.maintenance.value(), first)
    assert_true(_kept_is(kept, "d1", Optional[MaintenanceReport](report(1, _NOW))))
    assert_equal(rig.core.extras_dropped(String(FACT)), 1)

    b = _heartbeat(_announcing(), _text(text_of(report(13, _NOW + 120))))
    settle_report(rig.core, kept, d1, b)
    assert_equal(b.maintenance.value(), first)
    assert_true(_kept_is(kept, "d1", Optional[MaintenanceReport](report(1, _NOW))))
    assert_equal(rig.core.extras_dropped(String(FACT)), 2)

    b = _heartbeat(_announcing(), _text(second))
    settle_report(rig.core, kept, d1, b)
    assert_equal(b.maintenance.value(), second)
    assert_true(_kept_is(kept, "d1", Optional[MaintenanceReport](report(2, _NOW + 60))))

    b = _heartbeat(List[String](), _text(first))
    settle_report(rig.core, kept, d1, b)
    assert_false(Bool(b.maintenance))
    assert_true(_kept_is(kept, "d1", Optional[MaintenanceReport]()))
    b = _heartbeat(_announcing(), Optional[String]())
    settle_report(rig.core, kept, d1, b)
    assert_false(Bool(b.maintenance))
    assert_true(_kept_is(kept, "d1", Optional[MaintenanceReport]()))
    assert_equal(rig.core.extras_dropped(String(FACT)), 2)

    b = _heartbeat(_announcing(), _text("not base64!"))
    settle_report(rig.core, kept, who("d2", "storage"), b)
    assert_false(Bool(b.maintenance))
    assert_true(_kept_is(kept, "d2", Optional[MaintenanceReport]()))
    assert_equal(rig.core.extras_dropped(String(FACT)), 3)


# Proves: each host has its own kept report: one host's report is not another's, and a host that announces the feature and
# carries its first report is kept without the other's being touched. Catches: a report kept for every host, or for the last
# one heard.
def test_the_reports_are_kept_per_host() raises:
    var rig = web_rig()
    var kept = KeptReports()
    var b = _heartbeat(_announcing(), _text(text_of(report(1, _NOW))))
    settle_report(rig.core, kept, who("d1", "storage"), b)
    b = _heartbeat(_announcing(), _text(text_of(report(2, _NOW))))
    settle_report(rig.core, kept, who("d2", "storage"), b)
    assert_true(_kept_is(kept, "d1", Optional[MaintenanceReport](report(1, _NOW))))
    assert_true(_kept_is(kept, "d2", Optional[MaintenanceReport](report(2, _NOW))))
    assert_true(_kept_is(kept, "d3", Optional[MaintenanceReport]()))


# Proves: the text of a report is the standard padded base64 of its protobuf encoding, and reads back as the report: the bytes
# prost writes for a report that says only that it was looked at second 1 (`MAE=`: field 6, varint 1) read as that report, and
# the text of the report read back is the same report; a padding cut off, a character out of the alphabet and a line break are
# no text. Catches: an encoding that is not the one the daemons send, or text without its padding.
def test_a_report_encodes_to_base64_the_rust_reads_back() raises:
    var read = decode("MAE=")
    assert_true(read)
    assert_equal(read.value().report.looked_unix, 1)
    assert_equal(len(read.value().report.due), 0)
    var one = new_report()
    one.looked_unix = 1
    var again = decode(text_of(one))
    assert_true(again)
    assert_true(same_report(again.value().report, one))
    assert_false(Bool(decode("MAE")))
    assert_false(Bool(decode("MA*=")))
    assert_false(Bool(decode("MA\nE=")))


# Proves: a report lists `probe` or `repair` exactly when its `on_demand` names the kind. Catches: a probe ordered to a host
# that lists only repair, or a repair turn to one that lists only probe.
def test_a_report_lists_the_kinds_its_daemon_runs_only_when_named() raises:
    var none = report(0, _NOW)
    assert_false(lists_probe(none))
    assert_false(lists_repair(none))
    var probe = report(0, _NOW)
    probe.on_demand.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_PROBE))
    assert_true(lists_probe(probe))
    assert_false(lists_repair(probe))
    var repair = report(0, _NOW)
    repair.on_demand.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REPAIR))
    assert_false(lists_probe(repair))
    assert_true(lists_repair(repair))


def same_report_host(a: Host, b: Host) raises -> Bool:
    """Whether two hosts are equal: they encode to the same bytes."""
    return encode_proto(a) == encode_proto(b)


# Proves: two kept reports are equal when they are the same report and differ when they do not. Catches: a kept report that
# compares equal to any other.
def test_kept_reports_compare_by_their_reports() raises:
    assert_true(Kept(report(1, _NOW)) == Kept(report(1, _NOW)))
    assert_false(Kept(report(1, _NOW)) != Kept(report(1, _NOW)))
    assert_true(Kept(report(1, _NOW)) != Kept(report(2, _NOW)))
    assert_true(Kept(report(1, _NOW)) != Kept(report(1, _NOW + 1)))


def _shown(kept: KeptReports, host: String) raises -> Host:
    """What `show_maintenance` makes of the host `host` at `_NOW`."""
    var out = decode_proto[Host](List[UInt8]())
    show_maintenance(kept, id(host), out, _NOW)
    return out^


# Proves: a kept report is shown with the seconds since its last look and `maintenance_stale` exactly when its last look is 0 or
# more than 7200 seconds before the coordinator's clock: a look 60 s ago is not stale and has its age, one 7200 s ago is not
# stale, one 7201 s ago is stale with its age, a look of 0 is stale with no age, a look up to 300 s ahead of the clock has age 0
# and is not stale, and one further ahead has age 0 and is stale. Catches: an empty `due` of an old report read as nothing due, a
# stale limit one second off, an age made of a look of 0 (decades), an age that wraps when the daemon's clock is ahead, and a
# daemon whose clock runs far ahead shown fresh for as long as it runs ahead.
def test_a_kept_report_is_shown_with_its_age_and_whether_it_is_stale() raises:
    assert_equal(STALE_AFTER_SECS, 7200)
    assert_equal(AHEAD_SECS, 300)
    var looks: List[UInt64] = [
        _NOW - 60, _NOW - 7200, _NOW - 7201, 0, _NOW + 30, _NOW + 300, _NOW + 301, _NOW + 86_400
    ]
    var ages: List[Int] = [60, 7200, 7201, -1, 0, 0, 0, 0]
    var stale: List[Bool] = [False, False, True, True, False, False, True, True]
    for i in range(len(looks)):
        var kept = KeptReports()
        kept.keep(id("d1"), Kept(report(1, looks[i])))
        var host = _shown(kept, "d1")
        var label = "look " + String(looks[i])
        assert_true(host.maintenance)
        assert_true(same_report(host.maintenance.value(), report(1, looks[i])), label)
        if ages[i] < 0:
            assert_false(Bool(host.maintenance_look_age_secs), label)
        else:
            assert_true(host.maintenance_look_age_secs, label)
            assert_equal(host.maintenance_look_age_secs.value(), UInt64(ages[i]), label)
        assert_equal(host.maintenance_stale, stale[i], label)


# Proves: nothing is shown for a host that keeps no report, and for a host the coordinator holds none of. Catches: a stale flag,
# or an age, on a host that has no report.
def test_nothing_is_shown_without_a_kept_report() raises:
    var none = KeptReports()
    var host = _shown(none, "d1")
    assert_true(same_report_host(host, decode_proto[Host](List[UInt8]())))
    assert_false(Bool(host.maintenance))
    assert_false(host.maintenance_stale)
    assert_false(Bool(host.maintenance_look_age_secs))
    var other = KeptReports()
    other.keep(id("d1"), Kept(report(1, _NOW)))
    assert_true(same_report_host(_shown(other, "d2"), decode_proto[Host](List[UInt8]())))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
