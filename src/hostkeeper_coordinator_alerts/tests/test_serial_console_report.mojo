# =============================================================================
# test_serial_console_report.mojo -- what is kept of a serial console report (serial_console_report.mojo): its rules, the last one kept,
# what is shown of it, and what a retirement forgets.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/serial_console_report_tests.rs: `a_report_that_keeps_the_rules_is_kept_as_written`,
# `an_unknown_state_is_kept_as_other`, `a_long_detail_is_cut_at_a_character_boundary`, `a_report_that_breaks_a_rule_is_dropped`,
# `the_last_report_is_kept_and_a_bad_one_is_dropped_counted_and_the_last_one_kept`, `a_forgotten_host_has_no_report` and
# `a_retired_host_has_no_report` (through `forget_host`, which a retirement calls: the fixture of the Rust's, the enrollment's approvals
# and the fleet's `final_report`, is the transport's and the groups' retirement's).
#
# Not ported: grpc/tests/serial_console.rs (`hosts_answer_the_last_serial_console_report_a_grpc_heartbeat_carried`): it drives the
# transport (step H11's); `show_serial_console_report` is tested here on a `Host` message.
#
# New: `a_host_shows_the_last_report_in_its_heartbeat_and_a_host_with_none_is_left_as_it_is`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from proto_codec import encode_proto

from hostkeeper_proto.agent import HeartbeatRequest, SerialConsoleReport

from hostkeeper_coordinator_fleet.testing import who

from hostkeeper_coordinator_groups.testing import GroupsRig
from hostkeeper_coordinator_groups.testing_inventory import blank_host

from hostkeeper_coordinator_alerts.host_show import empty_heartbeat
from hostkeeper_coordinator_alerts.serial_console_report import (
    FACT,
    MAX_DETAIL,
    STATES,
    SerialConsoleReports,
    hear_serial_console_report,
    kept,
    show_serial_console_report,
)
from hostkeeper_coordinator_alerts.testing_health import repeat
from hostkeeper_coordinator_alerts.testing_hardware import host


def _report(port: String, state: String) raises -> SerialConsoleReport:
    return SerialConsoleReport(port, state, String())


def _detailed(port: String, state: String, detail: String) raises -> SerialConsoleReport:
    return SerialConsoleReport(port, state, detail)


def _same(a: SerialConsoleReport, b: SerialConsoleReport) raises -> Bool:
    return encode_proto(a) == encode_proto(b)


def _carrying(report: Optional[SerialConsoleReport]) raises -> HeartbeatRequest:
    var out = empty_heartbeat()
    out.serial_console = report.copy()
    return out^


# Proves: a report that keeps the rules is kept as written: each state of the closed set, with each of the ports `ttyS0`, `ttyS99` and
# `ttyAMA3`, with its detail; a detail of exactly the bound is whole; a state of 32 bytes that is not of the set is kept as `other`.
# Catches: a state of the set changed, and a port of the allowed range refused.
def test_a_report_that_keeps_the_rules_is_kept_as_written() raises:
    var states = STATES()
    var ports: List[String] = ["ttyS0", "ttyS99", "ttyAMA3"]
    for s in range(len(states)):
        for p in range(len(ports)):
            var said = _detailed(ports[p], states[s], "update_grub")
            var held = kept(said)
            assert_true(Bool(held), ports[p] + " " + states[s])
            assert_true(_same(held.value(), said), ports[p] + " " + states[s])
    var edge = _detailed("ttyS1", "failed", repeat("d", MAX_DETAIL))
    assert_true(_same(kept(edge).value(), edge))
    assert_equal(kept(_report("ttyS1", repeat("s", 32))).value().state, "other")


# Proves: a state outside the closed set (none, another word, the set's words in another case) is kept as `other`, the port and the
# (empty) detail as they were.
# Catches: an unknown state dropped or kept as written, which a later release's state would meet.
def test_an_unknown_state_is_kept_as_other() raises:
    var states: List[String] = ["", "rebooting", "APPLIED"]
    for i in range(len(states)):
        var held = kept(_report("ttyS1", states[i])).value().copy()
        assert_true(_same(held, _report("ttyS1", "other")), states[i])


# Proves: a detail over 128 bytes is cut to 128, and a cut that would end inside a character ends before it.
# Catches: a detail cut in the middle of a character, which is no text.
def test_a_long_detail_is_cut_at_a_character_boundary() raises:
    var long = _detailed("ttyS1", "failed", repeat("d", MAX_DETAIL + 1))
    assert_equal(kept(long).value().detail, repeat("d", MAX_DETAIL))
    var wide = _detailed("ttyS1", "failed", repeat("d", MAX_DETAIL - 1) + "é")
    assert_equal(kept(wide).value().detail, repeat("d", MAX_DETAIL - 1))


# Proves: a report whose port is not `ttyS<n>` or `ttyAMA<n>` with `n` of one or two digits and no leading 0 (none, another device, a
# path, a space, a third digit), or whose state is over 32 bytes, is dropped.
# Catches: a port the host could not have, kept and later put on a command line.
def test_a_report_that_breaks_a_rule_is_dropped() raises:
    var ports: List[String] = ["", "ttyS", "ttyS100", "ttyS01", "ttyUSB0", "/dev/ttyS0", "ttyS0 ", "tty0"]
    for i in range(len(ports)):
        assert_true(not kept(_report(ports[i], "applied")), ports[i])
    assert_true(not kept(_report("ttyS0", repeat("s", 33))))


# Proves: the last report of a host is kept; a report that breaks a rule is dropped, counted as the dropped fact `serial_console`,
# and the one kept before stays; a heartbeat with none leaves the one kept; a later good report replaces it; another host has none.
# Catches: a bad report that replaces the good one, one that is not counted, and a heartbeat without a report that forgets the last.
def test_the_last_report_is_kept_and_a_bad_one_is_dropped_counted_and_the_last_one_kept() raises:
    var rig = GroupsRig()
    var reports = SerialConsoleReports()
    var node = who("node-07", "daemon")
    var id = host("node-07")
    hear_serial_console_report(rig.c.core, reports, node, _carrying(Optional[SerialConsoleReport]()))
    assert_true(not reports.report_of(id))
    var first = _report("ttyS1", "reboot_pending")
    hear_serial_console_report(rig.c.core, reports, node, _carrying(Optional[SerialConsoleReport](first.copy())))
    assert_true(_same(reports.report_of(id).value(), first))
    assert_equal(rig.c.core.extras_dropped(String(FACT)), 0)
    hear_serial_console_report(
        rig.c.core, reports, node, _carrying(Optional[SerialConsoleReport](_report("nope", "applied")))
    )
    assert_true(_same(reports.report_of(id).value(), first))
    assert_equal(rig.c.core.extras_dropped(String(FACT)), 1)
    hear_serial_console_report(rig.c.core, reports, node, _carrying(Optional[SerialConsoleReport]()))
    assert_true(_same(reports.report_of(id).value(), first))
    var second = _report("ttyS1", "applied")
    hear_serial_console_report(rig.c.core, reports, node, _carrying(Optional[SerialConsoleReport](second.copy())))
    assert_true(_same(reports.report_of(id).value(), second))
    assert_true(not reports.report_of(host("node-08")))


# Proves: a host that is forgotten has no report, and another host's stays.
# Catches: a forget that drops every host's report.
def test_a_forgotten_host_has_no_report() raises:
    var reports = SerialConsoleReports()
    reports.note(host("a"), _report("ttyS0", "applied"))
    reports.note(host("b"), _report("ttyS0", "applied"))
    reports.forget(host("a"))
    reports.forget(host("c"))
    assert_true(not reports.report_of(host("a")))
    assert_true(_same(reports.report_of(host("b")).value(), _report("ttyS0", "applied")))


# Proves: a retired host has no report: the forgetting that a retirement calls (`forget_host`, with the other reports of the host, in
# test_host_reports.mojo) drops the report of the host retired and the reports of the hosts that stay are kept.
# Catches: a report shown for a host that is gone.
def test_a_retired_host_has_no_report() raises:
    var reports = SerialConsoleReports()
    var names: List[String] = ["db-1", "db-2", "db-3"]
    for i in range(len(names)):
        reports.note(host(names[i]), _report("ttyS0", "applied"))
    reports.forget(host("db-1"))
    assert_true(not reports.report_of(host("db-1")))
    assert_true(Bool(reports.report_of(host("db-2"))))
    assert_true(Bool(reports.report_of(host("db-3"))))


# Proves: a host is shown with the last report kept of it in its heartbeat (a heartbeat of nothing is made when it shows none, and the
# heartbeat it shows is kept with the report added), and a host with no report is left as it is.
# Catches: a report that replaces the heartbeat the operator sees, and a host with no report given an empty heartbeat.
def test_a_host_shows_the_last_report_in_its_heartbeat_and_a_host_with_none_is_left_as_it_is() raises:
    var reports = SerialConsoleReports()
    var said = _detailed("ttyS1", "failed", "update_grub")
    reports.note(host("s1"), said.copy())
    var bare = blank_host("s1")
    show_serial_console_report(reports, host("s1"), bare)
    assert_true(Bool(bare.heartbeat))
    assert_true(_same(bare.heartbeat.value().serial_console.value(), said))
    var beating = blank_host("s1")
    var beat = empty_heartbeat()
    beat.installers.append("pkg")
    beating.heartbeat = Optional[HeartbeatRequest](beat^)
    show_serial_console_report(reports, host("s1"), beating)
    assert_equal(beating.heartbeat.value().installers, ["pkg"])
    assert_true(_same(beating.heartbeat.value().serial_console.value(), said))
    var other = blank_host("s2")
    show_serial_console_report(reports, host("s2"), other)
    assert_true(not other.heartbeat)
    assert_equal(len(encode_proto(other)), len(encode_proto(blank_host("s2"))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
